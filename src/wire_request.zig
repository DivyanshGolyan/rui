const std = @import("std");
const poll_timeout = @import("poll_timeout.zig");
const protocol = @import("protocol.zig");
const named_scratch = @import("named_scratch.zig");
const SchemaEncoder = @import("schema_json.zig").Encoder;
const ScratchBudget = @import("ScratchBudget.zig");
const ingress_scan = @import("ingress_scan.zig");

pub const Custody = @import("content_custody.zig");
pub const ContentField = Custody.ContentField;
pub const Configuration = Custody.Configuration;
pub const ConfigureCommand = Custody.ConfigureCommand;
pub const MessageCommand = Custody.MessageCommand;
const requests = protocol.Requests(Custody);
pub const Request = requests.Request;
const Parser = requests.Parser;

pub const ContentFaults = struct {
    acquire: bool = false,
    write: bool = false,
    seal: bool = false,
};

pub const ParseOptions = struct {
    io: std.Io,
    content_length: u64,
    scratch_path: []const u8,
    request_number: u64,
    content_faults: ContentFaults = .{},
    retained_scratch: *?named_scratch.Owner,
    scratch_budget: ?ScratchBudget = null,
    expected_kind: ?protocol.Kind = null,
};

pub const Ingress = struct {
    allocator: std.mem.Allocator,
    options: ParseOptions,
    metadata: std.ArrayList(u8) = .empty,
    received: u64 = 0,
    lexical: ingress_scan.Lexical = .plain,
    content_state: ingress_scan.Content = .metadata,
    schema_root: @import("schema_json.zig").Root = .object,
    parts_capture: ?@import("InputCapture.zig") = null,
    parts_loan: ?@import("InputCapture.zig").Loan = null,
    part_sink: PartSink = undefined,
    part_started: u32 = 0,
    part_finished: u32 = 0,
    parts_progress: ?protocol.PartsProgress = null,
    part_image: bool = false,
    part_format: ?@import("input_media.zig").Format = null,
    capture: ContentCapture = undefined,
    decoder: protocol.StringDecoder = .{},
    schema_encoder: SchemaEncoder = undefined,
    contents: [protocol.max_request_contents]ContentField = @splat(.{}),
    content_count: usize = 0,
    complete: bool = false,
    request: Request = undefined,

    const metadata_limit = 2 * (6 * (protocol.max_store_bytes + protocol.max_key_bytes + protocol.max_session_bytes +
        protocol.max_connection_bytes + protocol.max_model_bytes + 16 + 2 * protocol.max_tool_list_name_bytes + 128 * 32) + (128 + 2 * protocol.max_tools) * 8);

    pub fn init(self: *Ingress, allocator: std.mem.Allocator, options: ParseOptions) void {
        self.* = .{ .allocator = allocator, .options = options };
    }

    pub fn deinit(self: *Ingress) void {
        if (self.content_state == .capturing_schema) self.schema_encoder.deinit();
        if (self.content_count != 0 or self.content_state == .capturing or self.content_state == .capturing_schema) self.capture.deinit();
        self.content_count = 0;
        if (self.parts_capture) |*capture| capture.close();
        self.content_state = .metadata;
        for (&self.contents) |*field| field.removeTemporaryContent(self.options.io) catch unreachable;
        if (self.options.expected_kind == .mcp_manage) std.crypto.secureZero(u8, self.metadata.items);
        self.metadata.deinit(self.allocator);
        self.metadata = .empty;
    }

    pub fn feed(self: *Ingress, bytes: []const u8) !void {
        if (bytes.len > self.options.content_length - self.received) return error.TrailingInput;
        if (self.options.expected_kind == .mcp_manage) {
            if (self.options.content_length > protocol.shapeBytes(protocol.mcp_manage.request)) return error.ValueTooLong;
            try self.metadata.appendSlice(self.allocator, bytes);
            self.received += bytes.len;
            return;
        }
        for (bytes) |byte| {
            if (self.complete) return error.TrailingInput;
            self.received += 1;
            switch (ingress_scan.step(.{ .content = self.content_state, .lexical = self.lexical, .root = self.schema_root, .metadata = self.metadata.items }, byte)) {
                .skip => {},
                .invalid => return error.InvalidJsonShape,
                .open_string => {
                    if (self.content_count == 0) try self.capture.init(self.options, 1);
                    self.content_state = .capturing;
                    self.decoder = .{};
                },
                .open_schema => {
                    if (self.content_count == 0) try self.capture.init(self.options, 1);
                    self.content_state = .capturing_schema;
                    self.schema_encoder = SchemaEncoder.initRoot(self.allocator, self.schema_root);
                    _ = try self.schema_encoder.feed(byte, &self.capture.sink);
                },
                .open_part => {
                    try self.startPart();
                    self.decoder = .{};
                    self.content_state = .capturing_part;
                },
                .capture_part => {
                    if (self.options.content_faults.write) return error.InjectedContentWriteFailure;
                    if (try self.decoder.feed(byte, &self.part_sink)) {
                        self.part_started += 1;
                        self.content_state = .metadata;
                        for (ingress_scan.placeholder(.string)) |placed| try self.append(placed);
                        try self.preview();
                    }
                },
                .capture => |captured| {
                    const done = switch (captured) {
                        .string => try self.decoder.feed(byte, &self.capture.sink),
                        .schema => try self.schema_encoder.feed(byte, &self.capture.sink),
                    };
                    if (done) {
                        self.contents[self.content_count] = try self.capture.finishField();
                        self.content_count += 1;
                        if (captured == .schema) self.schema_encoder.deinit();
                        self.content_state = .metadata;
                        for (ingress_scan.placeholder(captured)) |placed| try self.append(placed);
                        try self.preview();
                    }
                },
                .lex => |lexed| {
                    self.content_state = .metadata;
                    self.lexical = lexed.lexical;
                    if (lexed.emit) |emitted| try self.append(emitted);
                    if (lexed.boundary) try self.preview();
                },
            }
        }
    }

    fn append(self: *Ingress, byte: u8) !void {
        if (self.metadata.items.len == metadata_limit) return error.ValueTooLong;
        try self.metadata.append(self.allocator, byte);
    }

    fn parse(self: *Ingress, parts_progress: ?*?protocol.PartsProgress) !void {
        var source: protocol.MetadataSource = .{ .input = self.metadata.items };
        var parser = Parser{
            .source = &source,
            .expected_kind = self.options.expected_kind,
            .captured = self.contents[0..self.content_count],
            .part_started = self.part_started,
            .part_finished = self.part_finished,
            .parts_progress = parts_progress,
        };
        parser.parse(&self.request) catch |err| {
            self.part_image = parser.part_image;
            self.part_format = parser.part_format;
            return err;
        };
        std.debug.assert(parser.content_ordinal == self.content_count);
    }

    fn startPart(self: *Ingress) !void {
        if (self.parts_capture == null) {
            const budget = self.options.scratch_budget orelse return error.ScratchCapacityExhausted;
            const spool = try anonymousPartFile(self.options, 250);
            errdefer spool.close(self.options.io);
            const index = try anonymousPartFile(self.options, 251);
            self.parts_capture = @as(@import("InputCapture.zig"), undefined);
            self.parts_capture.?.init(self.options.io, spool, index, budget);
        }
        const capture = &self.parts_capture.?;
        if (self.part_image) try capture.beginUnknown(.{ .image = .{} }) else try capture.beginUnknown(.text);
        self.part_sink = .{ .capture = capture, .image = self.part_image };
    }

    fn preview(self: *Ingress) !void {
        while (true) {
            self.parse(&self.parts_progress) catch |err| switch (err) {
                error.NeedInput => return,
                error.NeedContent, error.NeedSchema, error.NeedArray => {
                    std.debug.assert(self.content_count < self.contents.len);
                    self.content_state = if (err == error.NeedContent) .awaiting_quote else .awaiting_schema;
                    self.schema_root = if (err == error.NeedArray) .array else .object;
                    return;
                },
                error.NeedPartStart => {
                    self.content_state = .awaiting_part;
                    return;
                },
                error.NeedPartEnd => {
                    const capture = if (self.parts_capture) |*value| value else return error.InvalidMessage;
                    if (self.part_image) {
                        capture.endImage(self.part_format orelse return error.InvalidMessage) catch |failure| return partRefusal(failure);
                    } else capture.end() catch |failure| return partRefusal(failure);
                    self.part_finished += 1;
                    continue;
                },
                else => return err,
            };
            self.complete = true;
            if (self.received != self.options.content_length) return error.TrailingInput;
            return;
        }
    }

    pub fn finish(self: *Ingress) !*Request {
        if (self.received != self.options.content_length) return error.UnexpectedEndOfBody;
        self.parse(null) catch |err| switch (err) {
            error.NeedInput, error.NeedContent, error.NeedSchema, error.NeedArray, error.NeedPartStart, error.NeedPartEnd => return error.UnexpectedEndOfBody,
            else => return err,
        };
        if (self.parts_capture) |*capture| {
            if (self.options.content_faults.seal) return error.InjectedContentSealFailure;
            self.parts_loan = try capture.seal();
        }
        if (self.content_count != 0) try self.capture.seal(self.allocator, self.contents[0..self.content_count]);
        const request = &self.request;
        var moved: usize = 0;
        switch (request.*) {
            .mcp_manage => return request,
            .configure => |*command| moved += self.takeConfiguration(&command.configuration),
            .action_publish => |*command| {
                self.take(&command.text);
                moved += 1;
            },
            .app_call_result => |*command| {
                self.take(&command.text);
                moved += 1;
            },
            .history_import_item => |*command| {
                self.take(&command.item);
                moved += 1;
            },
            .message => |*command| {
                if (command.configuration) |*configuration| moved += self.takeConfiguration(configuration);
                if (command.text.state == .value) {
                    self.take(&command.text);
                    moved += 1;
                }
            },
            else => {},
        }
        std.debug.assert(moved == self.content_count);
        self.metadata.deinit(self.allocator);
        self.metadata = .empty;
        return request;
    }

    fn takeConfiguration(self: *Ingress, configuration: *Configuration) usize {
        var moved: usize = 0;
        for ([_]*ContentField{ &configuration.instructions, &configuration.output_schema, &configuration.compaction_instructions, &configuration.metadata, &configuration.app_tools }) |field| {
            if (field.state != .value) continue;
            self.take(field);
            moved += 1;
        }
        return moved;
    }

    fn take(self: *Ingress, field: *ContentField) void {
        const index = field.capture - 1;
        field.* = self.contents[index];
        self.contents[index] = .{};
    }
};

pub fn pollExchange(io: std.Io, fd: std.posix.fd_t, events: i16, deadline: ?i128) !void {
    const end = deadline orelse {
        var descriptors = [_]std.posix.pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
        if (try std.posix.poll(&descriptors, 60_000) == 0) return error.TransferInactive;
        return;
    };
    while (true) {
        const milliseconds = poll_timeout.milliseconds(end, std.Io.Clock.Timestamp.now(io, .awake).raw.nanoseconds, 60_000) orelse return error.ExchangeDeadlineExceeded;
        var descriptors = [_]std.c.pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
        const result = std.c.poll(&descriptors, descriptors.len, milliseconds);
        switch (std.posix.errno(result)) {
            .SUCCESS => if (result > 0) {
                if (poll_timeout.passed(end, std.Io.Clock.Timestamp.now(io, .awake).raw.nanoseconds)) return error.ExchangeDeadlineExceeded;
                return;
            },
            .INTR => {},
            else => return error.PollFailed,
        }
    }
}

const PartSink = struct {
    capture: *@import("InputCapture.zig"),
    image: bool,
    group: [4]u8 = undefined,
    group_len: u3 = 0,
    padded: bool = false,
    buffer: [@import("InputCapture.zig").window_bytes]u8 = undefined,
    used: usize = 0,

    pub fn write(self: *PartSink, bytes: []const u8) !void {
        if (!self.image) return self.writeDecoded(bytes);
        for (bytes) |byte| {
            if (self.padded) return error.InvalidBase64;
            self.group[self.group_len] = byte;
            self.group_len += 1;
            if (self.group_len != 4) continue;
            var decoded: [3]u8 = undefined;
            const count = std.base64.standard.Decoder.calcSizeForSlice(&self.group) catch return error.InvalidBase64;
            std.base64.standard.Decoder.decode(decoded[0..count], &self.group) catch return error.InvalidBase64;
            try self.writeDecoded(decoded[0..count]);
            self.group_len = 0;
            self.padded = count < 3;
        }
    }

    fn writeDecoded(self: *PartSink, bytes: []const u8) !void {
        var offset: usize = 0;
        while (offset < bytes.len) {
            const count = @min(bytes.len - offset, self.buffer.len - self.used);
            @memcpy(self.buffer[self.used..][0..count], bytes[offset..][0..count]);
            self.used += count;
            offset += count;
            if (self.used == self.buffer.len) try self.flush();
        }
    }

    pub fn endString(self: *PartSink) !void {
        if (self.image and self.group_len != 0) return error.InvalidBase64;
        try self.flush();
    }

    fn flush(self: *PartSink) !void {
        if (self.used == 0) return;
        var allowance = self.used;
        const count = self.capture.append(self.buffer[0..self.used], &allowance, false) catch |err| return partRefusal(err);
        std.debug.assert(count == self.used);
        self.used = 0;
    }
};

fn partRefusal(err: anyerror) anyerror {
    return switch (@import("InputCapture.zig").fault(err)) {
        .caller => |refused| refused,
        .host => err,
    };
}

fn anonymousPartFile(options: ParseOptions, ordinal: u8) !std.Io.File {
    var file: ContentCapture = undefined;
    try file.init(options, ordinal);
    errdefer file.deinit();
    try std.Io.Dir.deleteFileAbsolute(options.io, file.path[0..file.path_len]);
    return file.sink.file;
}

const ContentCapture = struct {
    options: ParseOptions,
    path: [protocol.max_store_bytes + "/scratch/request-".len + 20 + 1 + 3 + ".tmp".len]u8 = undefined,
    path_len: usize,
    sink: ContentSink,
    length: u64 = 0,
    sealed: ?std.Io.File = null,
    transferred: bool = false,

    fn init(self: *ContentCapture, options: ParseOptions, ordinal: u8) !void {
        if (options.content_faults.acquire) return error.InjectedContentAcquireFailure;
        var name_buffer: [96]u8 = undefined;
        const name = try named_scratch.NumericName.request.format(&name_buffer, options.request_number, ordinal);
        var path: @FieldType(ContentCapture, "path") = undefined;
        const path_text = try std.fmt.bufPrint(&path, "{s}/{s}", .{ options.scratch_path, name });
        const writer = try std.Io.Dir.createFileAbsolute(options.io, path_text, .{
            .read = true,
            .exclusive = true,
            .permissions = .fromMode(0o600),
        });
        self.* = .{
            .options = options,
            .path = path,
            .path_len = path_text.len,
            .sink = .{ .io = options.io, .file = writer, .scratch_budget = options.scratch_budget, .limit = if (options.expected_kind == .action_publish) protocol.max_action_value_bytes else protocol.max_sqlite_content_bytes },
            .sealed = null,
            .transferred = false,
        };
    }

    fn finishField(self: *ContentCapture) !ContentField {
        if (self.options.content_faults.write) return error.InjectedContentWriteFailure;
        try self.sink.finish();
        const field = ContentField{
            .state = .value,
            .offset = self.length,
            .length = self.sink.length,
            .digest = self.sink.hash.finalResult(),
        };
        self.length += field.length;
        self.sink = .{ .io = self.options.io, .file = self.sink.file, .scratch_budget = self.sink.scratch_budget, .charged = self.sink.charged, .limit = self.sink.limit };
        return field;
    }

    fn seal(self: *ContentCapture, allocator: std.mem.Allocator, fields: []ContentField) !void {
        if (self.options.content_faults.seal) return error.InjectedContentSealFailure;
        self.sealed = try std.Io.Dir.openFileAbsolute(self.options.io, self.path[0..self.path_len], .{});
        self.sink.file.close(self.options.io);
        try std.Io.Dir.deleteFileAbsolute(self.options.io, self.path[0..self.path_len]);
        try ContentField.adoptSealed(allocator, fields, self.sealed.?, self.sink.scratch_budget, self.sink.charged, self.length);
        self.transferred = true;
    }

    fn deinit(self: *ContentCapture) void {
        if (self.transferred) return;
        const removed = if (std.Io.Dir.deleteFileAbsolute(self.options.io, self.path[0..self.path_len])) |_| true else |err| switch (err) {
            error.FileNotFound => true,
            else => false,
        };
        if (removed) {
            (self.sealed orelse self.sink.file).close(self.options.io);
            if (self.sink.scratch_budget) |budget| budget.release(self.sink.charged);
        } else {
            const retained = self.options.retained_scratch;
            std.debug.assert(retained.* == null);
            retained.* = named_scratch.Owner.init(
                self.options.io,
                self.sealed orelse self.sink.file,
                null,
                std.fs.path.basename(self.path[0..self.path_len]),
                self.sink.scratch_budget,
                self.sink.charged,
                .native,
            );
        }
    }
};

const ContentSink = struct {
    scratch_budget: ?ScratchBudget = null,
    charged: u64 = 0,
    io: std.Io,
    file: std.Io.File,
    buffer: [protocol.content_window_bytes]u8 = undefined,
    used: usize = 0,
    length: u64 = 0,
    limit: u64 = protocol.max_sqlite_content_bytes,
    hash: std.crypto.hash.sha2.Sha256 = protocol.contentHasher(),
    utf8: protocol.Utf8State = .{},

    pub fn write(self: *ContentSink, bytes: []const u8) !void {
        const next_length = std.math.add(u64, self.length, bytes.len) catch return error.ContentTooLarge;
        if (next_length > self.limit) return error.ContentTooLarge;
        try self.utf8.feed(bytes);
        self.hash.update(bytes);
        self.length = next_length;
        var offset: usize = 0;
        while (offset < bytes.len) {
            const count = @min(self.buffer.len - self.used, bytes.len - offset);
            @memcpy(self.buffer[self.used..][0..count], bytes[offset..][0..count]);
            self.used += count;
            offset += count;
            if (self.used == self.buffer.len) try self.flush();
        }
    }

    pub fn endString(self: *ContentSink) !void {
        if (!self.utf8.complete()) return error.InvalidUtf8;
    }

    pub fn finish(self: *ContentSink) !void {
        try self.flush();
    }

    pub fn flush(self: *ContentSink) !void {
        if (self.used == 0) return;
        if (self.scratch_budget) |budget| {
            if (!budget.allocate(self.used)) return error.ScratchCapacityExhausted;
            self.charged += self.used;
        }
        try self.file.writeStreamingAll(self.io, self.buffer[0..self.used]);
        self.used = 0;
    }
};

fn captureForTest(field: *ContentField, options: ParseOptions, ordinal: u8, json: []const u8) !void {
    std.debug.assert(json[0] == '"');
    var capture: ContentCapture = undefined;
    try capture.init(options, ordinal);
    defer capture.deinit();
    var decoder: protocol.StringDecoder = .{};
    for (json[1..]) |byte| {
        if (try decoder.feed(byte, &capture.sink)) {
            field.* = try capture.finishField();
            try capture.seal(std.testing.allocator, field[0..1]);
            return;
        }
    }
    return error.UnexpectedEndOfBody;
}

test "captured content cleanup closes sealed custody" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "content", .{ .read = true });
    var content: ContentField = .{ .state = .value, .file = file };
    try content.removeTemporaryContent(std.testing.io);
    try std.testing.expect(!content.hasFile());
}

test "creating Message content sealing has a fixed descriptor peak with plain text or ordered parts" {
    const Probe = struct {
        var live_files: usize = 0;
        var maximum_live_files: usize = 0;
        var directory_opens: usize = 0;

        fn createFile(
            userdata: ?*anyopaque,
            dir: std.Io.Dir,
            path: []const u8,
            options: std.Io.Dir.CreateFileOptions,
        ) std.Io.File.OpenError!std.Io.File {
            const file = try std.testing.io.vtable.dirCreateFile(userdata, dir, path, options);
            live_files += 1;
            maximum_live_files = @max(maximum_live_files, live_files);
            return file;
        }

        fn openFile(
            userdata: ?*anyopaque,
            dir: std.Io.Dir,
            path: []const u8,
            options: std.Io.Dir.OpenFileOptions,
        ) std.Io.File.OpenError!std.Io.File {
            const file = try std.testing.io.vtable.dirOpenFile(userdata, dir, path, options);
            live_files += 1;
            maximum_live_files = @max(maximum_live_files, live_files);
            return file;
        }

        fn closeFiles(userdata: ?*anyopaque, files: []const std.Io.File) void {
            std.debug.assert(live_files >= files.len);
            live_files -= files.len;
            std.testing.io.vtable.fileClose(userdata, files);
        }

        fn openDir(
            userdata: ?*anyopaque,
            dir: std.Io.Dir,
            path: []const u8,
            options: std.Io.Dir.OpenOptions,
        ) std.Io.Dir.OpenError!std.Io.Dir {
            directory_opens += 1;
            return std.testing.io.vtable.dirOpenDir(userdata, dir, path, options);
        }
    };
    Probe.live_files = 0;
    Probe.maximum_live_files = 0;
    Probe.directory_opens = 0;

    var vtable = std.testing.io.vtable.*;
    vtable.dirCreateFile = Probe.createFile;
    vtable.dirOpenFile = Probe.openFile;
    vtable.fileClose = Probe.closeFiles;
    vtable.dirOpenDir = Probe.openDir;
    const io: std.Io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root);
    var retained: ?named_scratch.Owner = null;
    const prefix = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"kind\":\"message\",\"store\":\"s\",\"key\":\"k\",\"session\":\"\",\"configuration\":{\"model\":\"custom\",\"instructions\":\"first\",\"outputSchema\":{},\"appTools\":[],\"compactionInstructions\":\"summary\",\"metadata\":{}},";
    for ([_][]const u8{
        prefix ++ "\"text\":{\"state\":\"value\",\"value\":\"task\"}}",
        prefix ++ "\"parts\":[{\"type\":\"text\",\"text\":\"task\"}]}",
    }, [_]usize{ 2, 4 }) |body, peak| {
        Probe.maximum_live_files = 0;
        var used = std.atomic.Value(u64).init(0);
        var ingress: Ingress = undefined;
        ingress.init(std.testing.allocator, .{
            .io = io,
            .content_length = body.len,
            .scratch_path = root[0..root_len],
            .request_number = 1,
            .retained_scratch = &retained,
            .scratch_budget = .{ .used = &used, .limit = 100000 },
            .expected_kind = .message,
        });
        defer ingress.deinit();
        try ingress.feed(body);
        const request = try ingress.finish();
        defer request.removeTemporaryContent(io) catch unreachable;
        try std.testing.expectEqual(peak, Probe.maximum_live_files);
        try std.testing.expectEqual(@as(usize, 0), Probe.directory_opens);
        const configuration = &request.message.configuration.?;
        const before = used.load(.acquire);
        try configuration.instructions.removeTemporaryContent(io);
        try std.testing.expectEqual(before, used.load(.acquire));
        const schema = configuration.output_schema.sealedRange().?;
        var bytes: [2]u8 = undefined;
        try std.testing.expectEqual(bytes.len, try schema.file.readPositionalAll(io, &bytes, schema.offset));
        try std.testing.expectEqualStrings("{}", &bytes);
        try request.removeTemporaryContent(io);
        ingress.deinit();
        try std.testing.expectEqual(@as(usize, 0), Probe.live_files);
        try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
    }
    try std.testing.expectEqual(@import("descriptor_capacity.zig").ordinary_exchange_descriptors, 1 + Probe.maximum_live_files);
}

test "content sink enforces the decoded consumer boundary before retention" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "content", .{});
    defer file.close(std.testing.io);

    var escaped = ContentSink{ .io = std.testing.io, .file = file };
    escaped.length = protocol.max_sqlite_content_bytes - 1;
    try escaped.write("\n");
    try std.testing.expectEqual(protocol.max_sqlite_content_bytes, escaped.length);
    try std.testing.expectError(error.ContentTooLarge, escaped.write("x"));
    try escaped.finish();
    try std.testing.expectEqual(@as(u64, 1), try file.length(std.testing.io));

    var multibyte = ContentSink{ .io = std.testing.io, .file = file };
    multibyte.length = protocol.max_sqlite_content_bytes - 3;
    try multibyte.write("€");
    try std.testing.expectEqual(protocol.max_sqlite_content_bytes, multibyte.length);
    try std.testing.expectError(error.ContentTooLarge, multibyte.write("x"));
}

test "sealed capture keeps its file open after the capture's deinit" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &root);
    var used = std.atomic.Value(u64).init(0);
    var retained: ?named_scratch.Owner = null;
    var field = ContentField{};
    try captureForTest(&field, .{
        .io = io,
        .content_length = 999999,
        .scratch_path = root[0..n],
        .request_number = 7,
        .retained_scratch = &retained,
        .scratch_budget = .{ .used = &used, .limit = 16 },
    }, 1, "\"abc\"");
    try std.testing.expectEqual(@as(u64, 3), try field.file.?.length(io));
    try std.testing.expectEqual(@as(u64, 3), used.load(.acquire));
    try field.removeTemporaryContent(io);
    try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
}

test "ingress charges decoded growth and transfers file charge through cleanup" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &root);
    var used = std.atomic.Value(u64).init(0);
    var retained: ?named_scratch.Owner = null;
    for ([_][]const u8{ "\"abc\"", "\"\\u0061\\u0062\\u0063\"" }, 0..) |json, ordinal| {
        var field = ContentField{};
        try captureForTest(&field, .{
            .io = io,
            .content_length = 999999,
            .scratch_path = root[0..n],
            .request_number = ordinal,
            .retained_scratch = &retained,
            .scratch_budget = .{ .used = &used, .limit = 3 },
        }, 1, json);
        try std.testing.expectEqual(@as(u64, 3), used.load(.acquire));
        try std.testing.expectEqual(@as(u64, 3), field.length);
        try field.removeTemporaryContent(io);
        try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
    }
    const file = try tmp.dir.createFile(io, "bounded", .{});
    defer file.close(io);
    var sink = ContentSink{ .io = io, .file = file, .scratch_budget = .{ .used = &used, .limit = 3 } };
    try sink.write("abcd");
    try std.testing.expectError(error.ScratchCapacityExhausted, sink.finish());
    try std.testing.expectEqual(@as(u64, 0), try file.length(io));
    try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
}

test "failed ingress unlink retains an actionable owner and only the affected charge" {
    const FailDelete = struct {
        fn delete(_: ?*anyopaque, _: std.Io.Dir, _: []const u8) std.Io.Dir.DeleteFileError!void {
            return error.AccessDenied;
        }
    };
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &root);
    var used = std.atomic.Value(u64).init(0);
    var vtable = io.vtable.*;
    vtable.dirDeleteFile = FailDelete.delete;
    const failing_io: std.Io = .{ .userdata = io.userdata, .vtable = &vtable };
    var retained: ?named_scratch.Owner = null;
    const json = "\"abc\"";
    const options: ParseOptions = .{
        .io = failing_io,
        .content_length = json.len,
        .scratch_path = root[0..n],
        .request_number = 1,
        .retained_scratch = &retained,
        .scratch_budget = .{ .used = &used, .limit = 8 },
    };
    const good_file = try tmp.dir.createFile(io, "good", .{});
    try good_file.writeStreamingAll(io, "ok");
    try tmp.dir.deleteFile(io, "good");
    const budget = ScratchBudget{ .used = &used, .limit = 8 };
    try std.testing.expect(budget.charge(2));
    var good_field = ContentField{ .file = good_file, .scratch_budget = budget, .charged = 2 };
    for ([_]bool{ false, true }) |fail_delete| {
        vtable.dirDeleteFile = if (fail_delete) FailDelete.delete else io.vtable.dirDeleteFile;
        var capture: ContentCapture = undefined;
        try capture.init(options, 1);
        try capture.sink.write("ab");
        const first = try capture.finishField();
        try capture.sink.write("c");
        var fields = [_]ContentField{ first, try capture.finishField() };
        var empty = std.heap.FixedBufferAllocator.init(&.{});
        try std.testing.expectError(if (fail_delete) error.AccessDenied else error.OutOfMemory, capture.seal(empty.allocator(), &fields));
        capture.deinit();
        for (fields) |field| try std.testing.expect(!field.hasFile());
        if (!fail_delete) {
            try std.testing.expectEqual(@as(u64, 2), used.load(.acquire));
            try std.testing.expect(retained == null);
        }
    }
    try std.testing.expectEqual(@as(u64, 5), used.load(.acquire));
    try good_field.removeTemporaryContent(io);
    try std.testing.expectEqual(@as(u64, 3), used.load(.acquire));
    try std.testing.expectEqual(@as(u64, 3), (try tmp.dir.statFile(io, "request-1-1.tmp", .{})).size);
    try std.testing.expect(retained != null);
    try std.testing.expectError(error.AccessDenied, retained.?.reclaim(root[0..n]));
    try std.testing.expectEqual(@as(u64, 3), used.load(.acquire));
    vtable.dirDeleteFile = io.vtable.dirDeleteFile;
    try std.testing.expectEqual(named_scratch.Reclamation.removed, try retained.?.reclaim(root[0..n]));
    try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "request-1-1.tmp", .{}));
}

test "ingress unknown write failure keeps submitted charge until close" {
    const FailWrite = struct {
        fn operate(userdata: ?*anyopaque, operation: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
            if (operation == .file_write_streaming) return .{ .file_write_streaming = error.NoSpaceLeft };
            return std.testing.io.vtable.operate(userdata, operation);
        }
    };
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "failed", .{});
    var used = std.atomic.Value(u64).init(0);
    var vtable = io.vtable.*;
    vtable.operate = FailWrite.operate;
    const failing_io: std.Io = .{ .userdata = io.userdata, .vtable = &vtable };
    var sink = ContentSink{ .io = failing_io, .file = file, .scratch_budget = .{ .used = &used, .limit = 3 } };
    try sink.write("abc");
    try std.testing.expectError(error.NoSpaceLeft, sink.finish());
    try std.testing.expectEqual(@as(u64, 3), used.load(.acquire));
    try tmp.dir.deleteFile(io, "failed");
    var field = ContentField{ .file = file, .scratch_budget = sink.scratch_budget, .charged = sink.charged };
    try field.removeTemporaryContent(io);
    try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
}

test "incremental ingress streams fragmented content and transfers charged custody only at complete framing" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root);
    const prefix = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"kind\":\"message\",\"store\":\"s\",\"key\":\"k\",\"session\":\"p\\u0000é\",\"text\":{\"state\":\"value\",\"value\":\"";
    const encoded = @as([8193]u8, @splat('x')) ++ "\\n\\ud83d\\ude42\\u0000é\\\"\\\\";
    const expected = @as([8193]u8, @splat('x')) ++ "\n🙂\x00é\"\\";
    const suffix = "\"}}";
    var used = std.atomic.Value(u64).init(0);
    var retained: ?named_scratch.Owner = null;
    var ingress: Ingress = undefined;
    ingress.init(std.testing.allocator, .{
        .io = io,
        .content_length = prefix.len + encoded.len + suffix.len,
        .scratch_path = root[0..root_len],
        .request_number = 42,
        .retained_scratch = &retained,
        .scratch_budget = .{ .used = &used, .limit = expected.len },
        .expected_kind = .message,
    });
    defer ingress.deinit();
    for (prefix ++ encoded) |byte| try ingress.feed(&.{byte});
    try std.testing.expectEqual(@as(u64, 8192), used.load(.acquire));
    try std.testing.expectError(error.UnexpectedEndOfBody, ingress.finish());
    for (suffix) |byte| try ingress.feed(&.{byte});
    const request = try ingress.finish();
    defer request.removeTemporaryContent(io) catch unreachable;
    ingress.deinit();
    try std.testing.expectEqual(@as(u64, expected.len), used.load(.acquire));
    try std.testing.expectEqualStrings("p\x00é", request.message.session.slice());
    var actual: [expected.len]u8 = undefined;
    try std.testing.expectEqual(actual.len, try request.message.text.file.?.readPositionalAll(io, &actual, 0));
    try std.testing.expectEqualStrings(expected, &actual);
    var hash = protocol.contentHasher();
    hash.update(expected);
    try std.testing.expectEqualSlices(u8, &hash.finalResult(), &request.message.text.digest);
    try request.removeTemporaryContent(io);
    try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
    try std.testing.expect(retained == null);
}

test "initial Message ingress streams the plain spec and transfers all three content custodies" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root);
    const large = try std.testing.allocator.alloc(u8, Ingress.metadata_limit + 1);
    defer std.testing.allocator.free(large);
    @memset(large, 'x');
    for ([_]bool{ false, true }) |text_first| {
        for ([_]bool{ false, true }) |null_schema| {
            var body: std.Io.Writer.Allocating = .init(std.testing.allocator);
            defer body.deinit();
            try body.writer.writeAll("{\"version\":\"" ++ protocol.wire_version ++ "\",\"kind\":\"message\",\"store\":\"s\",\"key\":\"k\",\"session\":\"\",");
            if (text_first) try body.writer.writeAll("\"text\":{\"state\":\"value\",\"value\":\"task\"},");
            try body.writer.writeAll("\"configuration\":{\"model\":\"custom\",\"effort\":null,\"compactAt\":1000,\"tools\":[],\"permissionMode\":\"ask\",\"instructions\":");
            try std.json.Stringify.value(large, .{}, &body.writer);
            try body.writer.writeAll(",\"outputSchema\":");
            if (null_schema) {
                try body.writer.writeAll("null");
            } else {
                try body.writer.writeAll("{\"description\":");
                try std.json.Stringify.value(large, .{}, &body.writer);
                try body.writer.writeAll("}");
            }
            try body.writer.writeAll("}");
            if (!text_first) try body.writer.writeAll(",\"text\":{\"state\":\"value\",\"value\":\"task\"}");
            try body.writer.writeAll("}");
            var used = std.atomic.Value(u64).init(0);
            var retained: ?named_scratch.Owner = null;
            const ingress = try std.testing.allocator.create(Ingress);
            defer std.testing.allocator.destroy(ingress);
            ingress.init(std.testing.allocator, .{
                .io = io,
                .content_length = body.written().len,
                .scratch_path = root[0..root_len],
                .request_number = 43,
                .retained_scratch = &retained,
                .scratch_budget = .{ .used = &used, .limit = 2 * large.len + 64 },
                .expected_kind = .message,
            });
            defer ingress.deinit();
            try ingress.feed(body.written());
            try std.testing.expect(ingress.metadata.items.len < 4096);
            const request = try ingress.finish();
            defer request.removeTemporaryContent(io) catch unreachable;
            ingress.deinit();
            const configuration = &request.message.configuration.?;
            try std.testing.expect(configuration.instructions.hasFile());
            try std.testing.expectEqual(large.len, configuration.instructions.length);
            try std.testing.expectEqualSlices(u8, &protocol.contentDigest(large), &configuration.instructions.digest);
            if (null_schema) try std.testing.expectEqual(.explicit_null, configuration.output_schema.state) else {
                try std.testing.expect(configuration.output_schema.hasFile());
                try std.testing.expectEqual(large.len + "{\"description\":\"\"}".len, configuration.output_schema.length);
                var hash = protocol.contentHasher();
                hash.update("{\"description\":\"");
                hash.update(large);
                hash.update("\"}");
                try std.testing.expectEqualSlices(u8, &hash.finalResult(), &configuration.output_schema.digest);
            }
            try std.testing.expect(request.message.text.hasFile());
            try std.testing.expectEqualSlices(u8, &protocol.contentDigest("task"), &request.message.text.digest);
            try std.testing.expectEqual(@as(u64, large.len * @as(usize, if (null_schema) 1 else 2) + 4 + @as(usize, if (null_schema) 0 else "{\"description\":\"\"}".len)), used.load(.acquire));
            const charge = used.load(.acquire);
            if (text_first) try request.message.text.removeTemporaryContent(io) else try configuration.removeTemporaryContent(io);
            try std.testing.expectEqual(charge, used.load(.acquire));
            const held = if (text_first) &configuration.instructions else &request.message.text;
            const range = held.sealedRange().?;
            var bytes: [4]u8 = undefined;
            try std.testing.expectEqual(bytes.len, try range.file.readPositionalAll(io, &bytes, range.offset));
            try std.testing.expectEqualStrings(if (text_first) "xxxx" else "task", &bytes);
            try request.removeTemporaryContent(io);
            try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
            try std.testing.expect(retained == null);
        }
    }
}

test "app tools declared on a create or a configure are captured and taken by the request" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root);
    const tools = "[{\"name\":\"lookup\",\"description\":\"Find.\",\"inputSchema\":{\"type\":\"object\"}}]";
    const message = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"kind\":\"message\",\"store\":\"s\",\"key\":\"k\",\"session\":\"\",\"text\":{\"state\":\"value\",\"value\":\"task\"},\"configuration\":{\"model\":\"custom\",\"effort\":null,\"compactAt\":1000,\"tools\":[],\"permissionMode\":\"ask\",\"appTools\":" ++ tools ++ "}}";
    const configure = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"kind\":\"configure\",\"store\":\"s\",\"key\":\"k\",\"session\":\"peer\",\"configuration\":{\"instructions\":\"first\\n\",\"appTools\":" ++ tools ++ "}}";
    const cases = [_]struct { bytes: []const u8, kind: protocol.Kind }{
        .{ .bytes = message, .kind = .message },
        .{ .bytes = configure, .kind = .configure },
    };
    var used = std.atomic.Value(u64).init(0);
    var retained: ?named_scratch.Owner = null;
    for (cases, 0..) |case, index| {
        var ingress: Ingress = undefined;
        ingress.init(std.testing.allocator, .{
            .io = io,
            .content_length = case.bytes.len,
            .scratch_path = root[0..root_len],
            .request_number = 90 + index,
            .retained_scratch = &retained,
            .scratch_budget = .{ .used = &used, .limit = 1024 * 1024 },
            .expected_kind = case.kind,
        });
        defer ingress.deinit();
        try ingress.feed(case.bytes);
        const request = try ingress.finish();
        defer request.removeTemporaryContent(io) catch unreachable;
        const app_tools = switch (request.*) {
            .message => |command| command.configuration.?.app_tools,
            .configure => |command| command.configuration.app_tools,
            else => unreachable,
        };
        try std.testing.expect(app_tools.hasFile());
        try std.testing.expectEqualSlices(u8, &protocol.contentDigest(tools), &app_tools.digest);
        try request.removeTemporaryContent(io);
        try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
    }
}

test "a Message carries require_model whether it creates or addresses a Session, and it binds the digest" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root);
    const creating = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"kind\":\"message\",\"store\":\"s\",\"key\":\"k\",\"session\":\"\",\"configuration\":{\"model\":\"model\",\"tools\":[],\"permissionMode\":\"default\",\"compactAt\":1000,\"effort\":null},\"text\":{\"state\":\"value\",\"value\":\"go\"}";
    const addressed = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"kind\":\"message\",\"store\":\"s\",\"key\":\"k\",\"session\":\"k7m2qx\",\"text\":{\"state\":\"value\",\"value\":\"go\"}";
    const cases = [_]struct { bytes: []const u8, require_model: bool = false, failure: ?anyerror = null }{
        .{ .bytes = creating ++ "}" },
        .{ .bytes = creating ++ ",\"require_model\":false}" },
        .{ .bytes = creating ++ ",\"require_model\":true}", .require_model = true },
        .{ .bytes = creating ++ ",\"require_model\":1}", .failure = error.InvalidJsonShape },
        .{ .bytes = creating ++ ",\"required_model\":true}", .failure = error.UnexpectedField },
        .{ .bytes = addressed ++ "}" },
        .{ .bytes = addressed ++ ",\"require_model\":true}", .require_model = true },
        .{ .bytes = addressed ++ ",\"require_model\":false}" },
    };
    var digests: [cases.len][32]u8 = undefined;
    for (cases, 0..) |case, index| {
        var used = std.atomic.Value(u64).init(0);
        var retained: ?named_scratch.Owner = null;
        var ingress: Ingress = undefined;
        ingress.init(std.testing.allocator, .{
            .io = io,
            .content_length = case.bytes.len,
            .scratch_path = root[0..root_len],
            .request_number = 44,
            .retained_scratch = &retained,
            .scratch_budget = .{ .used = &used, .limit = 16 },
            .expected_kind = .message,
        });
        defer ingress.deinit();
        if (case.failure) |failure| {
            const result = if (ingress.feed(case.bytes)) |_| ingress.finish() else |err| err;
            try std.testing.expectError(failure, result);
            continue;
        }
        try ingress.feed(case.bytes);
        const request = try ingress.finish();
        defer request.removeTemporaryContent(io) catch unreachable;
        try std.testing.expectEqual(case.require_model, request.message.require_model);
        digests[index] = request.message.semanticDigest();
    }
    try std.testing.expectEqualSlices(u8, &digests[0], &digests[1]);
    try std.testing.expect(!std.mem.eql(u8, &digests[0], &digests[2]));
    try std.testing.expectEqualSlices(u8, &digests[5], &digests[7]);
    try std.testing.expect(!std.mem.eql(u8, &digests[5], &digests[6]));
    try std.testing.expect(!std.mem.eql(u8, &digests[0], &digests[5]));
}

test "incremental ingress preserves grammar and releases both captures after late failure" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root);
    const configure = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"kind\":\"configure\",\"store\":\"s\",\"key\":\"k\",\"session\":\"peer\",\"configuration\":{\"instructions\":\"first\\n\",\"outputSchema\":{}}";
    const cases = [_]struct { bytes: []const u8, kind: protocol.Kind = .configure, failure: ?anyerror = null }{
        .{ .bytes = configure ++ "}" },
        .{ .bytes = configure ++ ",\"require_model\":true}" },
        .{ .bytes = configure ++ ",\"require_model\":t rue}", .failure = error.InvalidJsonShape },
        .{ .bytes = configure ++ "} ", .failure = error.TrailingInput },
        .{ .bytes = configure ++ ",\"extra\":true}", .failure = error.UnexpectedField },
        .{ .bytes = configure ++ ",\"reload_skills\":false}", .failure = error.UnexpectedField },
        .{ .bytes = configure ++ "}", .kind = .session_stop, .failure = error.RouteKindMismatch },
        .{ .bytes = configure, .failure = error.UnexpectedEndOfBody },
    };
    var used = std.atomic.Value(u64).init(0);
    var retained: ?named_scratch.Owner = null;
    var cancelled: Ingress = undefined;
    cancelled.init(std.testing.allocator, .{
        .io = io,
        .content_length = configure.len + 1,
        .scratch_path = root[0..root_len],
        .request_number = 1,
        .retained_scratch = &retained,
        .scratch_budget = .{ .used = &used, .limit = 8 },
        .expected_kind = .configure,
    });
    try cancelled.feed(configure[0 .. configure.len - 2]);
    try std.testing.expect(used.load(.acquire) >= 6);
    cancelled.deinit();
    try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
    try std.testing.expect(retained == null);
    for (cases, 0..) |case, index| {
        for (0..case.bytes.len + 1) |split| {
            var ingress: Ingress = undefined;
            ingress.init(std.testing.allocator, .{
                .io = io,
                .content_length = case.bytes.len,
                .scratch_path = root[0..root_len],
                .request_number = index,
                .retained_scratch = &retained,
                .scratch_budget = .{ .used = &used, .limit = 8 },
                .expected_kind = case.kind,
                .content_faults = .{ .acquire = case.kind != .configure },
            });
            const result: anyerror!*Request = blk: {
                ingress.feed(case.bytes[0..split]) catch |err| break :blk err;
                ingress.feed(case.bytes[split..]) catch |err| break :blk err;
                break :blk ingress.finish();
            };
            if (case.failure) |failure| {
                try std.testing.expectError(failure, result);
            } else {
                const request = try result;
                try std.testing.expectEqual(@as(u64, 8), used.load(.acquire));
                try std.testing.expectEqual(index == 1, request.configure.require_model);
                const fields = [_]ContentField{ request.configure.configuration.instructions, request.configure.configuration.output_schema };
                const expected = [_][]const u8{ "first\n", "{}" };
                for (fields, expected) |field, bytes| {
                    var buffer: [8]u8 = undefined;
                    const range = field.sealedRange().?;
                    const count = try range.file.readPositionalAll(io, buffer[0..@intCast(range.length)], range.offset);
                    try std.testing.expectEqualStrings(bytes, buffer[0..count]);
                }
                try request.removeTemporaryContent(io);
            }
            ingress.deinit();
            try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
            try std.testing.expect(retained == null);
        }
    }
}

test "a request's members may come in any order, and its content lands in its own field" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root);
    const reordered = "{\"configuration\":{\"outputSchema\":{},\"label\":\"Map\",\"tools\":[\"bash\"],\"instructions\":\"first\\n\"},\"require_model\":true,\"session\":\"peer\",\"key\":\"k\",\"store\":\"s\",\"kind\":\"configure\",\"version\":\"" ++ protocol.wire_version ++ "\"}";
    const ordered = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"kind\":\"configure\",\"store\":\"s\",\"key\":\"k\",\"session\":\"peer\",\"configuration\":{\"instructions\":\"first\\n\",\"tools\":[\"bash\"],\"outputSchema\":{},\"label\":\"Map\"},\"require_model\":true}";
    var used = std.atomic.Value(u64).init(0);
    var retained: ?named_scratch.Owner = null;
    var digests: [2][32]u8 = undefined;
    for ([_][]const u8{ ordered, reordered }, 0..) |bytes, index| {
        for (0..bytes.len + 1) |split| {
            var ingress: Ingress = undefined;
            ingress.init(std.testing.allocator, .{
                .io = io,
                .content_length = bytes.len,
                .scratch_path = root[0..root_len],
                .request_number = index,
                .retained_scratch = &retained,
                .scratch_budget = .{ .used = &used, .limit = 8 },
                .expected_kind = .configure,
            });
            defer ingress.deinit();
            try ingress.feed(bytes[0..split]);
            try ingress.feed(bytes[split..]);
            const request = try ingress.finish();
            defer request.removeTemporaryContent(io) catch unreachable;
            const configuration = request.configure.configuration;
            try std.testing.expect(request.configure.require_model);
            try std.testing.expectEqualStrings("Map", configuration.label.value.slice());
            try std.testing.expectEqual(@as(u2, 1), configuration.tools.count);
            const fields = [_]ContentField{ configuration.instructions, configuration.output_schema };
            for (fields, [_][]const u8{ "first\n", "{}" }) |field, expected| {
                var buffer: [8]u8 = undefined;
                const range = field.sealedRange().?;
                const count = try range.file.readPositionalAll(io, buffer[0..@intCast(range.length)], range.offset);
                try std.testing.expectEqualStrings(expected, buffer[0..count]);
            }
            digests[index] = request.configure.semanticDigest();
        }
    }
    try std.testing.expectEqualSlices(u8, &digests[0], &digests[1]);
    try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
}

test "an order-free request still names each member once, carries every required one, and holds content only where its kind allows" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root);
    const header = "\"version\":\"" ++ protocol.wire_version ++ "\",\"store\":\"s\"";
    const value = "{\"value\":\"x\",\"state\":\"value\"}";
    const configuration = "{\"model\":\"custom\",\"effort\":null,\"compactAt\":1000,\"tools\":[],\"permissionMode\":\"ask\"";
    const cases = [_]struct { json: []const u8, failure: ?anyerror = null }{
        .{ .json = "{\"session\":\"x\",\"key\":\"k\",\"kind\":\"session_stop\"," ++ header ++ "}" },
        .{ .json = "{\"text\":" ++ value ++ ",\"session\":\"\",\"key\":\"k\",\"kind\":\"message\",\"configuration\":" ++ configuration ++ ",\"workspace\":\"/old\"}," ++ header ++ "}", .failure = error.UnexpectedField },
        .{ .json = "{\"text\":" ++ value ++ ",\"session\":\"x\",\"key\":\"k\",\"kind\":\"message\",\"store\":\"s\",\"version\":\"" ++ protocol.other_wire_version ++ "\"}", .failure = error.WrongWireVersion },
        .{ .json = "{\"archived\":false,\"session\":\"x\",\"key\":\"k\"," ++ header ++ ",\"kind\":\"session_archive\"}" },
        .{ .json = "{\"target\":{\"operation\":\"2\",\"turn\":\"1\",\"session\":\"x\"},\"key\":\"k\"," ++ header ++ ",\"kind\":\"model_interruption\"}" },
        .{ .json = "{\"text\":" ++ value ++ ",\"sender_handle\":null,\"sender\":{\"session\":\"k7m2qx\",\"store\":\"/s\"},\"session\":\"x\",\"key\":\"k\"," ++ header ++ ",\"kind\":\"message\"}", .failure = error.UnexpectedField },
        .{ .json = "{\"attempt\":\"1\",\"operation\":\"2\",\"failed_response\":\"body\",\"session\":\"x\",\"kind\":\"inspect_session\"," ++ header ++ "}" },
        .{ .json = "{\"session\":\"x\",\"kind\":\"session_stop\"," ++ header ++ "}", .failure = error.MissingField },
        .{ .json = "{\"session\":\"x\",\"key\":\"k\"," ++ header ++ "}", .failure = error.MissingField },
        .{ .json = "{\"session\":\"x\",\"key\":\"k\",\"kind\":\"session_stop\",\"store\":\"s\"}", .failure = error.MissingField },
        .{ .json = "{\"session\":\"x\",\"key\":\"k\",\"kind\":\"session_stop\",\"kind\":\"session_stop\"," ++ header ++ "}", .failure = error.UnexpectedField },
        .{ .json = "{\"session\":\"x\",\"key\":\"k\",\"session\":\"y\",\"kind\":\"session_stop\"," ++ header ++ "}", .failure = error.UnexpectedField },
        .{ .json = "{\"session\":\"x\",\"key\":\"k\",\"kind\":\"session_stop\",\"extra\":[[[[[\"deep\"]]]]]," ++ header ++ "}", .failure = error.InvalidJsonShape },
        .{ .json = "{\"session\":\"x\",\"key\":\"k\",\"kind\":\"session_stop\",\"extra\":{\"a\":[1]}," ++ header ++ "}", .failure = error.UnexpectedField },
        .{ .json = "{\"session\":\"x\",\"key\":\"k\",\"kind\":\"session_stop\",\"extra\":{\"a\":[true,null]}," ++ header ++ "}", .failure = error.UnexpectedField },
        .{ .json = "{\"kind\":\"session_stop\",\"text\":" ++ value ++ ",\"session\":\"x\",\"key\":\"k\"," ++ header ++ "}", .failure = error.UnexpectedField },
        .{ .json = "{\"kind\":\"message\",\"text\":{\"value\":\"x\"},\"session\":\"x\",\"key\":\"k\"," ++ header ++ "}", .failure = error.MissingField },
        .{ .json = "{\"kind\":\"message\",\"text\":{\"state\":\"value\"},\"session\":\"x\",\"key\":\"k\"," ++ header ++ "}", .failure = error.InvalidFieldState },
        .{ .json = "{\"kind\":\"message\",\"configuration\":" ++ configuration ++ ",\"outputSchema\":null,\"instructions\":\"x\"},\"text\":" ++ value ++ ",\"session\":\"\",\"key\":\"k\"," ++ header ++ "}" },
        .{ .json = "{\"configuration\":" ++ configuration ++ ",\"outputSchema\":{},\"instructions\":\"x\"},\"text\":" ++ value ++ ",\"session\":\"\",\"key\":\"k\"," ++ header ++ ",\"kind\":\"message\"}" },
        .{ .json = "{\"configuration\":" ++ configuration ++ ",\"outputSchema\":{},\"instructions\":\"x\"},\"text\":" ++ value ++ ",\"key\":\"k\",\"session\":\"x\"," ++ header ++ ",\"kind\":\"configure\"}", .failure = error.UnexpectedField },
        .{ .json = "{\"configuration\":" ++ configuration ++ "},\"text\":" ++ value ++ ",\"session\":\"x\",\"key\":\"k\"," ++ header ++ ",\"kind\":\"message\"}", .failure = error.UnexpectedField },
    };
    var used = std.atomic.Value(u64).init(0);
    var retained: ?named_scratch.Owner = null;
    for (cases, 0..) |case, index| {
        var ingress: Ingress = undefined;
        ingress.init(std.testing.allocator, .{
            .io = io,
            .content_length = case.json.len,
            .scratch_path = root[0..root_len],
            .request_number = index,
            .retained_scratch = &retained,
            .scratch_budget = .{ .used = &used, .limit = 8 },
        });
        defer ingress.deinit();
        const result = if (ingress.feed(case.json)) |_| ingress.finish() else |err| err;
        if (case.failure) |failure| {
            try std.testing.expectError(failure, result);
            continue;
        }
        const request = try result;
        try request.removeTemporaryContent(io);
    }
    try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
    try std.testing.expect(retained == null);
}

test "observation needs no scratch at a full budget" {
    const json = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"kind\":\"observe_command\",\"store\":\"store\",\"key\":\"key\"}";
    var used = std.atomic.Value(u64).init(3);
    var retained: ?named_scratch.Owner = null;
    var ingress: Ingress = undefined;
    ingress.init(std.testing.allocator, .{
        .io = std.testing.io,
        .content_length = json.len,
        .scratch_path = "unused",
        .request_number = 0,
        .retained_scratch = &retained,
        .scratch_budget = .{ .used = &used, .limit = 3 },
    });
    defer ingress.deinit();
    try ingress.feed(json);
    const request = try ingress.finish();
    try std.testing.expect(request.* == .observe_command);
    try std.testing.expectEqual(@as(u64, 3), used.load(.acquire));
    try std.testing.expect(retained == null);
}

test "schema object custody is canonical and cannot collide with reference-shaped objects" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root);
    const cases = [_]struct { wire: []const u8, canonical: ?[]const u8 = null, invalid: bool = false }{
        .{ .wire = "null" },
        .{ .wire = "{}", .canonical = "{}" },
        .{ .wire = "{ \"description\": \"caf\\u00e9\\/\" }", .canonical = "{\"description\":\"caf\xc3\xa9/\"}" },
        .{ .wire = "{\"description\":\"caf\xc3\xa9/\"}", .canonical = "{\"description\":\"caf\xc3\xa9/\"}" },
        .{ .wire = "{\"state\":\"value\",\"value\":{},\"bytes\":\"0\",\"sha256\":\"not a reference\"}", .canonical = "{\"state\":\"value\",\"value\":{},\"bytes\":\"0\",\"sha256\":\"not a reference\"}" },
        .{ .wire = "[]", .invalid = true },
        .{ .wire = "\"{}\"", .invalid = true },
        .{ .wire = "true", .invalid = true },
        .{ .wire = "5", .invalid = true },
        .{ .wire = "{\"bad\":tru e}", .invalid = true },
    };
    var equivalent: ?[32]u8 = null;
    for (cases, 0..) |case, index| {
        const body = try std.fmt.allocPrint(std.testing.allocator, "{{\"version\":\"{s}\",\"kind\":\"configure\",\"store\":\"s\",\"key\":\"k\",\"session\":\"k7m2qx\",\"configuration\":{{\"outputSchema\":{s}}}}}", .{ protocol.wire_version, case.wire });
        defer std.testing.allocator.free(body);
        var retained: ?named_scratch.Owner = null;
        var used = std.atomic.Value(u64).init(0);
        const ingress = try std.testing.allocator.create(Ingress);
        defer std.testing.allocator.destroy(ingress);
        ingress.init(std.testing.allocator, .{ .io = io, .content_length = body.len, .scratch_path = root[0..root_len], .request_number = index, .retained_scratch = &retained, .scratch_budget = .{ .used = &used, .limit = 1024 } });
        defer ingress.deinit();
        const result = blk: {
            for (body) |byte| ingress.feed(&.{byte}) catch |err| break :blk err;
            break :blk ingress.finish();
        };
        if (case.invalid) {
            if (result) |_| return error.TestUnexpectedResult else |_| {}
        } else {
            const request = try result;
            defer request.removeTemporaryContent(io) catch unreachable;
            const field = &request.configure.configuration.output_schema;
            if (case.canonical) |expected| {
                try std.testing.expect(field.hasFile());
                try std.testing.expectEqual(expected.len, field.length);
                try std.testing.expectEqualSlices(u8, &protocol.contentDigest(expected), &field.digest);
                if (index == 2) equivalent = request.configure.semanticDigest();
                if (index == 3) try std.testing.expectEqualSlices(u8, &equivalent.?, &request.configure.semanticDigest());
            } else try std.testing.expectEqual(.explicit_null, field.state);
        }
        ingress.deinit();
        try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
        try std.testing.expect(retained == null);
    }
}

test "APV-1 action publication captures exact decoded content" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root);
    const cases = [_]struct { body: []const u8, expected: ?[]const u8 = null, failure: ?anyerror = null, kind: protocol.Kind = .action_publish }{
        .{ .body = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"kind\":\"action_publish\",\"store\":\"s\",\"handle\":\"abc\",\"key\":\"k\",\"value\":\"line\\n\\u00e9\"}", .expected = "line\né" },
        .{ .body = "{\"value\":\"\",\"key\":\"k\",\"handle\":\"abc\",\"store\":\"s\",\"kind\":\"action_publish\",\"version\":\"" ++ protocol.wire_version ++ "\"}", .expected = "" },
    };
    var used = std.atomic.Value(u64).init(0);
    var retained: ?named_scratch.Owner = null;
    for (cases, 0..) |case, index| {
        const ingress = try std.testing.allocator.create(Ingress);
        defer std.testing.allocator.destroy(ingress);
        ingress.init(std.testing.allocator, .{ .io = io, .content_length = case.body.len, .scratch_path = root[0..root_len], .request_number = index, .retained_scratch = &retained, .scratch_budget = .{ .used = &used, .limit = protocol.max_action_value_bytes }, .expected_kind = case.kind });
        const result: anyerror!*Request = blk: {
            for (case.body) |byte| ingress.feed(&.{byte}) catch |err| break :blk err;
            break :blk ingress.finish();
        };
        const request = try result;
        var bytes: [16]u8 = undefined;
        const n = try request.action_publish.text.file.?.readPositionalAll(io, &bytes, 0);
        try std.testing.expectEqualStrings(case.expected.?, bytes[0..n]);
        try request.removeTemporaryContent(io);
        ingress.deinit();
        try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
        try std.testing.expect(retained == null);
    }
}

test "an app call claim pairs each tool name with its hex digest, and a result captures the app's answer" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root);
    const digest = "00000000000000000000000000000000000000000000000000000000000000ab";
    const head = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"kind\":\"app_call_claim\",\"store\":\"s\",\"lane\":\"k7m2qx\",\"line\":\"5\",\"claim\":\"9\",\"served\":";
    const cases = [_]struct { body: []const u8, kind: protocol.Kind, failure: ?anyerror = null }{
        .{ .body = head ++ "[{\"name\":\"ask\",\"digest\":\"" ++ digest ++ "\"},{\"digest\":\"" ++ digest ++ "\",\"name\":\"tell\"}]}", .kind = .app_call_claim },
        .{ .body = head ++ "[]}", .kind = .app_call_claim, .failure = error.InvalidJsonShape },
        .{ .body = head ++ "[{\"name\":\"ask\",\"digest\":\"abc\"}]}", .kind = .app_call_claim, .failure = error.InvalidJsonShape },
        .{ .body = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"kind\":\"app_call_result\",\"store\":\"s\",\"handle\":\"00000000000000000000000000000000\",\"outcome\":\"succeeded\",\"value\":\"\"}", .kind = .app_call_result, .failure = error.InvalidJsonShape },
        .{ .body = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"kind\":\"app_call_result\",\"store\":\"s\",\"handle\":\"00000000000000000000000000000000\",\"outcome\":\"failed\",\"value\":\"no\\n\"}", .kind = .app_call_result },
    };
    var used = std.atomic.Value(u64).init(0);
    var retained: ?named_scratch.Owner = null;
    for (cases, 0..) |case, index| {
        const ingress = try std.testing.allocator.create(Ingress);
        defer std.testing.allocator.destroy(ingress);
        ingress.init(std.testing.allocator, .{ .io = io, .content_length = case.body.len, .scratch_path = root[0..root_len], .request_number = index, .retained_scratch = &retained, .scratch_budget = .{ .used = &used, .limit = protocol.max_action_value_bytes }, .expected_kind = case.kind });
        defer ingress.deinit();
        const result: anyerror!*Request = blk: {
            ingress.feed(case.body) catch |err| break :blk err;
            break :blk ingress.finish();
        };
        if (case.failure) |failure| {
            try std.testing.expectError(failure, result);
            continue;
        }
        const request = try result;
        defer request.removeTemporaryContent(io) catch unreachable;
        switch (request.*) {
            .app_call_claim => |claim| {
                try std.testing.expectEqual(@as(u64, 5), claim.line);
                try std.testing.expectEqual(@as(u64, 9), claim.claim);
                try std.testing.expectEqual(@as(usize, 2), claim.served_len);
                try std.testing.expectEqualStrings("tell", claim.served[1].name.slice());
                try std.testing.expectEqual(@as(u8, 0xab), claim.served[1].digest[31]);
            },
            .app_call_result => |*answer| {
                try std.testing.expectEqual(protocol.AppCallOutcome.failed, answer.outcome);
                var bytes: [8]u8 = undefined;
                const n = try answer.text.file.?.readPositionalAll(io, &bytes, 0);
                try std.testing.expectEqualStrings("no\n", bytes[0..n]);
            },
            else => return error.TestUnexpectedResult,
        }
    }
    try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
}

test "APV-11 invalid publication requests release scratch" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root);
    const cases = [_]struct { body: []const u8, expected: ?[]const u8 = null, failure: ?anyerror = null, kind: protocol.Kind = .action_publish }{
        .{ .body = "{\"value\":\"abc\",\"kind\":\"host_info\",\"store\":\"s\",\"version\":\"" ++ protocol.wire_version ++ "\"}", .kind = .host_info, .failure = error.UnexpectedField },
        .{ .body = "{\"value\":\"abc\",\"key\":\"\",\"handle\":\"abc\",\"store\":\"s\",\"kind\":\"action_publish\",\"version\":\"" ++ protocol.wire_version ++ "\"}", .failure = error.InvalidKey },
    };
    var used = std.atomic.Value(u64).init(0);
    var retained: ?named_scratch.Owner = null;
    for (cases, 0..) |case, index| {
        const ingress = try std.testing.allocator.create(Ingress);
        defer std.testing.allocator.destroy(ingress);
        ingress.init(std.testing.allocator, .{ .io = io, .content_length = case.body.len, .scratch_path = root[0..root_len], .request_number = index, .retained_scratch = &retained, .scratch_budget = .{ .used = &used, .limit = protocol.max_action_value_bytes }, .expected_kind = case.kind });
        const result: anyerror!*Request = blk: {
            for (case.body) |byte| ingress.feed(&.{byte}) catch |err| break :blk err;
            break :blk ingress.finish();
        };
        try std.testing.expectError(case.failure.?, result);
        ingress.deinit();
        try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
        try std.testing.expect(retained == null);
    }
}

test "APV-2 action publication enforces the decoded byte limit" {
    {
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root_len = try tmp.dir.realPath(io, &root);
        const prefix = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"kind\":\"action_publish\",\"store\":\"s\",\"handle\":\"h\",\"key\":\"k\",\"value\":\"";
        const suffix = "\"}";
        const payload = try std.testing.allocator.alloc(u8, 16 * 1024);
        defer std.testing.allocator.free(payload);
        @memset(payload, 'a');
        var used = std.atomic.Value(u64).init(0);
        var retained: ?named_scratch.Owner = null;
        const ingress = try std.testing.allocator.create(Ingress);
        defer std.testing.allocator.destroy(ingress);
        ingress.init(std.testing.allocator, .{ .io = io, .content_length = prefix.len + payload.len + suffix.len, .scratch_path = root[0..root_len], .request_number = 41, .retained_scratch = &retained, .scratch_budget = .{ .used = &used, .limit = 32 * 1024 }, .expected_kind = .action_publish });
        try ingress.feed(prefix);
        try ingress.feed(payload);
        try ingress.feed(suffix);
        const request = try ingress.finish();
        const actual = try std.testing.allocator.alloc(u8, payload.len);
        defer std.testing.allocator.free(actual);
        const n = try request.action_publish.text.file.?.readPositionalAll(io, actual, 0);
        try std.testing.expectEqualSlices(u8, payload, actual[0..n]);
        try request.removeTemporaryContent(io);
        ingress.deinit();
        try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
        try std.testing.expect(retained == null);
    }
    {
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root_len = try tmp.dir.realPath(io, &root);
        const prefix = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"kind\":\"action_publish\",\"store\":\"s\",\"handle\":\"h\",\"key\":\"k\",\"value\":\"";
        const suffix = "\"}";
        const payload = try std.testing.allocator.alloc(u8, 16 * 1024 + 1);
        defer std.testing.allocator.free(payload);
        @memset(payload, 'x');
        var used = std.atomic.Value(u64).init(0);
        var retained: ?named_scratch.Owner = null;
        const ingress = try std.testing.allocator.create(Ingress);
        defer std.testing.allocator.destroy(ingress);
        ingress.init(std.testing.allocator, .{ .io = io, .content_length = prefix.len + payload.len + suffix.len, .scratch_path = root[0..root_len], .request_number = 42, .retained_scratch = &retained, .scratch_budget = .{ .used = &used, .limit = 32 * 1024 }, .expected_kind = .action_publish });
        try ingress.feed(prefix);
        try std.testing.expectError(error.ContentTooLarge, ingress.feed(payload));
        ingress.deinit();
        try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
        try std.testing.expect(retained == null);
    }
}

test "SH-63 wire image decoding streams standard base64 into capture" {
    const Capture = @import("InputCapture.zig");
    const jpeg = @embedFile("testing/fixtures/input-baseline.jpg");
    var encoded: [std.base64.standard.Encoder.calcSize(jpeg.len)]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&encoded, jpeg);
    for ([_]enum { valid, incomplete, invalid, trailing }{ .valid, .incomplete, .invalid, .trailing }) |scenario| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const spool = try tmp.dir.createFile(std.testing.io, "spool", .{ .read = true });
        const index = try tmp.dir.createFile(std.testing.io, "index", .{ .read = true });
        var used: std.atomic.Value(u64) = .init(0);
        var capture: Capture = undefined;
        capture.init(std.testing.io, spool, index, .{ .used = &used, .limit = 100000 });
        defer capture.close();
        try capture.beginUnknown(.{ .image = .{} });
        var sink: PartSink = .{ .capture = &capture, .image = true };
        var decoder: protocol.StringDecoder = .{};
        switch (scenario) {
            .valid => {
                for (encoded) |byte| try std.testing.expect(!try decoder.feed(byte, &sink));
                try std.testing.expect(try decoder.feed('"', &sink));
                try capture.endImage(.jpeg);
                const loan = try capture.seal();
                var cursor = loan.cursor();
                const part = (try cursor.next()).?;
                try std.testing.expectEqualSlices(u8, &protocol.contentDigest(jpeg), &part.range.digest);
                try std.testing.expectEqual(@as(u64, jpeg.len), part.range.length);
            },
            .incomplete => {
                _ = try decoder.feed('A', &sink);
                try std.testing.expectError(error.InvalidBase64, decoder.feed('"', &sink));
            },
            .invalid => {
                for ("AAA") |byte| _ = try decoder.feed(byte, &sink);
                try std.testing.expectError(error.InvalidBase64, decoder.feed('!', &sink));
            },
            .trailing => {
                for ("YQ==") |byte| _ = try decoder.feed(byte, &sink);
                try std.testing.expectError(error.InvalidBase64, decoder.feed('A', &sink));
            },
        }
    }
}

const ordered_message_header = "\"version\":\"" ++ protocol.wire_version ++ "\",\"kind\":\"message\",\"store\":\"s\",\"key\":\"k\",\"session\":\"k7m2qx\"";

test "SH-64 ordered Message parts stream and reject invalid media" {
    const jpeg = @embedFile("testing/fixtures/input-baseline.jpg");
    var encoded_jpeg: [std.base64.standard.Encoder.calcSize(jpeg.len)]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&encoded_jpeg, jpeg);
    const png = @embedFile("codecs/fixtures/image-input/pixel.png");
    var encoded_png: [std.base64.standard.Encoder.calcSize(png.len)]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&encoded_png, png);
    const media = @import("input_media.zig");
    const cases = [_]struct {
        data: []const u8,
        mime: []const u8,
        image: []const u8 = "",
        separator: []const u8 = ",",
        tail: []const u8 = "",
        failure: ?anyerror = null,
    }{
        .{ .data = &encoded_jpeg, .mime = "image/jpeg", .image = jpeg },
        .{ .data = &encoded_png, .mime = "image/png", .image = png },
        .{ .data = media.fixtureBase64(media.gif_fixture), .mime = "image/gif", .image = media.gif_fixture },
        .{ .data = media.fixtureBase64(media.webp_fixture), .mime = "image/webp", .image = media.webp_fixture },
        .{ .data = media.fixtureBase64(media.animated_gif), .mime = "image/gif", .failure = error.AnimatedImage },
        .{ .data = &encoded_jpeg, .mime = "image/png", .failure = error.ImageMimeMismatch },
        .{ .data = &encoded_png, .mime = "image/jpeg", .failure = error.ImageMimeMismatch },
        .{ .data = &encoded_jpeg, .mime = "image/gif", .failure = error.ImageMimeMismatch },
        .{ .data = &encoded_jpeg, .mime = "image/webp", .failure = error.ImageMimeMismatch },
        .{ .data = &encoded_jpeg, .mime = "image/bmp", .failure = error.UnsupportedImage },
        .{ .data = &encoded_png, .mime = "Image/PNG", .failure = error.UnsupportedImage },
        .{ .data = "!!!!", .mime = "image/jpeg", .failure = error.InvalidBase64 },
        .{ .data = &encoded_jpeg, .mime = "image/jpeg", .separator = "", .failure = error.InvalidJsonShape },
        .{ .data = &encoded_jpeg, .mime = "image/jpeg", .tail = ",", .failure = error.InvalidJsonShape },
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root);
    for (cases) |case| for ([_]bool{ false, true }) |parts_first| for ([_]bool{ false, true }) |fragmented| {
        const body = try std.fmt.allocPrint(std.testing.allocator, "{{{s}\"parts\":[{{\"text\":\"before\",\"type\":\"text\"}}{s}{{\"data\":\"{s}\",\"mime\":\"{s}\",\"type\":\"image\"}},{{\"type\":\"text\",\"text\":\"after\"}}{s}]{s}}}", .{
            if (parts_first) "" else ordered_message_header ++ ",",
            case.separator,
            case.data,
            case.mime,
            case.tail,
            if (parts_first) "," ++ ordered_message_header else "",
        });
        defer std.testing.allocator.free(body);
        var used: std.atomic.Value(u64) = .init(0);
        var retained: ?named_scratch.Owner = null;
        var ingress: Ingress = undefined;
        ingress.init(std.testing.allocator, .{ .io = std.testing.io, .content_length = body.len, .scratch_path = root[0..root_len], .request_number = 12, .retained_scratch = &retained, .scratch_budget = .{ .used = &used, .limit = 100000 } });
        defer {
            ingress.deinit();
            std.testing.expectEqual(@as(u64, 0), used.load(.acquire)) catch unreachable;
            std.testing.expect(retained == null) catch unreachable;
        }
        const delivered: anyerror!void = delivered: {
            if (!fragmented) break :delivered ingress.feed(body);
            for (body) |byte| ingress.feed(&.{byte}) catch |err| break :delivered err;
            break :delivered {};
        };
        if (case.failure) |failure| {
            try std.testing.expectError(failure, delivered);
            try std.testing.expect(ingress.parts_loan == null);
            continue;
        }
        try delivered;
        const request = try ingress.finish();
        try std.testing.expectEqual(protocol.FieldState.omitted, request.message.text.state);
        var cursor = ingress.parts_loan.?.cursor();
        for ([_][]const u8{ "before", case.image, "after" }, 0..) |expected, ordinal| {
            const part = (try cursor.next()).?;
            try std.testing.expect((part.kind == .image) == (ordinal == 1));
            const actual = try std.testing.allocator.alloc(u8, expected.len);
            defer std.testing.allocator.free(actual);
            try std.testing.expectEqual(@as(u64, expected.len), part.range.length);
            try std.testing.expectEqual(expected.len, try part.range.file.readPositionalAll(std.testing.io, actual, part.range.offset));
            try std.testing.expectEqualSlices(u8, expected, actual);
        }
        try std.testing.expect((try cursor.next()) == null);
    };
}

test "SH-66 part ingress failures release scratch without publishing a loan" {
    for ([_]enum { acquire, write, seal, budget }{ .acquire, .write, .seal, .budget }) |scenario| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root_len = try tmp.dir.realPath(std.testing.io, &root);
        var used: std.atomic.Value(u64) = .init(0);
        var retained: ?named_scratch.Owner = null;
        const body = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"kind\":\"message\",\"store\":\"s\",\"key\":\"k\",\"session\":\"k7m2qx\",\"parts\":[{\"type\":\"text\",\"text\":\"hello\"}]}";
        var ingress: Ingress = undefined;
        ingress.init(std.testing.allocator, .{
            .io = std.testing.io,
            .content_length = body.len,
            .scratch_path = root[0..root_len],
            .request_number = 13,
            .retained_scratch = &retained,
            .scratch_budget = .{ .used = &used, .limit = if (scenario == .budget) 4 else 10000 },
            .content_faults = .{ .acquire = scenario == .acquire, .write = scenario == .write, .seal = scenario == .seal },
        });
        switch (scenario) {
            .acquire => try std.testing.expectError(error.InjectedContentAcquireFailure, ingress.feed(body)),
            .write => try std.testing.expectError(error.InjectedContentWriteFailure, ingress.feed(body)),
            .budget => try std.testing.expectError(error.ScratchCapacityExhausted, ingress.feed(body)),
            .seal => {
                try ingress.feed(body);
                try std.testing.expectError(error.InjectedContentSealFailure, ingress.finish());
            },
        }
        try std.testing.expect(ingress.parts_loan == null);
        ingress.deinit();
        try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
        try std.testing.expect(retained == null);
    }
}

test "SH-67 ordered wire input accepts the part limit and refuses the next part" {
    const maximum = @import("input_parts.zig").max_parts;
    for ([_]usize{ maximum, maximum + 1 }) |count| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root_len = try tmp.dir.realPath(std.testing.io, &root);
        var body: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer body.deinit();
        try body.writer.writeAll("{\"version\":\"" ++ protocol.wire_version ++ "\",\"kind\":\"message\",\"store\":\"s\",\"key\":\"k\",\"session\":\"k7m2qx\",\"parts\":[");
        var last_part: usize = 0;
        for (0..count) |index| {
            last_part = body.written().len;
            if (index != 0) try body.writer.writeByte(',');
            try body.writer.print("{{\"type\":\"text\",\"text\":\"p{d}\"}}", .{index});
        }
        try body.writer.writeAll("]}");
        var used: std.atomic.Value(u64) = .init(0);
        var retained: ?named_scratch.Owner = null;
        var ingress: Ingress = undefined;
        ingress.init(std.testing.allocator, .{ .io = std.testing.io, .content_length = body.written().len, .scratch_path = root[0..root_len], .request_number = 14, .retained_scratch = &retained, .scratch_budget = .{ .used = &used, .limit = 2 * 1024 * 1024 } });
        defer ingress.deinit();
        try ingress.feed(body.written()[0..last_part]);
        if (count > maximum) {
            try std.testing.expectError(error.TooManyInputParts, ingress.feed(body.written()[last_part..]));
            try std.testing.expect(ingress.parts_loan == null);
        } else {
            try ingress.feed(body.written()[last_part..]);
            _ = try ingress.finish();
            try std.testing.expectEqual(@as(u32, maximum), ingress.parts_loan.?.count);
            var cursor = ingress.parts_loan.?.cursor();
            var wanted: [16]u8 = undefined;
            var bytes: [16]u8 = undefined;
            for (0..maximum) |index| {
                const expected = try std.fmt.bufPrint(&wanted, "p{d}", .{index});
                const part = (try cursor.next()).?;
                try std.testing.expect(part.kind == .text);
                try std.testing.expectEqual(@as(u64, expected.len), part.range.length);
                const read = try part.range.file.readPositionalAll(std.testing.io, bytes[0..expected.len], part.range.offset);
                try std.testing.expectEqualStrings(expected, bytes[0..read]);
            }
            try std.testing.expect((try cursor.next()) == null);
        }
    }
}

test "MCP management preserves a fragmented nested command until dispatch" {
    const command =
        \\{"operation":"add","name":"docs","config":{"stdio":{"command":"demo","args":["x y"],"env":{"TOKEN":{"env":"DEMO_TOKEN"}}}}}
    ;
    var body: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer body.deinit();
    try protocol.writeShape(&body.writer, protocol.mcp_manage.request, .{ "store", command });
    var retained: ?named_scratch.Owner = null;
    var ingress: Ingress = undefined;
    ingress.init(std.testing.allocator, .{
        .io = std.testing.io,
        .content_length = body.written().len,
        .scratch_path = "",
        .request_number = 1,
        .retained_scratch = &retained,
        .expected_kind = .mcp_manage,
    });
    defer ingress.deinit();
    for (body.written(), 0..) |_, i| try ingress.feed(body.written()[i..][0..1]);
    const request = try ingress.finish();
    try std.testing.expectEqualStrings(command, request.mcp_manage.command);
    try std.testing.expectEqualStrings("store", request.store());
}
