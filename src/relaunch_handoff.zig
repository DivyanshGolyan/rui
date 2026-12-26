const std = @import("std");
const c = @import("posix");
const Input = @import("SessionInput.zig");
const session_id = @import("session_id.zig");
const protocol = @import("protocol.zig");
const upgrade_status = @import("upgrade_status.zig");
const TerminalText = @import("TerminalText.zig");
const stderr = @import("stderr.zig");
const digest_hex_len = @import("draft_image_store.zig").digest_hex_len;
const store_owner_hex_len = @import("draft_image_store.zig").owner_hex_len;

pub const Entry = struct {
    id: []const u8,
    snapshot: Input.Snapshot,
    images: []const []const u8 = &.{},

    pub fn jsonStringify(self: Entry, json: anytype) !void {
        try json.beginObject();
        try json.objectField("id");
        try json.write(self.id);
        try json.objectField("snapshot");
        try json.write(self.snapshot);
        if (self.images.len != 0) {
            try json.objectField("images");
            try json.write(self.images);
        }
        try json.endObject();
    }
};
pub const Prospect = struct {
    active: bool,
    connection: []const u8,
    model: []const u8,
    effort: ?protocol.ReasoningEffort,
    workspace: []const u8,
    preferred_effort: ?protocol.ReasoningEffort,
    permission: ?protocol.PermissionMode,
    snapshot: Input.Snapshot,
    images: []const []const u8 = &.{},
};

pub const ImageStore = struct {
    owner: []const u8,
    fd: i32,
};
pub const Window = struct {
    pub const limit = 96 * 1024;
    bytes: []const u8 = "",

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, _: std.json.ParseOptions) !Window {
        if (try source.peekNextTokenType() != .string) {
            try source.skipValue();
            return .{};
        }
        var bytes: std.ArrayList(u8) = .empty;
        var drop_window = false;
        while (true) {
            const token = try source.next();
            const piece: []const u8 = switch (token) {
                .string, .partial_string => |chunk| chunk,
                .partial_string_escaped_1 => |*chunk| chunk,
                .partial_string_escaped_2 => |*chunk| chunk,
                .partial_string_escaped_3 => |*chunk| chunk,
                .partial_string_escaped_4 => |*chunk| chunk,
                else => unreachable,
            };
            if (piece.len > limit - bytes.items.len) drop_window = true;
            if (!drop_window) bytes.appendSlice(allocator, piece) catch {
                drop_window = true;
            };
            if (token == .string) return if (drop_window) .{} else .{ .bytes = bytes.items };
        }
    }
};

pub const Payload = struct {
    v: u8,
    store: []const u8,
    open: ?[]const u8 = null,
    overview: Input.Snapshot,
    drafts: []const Entry,
    line: []const u8,
    prospect: ?Prospect = null,
    image_store: ?ImageStore = null,
    window: Window = .{},

    pub fn jsonStringify(self: Payload, json: anytype) !void {
        try json.beginObject();
        inline for (.{ "v", "store", "open", "overview", "drafts", "line" }) |field| {
            try json.objectField(field);
            try json.write(@field(self, field));
        }
        if (self.prospect) |prospect| {
            try json.objectField("prospect");
            try json.write(prospect);
        }
        if (self.image_store) |image_store| {
            try json.objectField("image_store");
            try json.write(image_store);
        }
        if (self.window.bytes.len != 0 and self.window.bytes.len <= Window.limit) {
            try json.objectField("window");
            try json.write(self.window.bytes);
        }
        try json.endObject();
    }
};

const directory_name = ".rui-relaunch";
const name_bytes = 32 + ".json".len;
const max_drafts = std.math.pow(usize, session_id.alphabet.len, session_id.bytes);
const max_snapshot_bytes = 6 * Input.capacity + 256;
const max_images_bytes = Input.max_images * (digest_hex_len + 3);
const max_entry_bytes = max_snapshot_bytes + max_images_bytes + 6 * session_id.bytes + 64;
pub const max_encoded_bytes = (max_drafts + 1) * max_entry_bytes +
    6 * (protocol.max_store_bytes + upgrade_status.max_line_bytes) + 256 + max_images_bytes + 128;

pub fn encode(gpa: std.mem.Allocator, payload: Payload) ![]u8 {
    try validate(gpa, payload, payload.store);
    if (payload.window.bytes.len != 0) {
        if (std.json.Stringify.valueAlloc(gpa, payload, .{})) |bytes| {
            if (bytes.len <= max_encoded_bytes) return bytes;
            gpa.free(bytes);
        } else |_| {}
    }
    var essential = payload;
    essential.window = .{};
    return std.json.Stringify.valueAlloc(gpa, essential, .{});
}

pub fn decode(gpa: std.mem.Allocator, bytes: []const u8, store: []const u8) !std.json.Parsed(Payload) {
    if (bytes.len > max_encoded_bytes) return error.HandoffTooLarge;
    var scanner = std.json.Scanner.initCompleteInput(gpa, bytes);
    defer scanner.deinit();
    return parse(gpa, &scanner, store);
}

fn parse(gpa: std.mem.Allocator, source: anytype, store: []const u8) !std.json.Parsed(Payload) {
    const parsed = try std.json.parseFromTokenSource(Payload, gpa, source, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    });
    errdefer parsed.deinit();
    try validate(gpa, parsed.value, store);
    return parsed;
}

fn validate(gpa: std.mem.Allocator, payload: Payload, store: []const u8) !void {
    if (payload.v != 1 and payload.v != 2 and (payload.v != 3 or payload.prospect == null)) return error.UnsupportedHandoffVersion;
    if (payload.prospect != null and payload.v != 3) return error.UnsupportedHandoffVersion;
    if (payload.store.len == 0 or payload.store.len > protocol.max_store_bytes or
        !std.mem.eql(u8, payload.store, store)) return error.HandoffStoreMismatch;
    if (payload.open) |id| if (!session_id.valid(id)) return error.InvalidHandoffSession;
    if (payload.line.len > upgrade_status.max_line_bytes or !std.unicode.utf8ValidateSlice(payload.line))
        return error.InvalidHandoffLine;
    try validateSnapshot(payload.overview);
    if (payload.drafts.len > max_drafts) return error.HandoffTooLarge;
    var seen: std.AutoHashMap(u32, void) = .init(gpa);
    defer seen.deinit();
    if (payload.image_store) |image_store| if (image_store.fd < 0 or image_store.owner.len != store_owner_hex_len) return error.InvalidHandoffDraft;
    for (payload.drafts) |draft| {
        if (draft.images.len != 0) {
            if (payload.v < 2) return error.InvalidHandoffDraft;
            try validateImages(payload, draft.images);
        }
        if (!session_id.valid(draft.id)) return error.InvalidHandoffSession;
        try validateSnapshot(draft.snapshot);
        var key: u32 = 0;
        for (draft.id) |byte| key = (key << 5) | @as(u32, @intCast(std.mem.indexOfScalar(u8, session_id.alphabet, byte).?));
        const entry = try seen.getOrPut(key);
        if (entry.found_existing) return error.DuplicateHandoffDraft;
    }
    if (payload.prospect) |prospect| {
        if (prospect.active and payload.open != null) return error.InvalidHandoffSession;
        if (@import("connection.zig").Name.parse(prospect.connection) == null or
            (prospect.model.len != 0 and !@import("model_capability.zig").validModelSyntax(prospect.model)) or
            prospect.workspace.len > protocol.max_workspace_bytes or !std.fs.path.isAbsolute(prospect.workspace) or
            !std.unicode.utf8ValidateSlice(prospect.workspace) or prospect.snapshot.anchor != null) return error.InvalidHandoffDraft;
        try validateSnapshot(prospect.snapshot);
        try validateImages(payload, prospect.images);
    }
}

fn validateImages(payload: Payload, images: []const []const u8) !void {
    if (images.len == 0) return;
    if (payload.image_store == null) return error.InvalidHandoffDraft;
    try checkImageNames(images);
}

pub fn checkImageNames(names: []const []const u8) error{InvalidHandoffDraft}!void {
    if (names.len > Input.max_images) return error.InvalidHandoffDraft;
    for (names) |name| _ = try imageDigest(name);
}

test "a handoff names at most a draft's images, each by its lowercase hex digest" {
    const gpa = std.testing.allocator;
    const lower = "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff";
    var digest: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&digest, lower);
    const most = try gpa.alloc([]const u8, Input.max_images);
    defer gpa.free(most);
    @memset(most, lower);
    const too_many = try gpa.alloc([]const u8, Input.max_images + 1);
    defer gpa.free(too_many);
    @memset(too_many, lower);
    const Row = struct { names: []const []const u8, want: error{InvalidHandoffDraft}!void };
    for ([_]Row{
        .{ .names = &.{}, .want = {} },
        .{ .names = &.{lower}, .want = {} },
        .{ .names = &.{ lower, lower }, .want = {} },
        .{ .names = most, .want = {} },
        .{ .names = too_many, .want = error.InvalidHandoffDraft },
        .{ .names = &.{"00112233445566778899AABBCCDDEEFF00112233445566778899AABBCCDDEEFF"}, .want = error.InvalidHandoffDraft },
        .{ .names = &.{lower[1..]}, .want = error.InvalidHandoffDraft },
        .{ .names = &.{lower ++ "0"}, .want = error.InvalidHandoffDraft },
        .{ .names = &.{""}, .want = error.InvalidHandoffDraft },
        .{ .names = &.{"g0112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"}, .want = error.InvalidHandoffDraft },
        .{ .names = &.{ lower, "../escape" }, .want = error.InvalidHandoffDraft },
    }) |row| try std.testing.expectEqual(row.want, checkImageNames(row.names));
    try std.testing.expectEqualSlices(u8, &digest, &try imageDigest(lower));
}

pub fn imageDigest(name: []const u8) error{InvalidHandoffDraft}![32]u8 {
    var digest: [32]u8 = undefined;
    if (name.len != digest_hex_len) return error.InvalidHandoffDraft;
    for (name) |byte| switch (byte) {
        '0'...'9', 'a'...'f' => {},
        else => return error.InvalidHandoffDraft,
    };
    _ = std.fmt.hexToBytes(&digest, name) catch return error.InvalidHandoffDraft;
    return digest;
}

fn validateSnapshot(snapshot: Input.Snapshot) !void {
    if (snapshot.bytes.len > Input.capacity or snapshot.cursor > snapshot.bytes.len or
        !std.unicode.utf8ValidateSlice(snapshot.bytes)) return error.InvalidHandoffDraft;
    if (snapshot.cursor < snapshot.bytes.len and snapshot.bytes[snapshot.cursor] & 0xc0 == 0x80)
        return error.InvalidHandoffDraft;
}

pub fn writeEncoded(init: std.process.Init, home: []const u8, bytes: []const u8) ![]const u8 {
    if (bytes.len > max_encoded_bytes) return error.HandoffTooLarge;
    var directory = try openDirectory(init.io, home, true);
    defer directory.close(init.io);
    var random: [16]u8 = undefined;
    try std.Io.randomSecure(init.io, &random);
    var name_buffer: [name_bytes]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buffer, "{s}.json", .{std.fmt.bytesToHex(random, .lower)});
    const path = try std.fs.path.join(init.gpa, &.{ home, directory_name, name });
    errdefer init.gpa.free(path);
    const file = try directory.createFile(init.io, name, .{
        .exclusive = true,
        .permissions = .fromMode(0o600),
    });
    defer file.close(init.io);
    errdefer _ = discardAt(init, directory, name, path);
    try validateFile(file);
    try file.writeStreamingAll(init.io, bytes);
    return path;
}

fn pendingSlot(environment: *std.process.Environ.Map) ?*[]const u8 {
    const slot = environment.getPtr("RUI_RELAUNCH") orelse return null;
    return if (slot.*.len == 0) null else slot;
}

pub fn pending(environment: *std.process.Environ.Map) bool {
    return pendingSlot(environment) != null;
}

pub fn read(init: std.process.Init, home: []const u8, store: []const u8) !?std.json.Parsed(Payload) {
    const slot = pendingSlot(init.environ_map) orelse return null;
    const path = slot.*;
    slot.* = "";
    defer init.environ_map.allocator.free(path);
    const name = handoffName(home, path) catch return null;
    var directory = openDirectory(init.io, home, false) catch |err| switch (err) {
        error.InvalidHandoffHome, error.InsecureHandoffDirectory, error.HandoffNotOwned => return null,
        error.FileNotFound, error.NotDir, error.SymLinkLoop, error.NameTooLong, error.BadPathName => return null,
        else => return err,
    };
    defer directory.close(init.io);
    const filename = try std.posix.toPosixPath(name);
    const fd = std.posix.openatZ(directory.handle, &filename, .{
        .ACCMODE = .RDONLY,
        .NONBLOCK = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0) catch |err| {
        defer _ = discardAt(init, directory, name, path);
        switch (err) {
            error.FileNotFound, error.SymLinkLoop, error.IsDir, error.NoDevice => return null,
            error.AccessDenied, error.PermissionDenied => {
                var stat: c.struct_stat = undefined;
                if (c.fstatat(directory.handle, &filename, &stat, c.AT_SYMLINK_NOFOLLOW) == 0)
                    validatePrivateFile(stat) catch return null;
            },
            else => {},
        }
        return err;
    };
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    defer file.close(init.io);
    validateFile(file) catch |err| {
        _ = discardAt(init, directory, name, path);
        return switch (err) {
            error.InsecureHandoffFile, error.HandoffNotOwned => null,
            else => err,
        };
    };
    if (!discardAt(init, directory, name, path)) return error.HandoffCleanupFailed;
    const stat = try file.stat(init.io);
    if (stat.size > max_encoded_bytes) return null;
    var buffer: [1024]u8 = undefined;
    var file_reader = file.reader(init.io, &.{});
    var limited = file_reader.interface.limited(.limited64(stat.size), &buffer);
    var source = std.json.Reader.init(init.gpa, &limited.interface);
    defer source.deinit();
    const parsed = parse(init.gpa, &source, store) catch |err| switch (err) {
        error.ReadFailed => return file_reader.err orelse err,
        error.OutOfMemory => return err,
        error.SyntaxError, error.EndOfStream, error.UnexpectedEndOfInput, error.UnexpectedToken => return null,
        error.InvalidCharacter, error.InvalidNumber, error.InvalidEnumTag, error.Overflow => return null,
        error.ValueTooLong, error.LengthMismatch, error.DuplicateField, error.UnknownField, error.MissingField => return null,
        error.UnsupportedHandoffVersion, error.HandoffStoreMismatch, error.InvalidHandoffSession, error.InvalidHandoffLine => return null,
        error.InvalidHandoffDraft, error.DuplicateHandoffDraft, error.HandoffTooLarge => return null,
    };
    errdefer parsed.deinit();
    if ((try file.stat(init.io)).size != stat.size) {
        parsed.deinit();
        return null;
    }
    return parsed;
}

pub fn discard(init: std.process.Init, path: []const u8) void {
    _ = discardAt(init, std.Io.Dir.cwd(), path, path);
}

fn discardAt(init: std.process.Init, directory: std.Io.Dir, name: []const u8, path: []const u8) bool {
    directory.deleteFile(init.io, name) catch |err| switch (err) {
        error.FileNotFound => return true,
        else => {
            retained(path);
            return false;
        },
    };
    return true;
}

noinline fn retained(path: []const u8) void {
    var buffer: [TerminalText.max_bytes_per_byte * std.Io.Dir.max_path_bytes + 512]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    var text: TerminalText = .{ .mode = .line };
    out.writeAll("rui: Private relaunch data could not be removed: ") catch unreachable;
    text.feed(&out, path) catch return stderr.diagnosticBytes("rui: Private relaunch data could not be removed; check HOME/.rui-relaunch.\n");
    text.finish(&out) catch return stderr.diagnosticBytes("rui: Private relaunch data could not be removed; check HOME/.rui-relaunch.\n");
    out.writeByte('\n') catch return stderr.diagnosticBytes("rui: Private relaunch data could not be removed; check HOME/.rui-relaunch.\n");
    _ = stderr.writeReceipt(out.buffered());
}

fn handoffName(home: []const u8, path: []const u8) error{InvalidHandoffPath}![]const u8 {
    var memory: [std.Io.Dir.max_path_bytes + directory_name.len + 1]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&memory);
    const expected = std.fs.path.join(fixed.allocator(), &.{ home, directory_name }) catch return error.InvalidHandoffPath;
    if (!std.mem.eql(u8, std.fs.path.dirname(path) orelse "", expected)) return error.InvalidHandoffPath;
    const name = std.fs.path.basename(path);
    if (!validName(name)) return error.InvalidHandoffPath;
    return name;
}

test "a handoff path is accepted only as a valid name directly inside HOME's handoff directory" {
    const name = "0123456789abcdef0123456789abcdef.json";
    const Row = struct { home: []const u8, path: []const u8, want: ?[]const u8 };
    for ([_]Row{
        .{ .home = "/h", .path = "/h/.rui-relaunch/" ++ name, .want = name },
        .{ .home = "/h/", .path = "/h/.rui-relaunch/" ++ name, .want = name },
        .{ .home = "/h", .path = "/h/.rui-relaunch/sub/" ++ name, .want = null },
        .{ .home = "/h", .path = "/h/" ++ name, .want = null },
        .{ .home = "/h", .path = "/other/.rui-relaunch/" ++ name, .want = null },
        .{ .home = "/h", .path = "/h/.rui-relaunch/../.rui-relaunch/" ++ name, .want = null },
        .{ .home = "/h", .path = "/h/.rui-relaunch", .want = null },
        .{ .home = "/h", .path = name, .want = null },
        .{ .home = "/h", .path = "", .want = null },
        .{ .home = "/h", .path = "/h/.rui-relaunch/0123456789ABCDEF0123456789abcdef.json", .want = null },
        .{ .home = "/h", .path = "/h/.rui-relaunch/0123456789abcdef0123456789abcdef.txt", .want = null },
        .{ .home = "/h", .path = "/h/.rui-relaunch/0123456789abcdef0123456789abcde.json", .want = null },
        .{ .home = "/h", .path = "/h/.rui-relaunch/0123456789abcdef0123456789abcdeg.json", .want = null },
    }) |row| {
        const got = handoffName(row.home, row.path);
        if (row.want) |want| try std.testing.expectEqualStrings(want, try got) else try std.testing.expectError(error.InvalidHandoffPath, got);
    }
    const longest: [std.Io.Dir.max_path_bytes]u8 = @splat('a');
    try std.testing.expectEqualStrings(name, try handoffName(&longest, &longest ++ "/.rui-relaunch/" ++ name));
    const too_long: [std.Io.Dir.max_path_bytes + 1]u8 = @splat('a');
    try std.testing.expectError(error.InvalidHandoffPath, handoffName(&too_long, &too_long ++ "/.rui-relaunch/" ++ name));
}

fn validName(name: []const u8) bool {
    if (name.len != name_bytes or !std.mem.endsWith(u8, name, ".json")) return false;
    for (name[0..32]) |byte| if (!std.ascii.isDigit(byte) and (byte < 'a' or byte > 'f')) return false;
    return true;
}

fn openDirectory(io: std.Io, home: []const u8, create: bool) !std.Io.Dir {
    if (!std.fs.path.isAbsolute(home)) return error.InvalidHandoffHome;
    var parent = try std.Io.Dir.cwd().openDir(io, home, .{});
    defer parent.close(io);
    if (create) parent.createDir(io, directory_name, .fromMode(0o700)) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    const directory = parent.openDir(io, directory_name, .{ .follow_symlinks = false }) catch |err| {
        if (err == error.AccessDenied or err == error.PermissionDenied) {
            var stat: c.struct_stat = undefined;
            if (c.fstatat(parent.handle, directory_name, &stat, c.AT_SYMLINK_NOFOLLOW) == 0)
                try validatePrivateDirectory(stat);
        }
        return err;
    };
    errdefer directory.close(io);
    try validatePrivateDirectory(try descriptorStat(directory.handle));
    return directory;
}

fn validatePrivateDirectory(stat: c.struct_stat) error{ InsecureHandoffDirectory, HandoffNotOwned }!void {
    if (stat.st_mode & c.S_IFMT != c.S_IFDIR or stat.st_mode & 0o777 != 0o700)
        return error.InsecureHandoffDirectory;
    if (stat.st_uid != c.geteuid()) return error.HandoffNotOwned;
}

fn descriptorStat(handle: std.posix.fd_t) !c.struct_stat {
    var stat: c.struct_stat = undefined;
    if (c.fstat(handle, &stat) != 0) return error.HandoffStatFailed;
    return stat;
}

fn validateFile(file: std.Io.File) !void {
    try validatePrivateFile(try descriptorStat(file.handle));
}

fn validatePrivateFile(stat: c.struct_stat) error{ InsecureHandoffFile, HandoffNotOwned }!void {
    if (stat.st_mode & c.S_IFMT != c.S_IFREG or stat.st_mode & 0o777 != 0o600 or stat.st_nlink != 1)
        return error.InsecureHandoffFile;
    if (stat.st_uid != c.geteuid()) return error.HandoffNotOwned;
}

test "handoff exact versioned bytes and owned round trip" {
    const gpa = std.testing.allocator;
    const payload: Payload = .{
        .v = 1,
        .store = "/store",
        .open = "aaaaaa",
        .overview = .{ .bytes = "hi\nα", .cursor = 3, .anchor = .{ .position = 2, .end = 9 }, .rejected = .overflow },
        .drafts = &.{.{ .id = "bbbbbb", .snapshot = .{ .bytes = "chat", .cursor = 2 } }},
        .line = "Upgraded · Host restarted",
    };
    const encoded = try encode(gpa, payload);
    defer gpa.free(encoded);
    try std.testing.expectEqualStrings(
        "{\"v\":1,\"store\":\"/store\",\"open\":\"aaaaaa\",\"overview\":{\"bytes\":\"hi\\nα\",\"cursor\":3,\"anchor\":{\"position\":2,\"end\":9},\"rejected\":\"overflow\"},\"drafts\":[{\"id\":\"bbbbbb\",\"snapshot\":{\"bytes\":\"chat\",\"cursor\":2,\"anchor\":null,\"rejected\":null}}],\"line\":\"Upgraded · Host restarted\"}",
        encoded,
    );
    const source = try gpa.dupe(u8, encoded);
    const parsed = try decode(gpa, source, "/store");
    defer parsed.deinit();
    gpa.free(source);
    try std.testing.expectEqualDeep(payload, parsed.value);
}

test "upgrade window is optional for old readers and invalid or oversized metadata leaves drafts intact" {
    const gpa = std.testing.allocator;
    const payload: Payload = .{
        .v = 1,
        .store = "/store",
        .overview = .{ .bytes = "", .cursor = 0 },
        .drafts = &.{.{ .id = "bbbbbb", .snapshot = .{ .bytes = "xβ", .cursor = 1 } }},
        .line = "",
        .window = .{ .bytes = "{\"version\":1}" },
    };
    const bytes = try encode(gpa, payload);
    defer gpa.free(bytes);
    const parsed = try decode(gpa, bytes, payload.store);
    defer parsed.deinit();
    try std.testing.expectEqualDeep(payload, parsed.value);
    const Legacy = struct { v: u8, store: []const u8, open: ?[]const u8, overview: Input.Snapshot, drafts: []const Entry, line: []const u8 };
    const old = try std.json.parseFromSlice(Legacy, gpa, bytes, .{ .ignore_unknown_fields = true });
    defer old.deinit();
    try std.testing.expectEqualDeep(payload.drafts, old.value.drafts);
    const prefix = bytes[0..std.mem.indexOf(u8, bytes, "\"window\":").?];
    const huge = try gpa.alloc(u8, Window.limit + 1);
    defer gpa.free(huge);
    @memset(huge, 'x');
    for ([_][]const u8{ "[]", "null", "{\"other\":true}", "\"oversize\"" }) |bad| {
        const malformed = if (bad[0] == '"') try std.mem.concat(gpa, u8, &.{ prefix, "\"window\":\"", huge, "\"}" }) else try std.mem.concat(gpa, u8, &.{ prefix, "\"window\":", bad, "}" });
        defer gpa.free(malformed);
        const kept = try decode(gpa, malformed, payload.store);
        defer kept.deinit();
        try std.testing.expectEqualStrings("", kept.value.window.bytes);
        try std.testing.expectEqualDeep(payload.drafts, kept.value.drafts);
    }
}

test "handoff carries up to the most images a draft holds by digest, in order, needs their store, and refuses one more" {
    const gpa = std.testing.allocator;
    const one = "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff";
    const most = try gpa.alloc([]const u8, Input.max_images);
    defer gpa.free(most);
    @memset(most, one);
    var payload: Payload = .{ .v = 2, .store = "/store", .overview = .{ .bytes = "", .cursor = 0 }, .drafts = &.{.{ .id = "aaaaaa", .snapshot = .{ .bytes = "", .cursor = 0 }, .images = most }}, .line = "", .image_store = .{ .owner = "0123456789abcdef", .fd = 7 } };
    const encoded = try encode(gpa, payload);
    defer gpa.free(encoded);
    const parsed = try decode(gpa, encoded, "/store");
    defer parsed.deinit();
    try std.testing.expectEqualDeep(payload, parsed.value);
    const too_many = try gpa.alloc([]const u8, Input.max_images + 1);
    defer gpa.free(too_many);
    @memset(too_many, one);
    payload.drafts = &.{.{ .id = "aaaaaa", .snapshot = .{ .bytes = "", .cursor = 0 }, .images = too_many }};
    try std.testing.expectError(error.InvalidHandoffDraft, encode(gpa, payload));
    payload.drafts = &.{.{ .id = "aaaaaa", .snapshot = .{ .bytes = "", .cursor = 0 }, .images = most }};
    payload.image_store = null;
    try std.testing.expectError(error.InvalidHandoffDraft, encode(gpa, payload));
}

test "a handoff from a build that copied images inline keeps each draft's text and drops its images" {
    const gpa = std.testing.allocator;
    const parsed = try decode(gpa,
        \\{"v":2,"store":"/store","open":null,"overview":{"bytes":"","cursor":0,"anchor":null,"rejected":null},"drafts":[{"id":"aaaaaa","snapshot":{"bytes":"look","cursor":4,"anchor":null,"rejected":null},"images_base64":["iVBORw0KGgo="]}],"line":""}
    , "/store");
    defer parsed.deinit();
    try std.testing.expectEqualStrings("look", parsed.value.drafts[0].snapshot.bytes);
    try std.testing.expectEqual(0, parsed.value.drafts[0].images.len);
}

test "handoff validates version Store IDs duplicates and editor bounds" {
    const gpa = std.testing.allocator;
    var payload: Payload = .{ .v = 1, .store = "/store", .overview = .{ .bytes = "", .cursor = 0 }, .drafts = &.{}, .line = "" };
    payload.v = 3;
    try std.testing.expectError(error.UnsupportedHandoffVersion, encode(gpa, payload));
    payload.v = 1;
    payload.open = "ABCDEF";
    try std.testing.expectError(error.InvalidHandoffSession, encode(gpa, payload));
    payload.open = null;
    payload.drafts = &.{ .{ .id = "aaaaaa", .snapshot = payload.overview }, .{ .id = "aaaaaa", .snapshot = payload.overview } };
    try std.testing.expectError(error.DuplicateHandoffDraft, encode(gpa, payload));
    payload.drafts = &.{.{ .id = "bad", .snapshot = payload.overview }};
    try std.testing.expectError(error.InvalidHandoffSession, encode(gpa, payload));
    payload.drafts = &.{};
    payload.overview.cursor = 1;
    try std.testing.expectError(error.InvalidHandoffDraft, encode(gpa, payload));
    payload.overview = .{ .bytes = "α", .cursor = 1 };
    try std.testing.expectError(error.InvalidHandoffDraft, encode(gpa, payload));
    payload.overview = .{ .bytes = "\xff", .cursor = 0 };
    try std.testing.expectError(error.InvalidHandoffDraft, encode(gpa, payload));
    const too_long = try gpa.alloc(u8, Input.capacity + 1);
    defer gpa.free(too_long);
    @memset(too_long, 'x');
    payload.overview = .{ .bytes = too_long, .cursor = 0 };
    try std.testing.expectError(error.InvalidHandoffDraft, encode(gpa, payload));
    payload.overview.bytes = too_long[0..Input.capacity];
    payload.overview.cursor = Input.capacity;
    const at_capacity = try encode(gpa, payload);
    defer gpa.free(at_capacity);
    const parsed = try decode(gpa, at_capacity, "/store");
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, Input.capacity), parsed.value.overview.bytes.len);
    try std.testing.expectError(error.HandoffStoreMismatch, decode(gpa, at_capacity, "/other"));
    payload.line = too_long[0 .. upgrade_status.max_line_bytes + 1];
    try std.testing.expectError(error.InvalidHandoffLine, encode(gpa, payload));
    payload.line = "";
    payload.store = too_long[0 .. protocol.max_store_bytes + 1];
    try std.testing.expectError(error.HandoffStoreMismatch, encode(gpa, payload));
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    home: []const u8,
    environment: std.process.Environ.Map,

    fn create() !Fixture {
        const gpa = std.testing.allocator;
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const home = try gpa.dupe(u8, buffer[0..length]);
        return .{ .tmp = tmp, .home = home, .environment = .init(gpa) };
    }

    fn deinit(self: *Fixture) void {
        self.environment.deinit();
        std.testing.allocator.free(self.home);
        self.tmp.cleanup();
    }

    fn init(self: *Fixture) std.process.Init {
        var value: std.process.Init = undefined;
        value.gpa = std.testing.allocator;
        value.io = std.testing.io;
        value.environ_map = &self.environment;
        return value;
    }
};

const empty_payload: Payload = .{ .v = 1, .store = "/store", .overview = .{ .bytes = "", .cursor = 0 }, .drafts = &.{}, .line = "" };

test "handoff private files round trip consume once and delete" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var fixture = try Fixture.create();
    defer fixture.deinit();
    const encoded = try encode(gpa, empty_payload);
    defer gpa.free(encoded);
    const path = try writeEncoded(fixture.init(), fixture.home, encoded);
    defer gpa.free(path);
    const second = try writeEncoded(fixture.init(), fixture.home, encoded);
    defer gpa.free(second);
    defer std.Io.Dir.cwd().deleteFile(io, second) catch {};
    try std.testing.expect(!std.mem.eql(u8, path, second));
    const directory_stat = try fixture.tmp.dir.statFile(io, directory_name, .{ .follow_symlinks = false });
    const file_stat = try std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false });
    try std.testing.expectEqual(@as(u32, 0o700), directory_stat.permissions.toMode() & 0o777);
    try std.testing.expectEqual(@as(u32, 0o600), file_stat.permissions.toMode() & 0o777);
    try fixture.environment.put("RUI_RELAUNCH", path);
    const parsed = (try read(fixture.init(), fixture.home, "/store")).?;
    defer parsed.deinit();
    try std.testing.expectEqualDeep(empty_payload, parsed.value);
    try std.testing.expectEqualStrings("", fixture.environment.get("RUI_RELAUNCH").?);
    try std.testing.expect(try read(fixture.init(), fixture.home, "/store") == null);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, path, .{}));
}

test "handoff ignores malformed missing mismatched and insecure files once" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var fixture = try Fixture.create();
    defer fixture.deinit();
    try std.testing.expect(try read(fixture.init(), fixture.home, "/store") == null);
    const encoded = try encode(gpa, empty_payload);
    defer gpa.free(encoded);
    for (0..5) |case| {
        const path = try writeEncoded(fixture.init(), fixture.home, if (case == 0) "{" else encoded);
        defer gpa.free(path);
        if (case == 1) try std.Io.Dir.cwd().deleteFile(io, path);
        if (case == 3 or case == 4) try std.Io.Dir.cwd().setFilePermissions(io, path, .fromMode(if (case == 3) 0o644 else 0), .{});
        try fixture.environment.put("RUI_RELAUNCH", path);
        try std.testing.expect(try read(fixture.init(), fixture.home, if (case == 2) "/other" else "/store") == null);
        try std.testing.expectEqualStrings("", fixture.environment.get("RUI_RELAUNCH").?);
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, path, .{}));
    }
}

test "handoff denied directory open fails only for a private directory" {
    const Denied = struct {
        fn openDir(userdata: ?*anyopaque, dir: std.Io.Dir, path: []const u8, options: std.Io.Dir.OpenOptions) std.Io.Dir.OpenError!std.Io.Dir {
            if (std.mem.eql(u8, path, directory_name)) return error.AccessDenied;
            return std.testing.io.vtable.dirOpenDir(userdata, dir, path, options);
        }
    };
    var fixture = try Fixture.create();
    defer fixture.deinit();
    const bytes = try encode(std.testing.allocator, empty_payload);
    defer std.testing.allocator.free(bytes);
    const path = try writeEncoded(fixture.init(), fixture.home, bytes);
    defer std.testing.allocator.free(path);
    var init = fixture.init();
    var table = init.io.vtable.*;
    table.dirOpenDir = Denied.openDir;
    init.io.vtable = &table;
    try fixture.environment.put("RUI_RELAUNCH", path);
    try std.testing.expectError(error.AccessDenied, read(init, fixture.home, "/store"));
    try std.testing.expect(!pending(&fixture.environment));

    try fixture.environment.put("RUI_RELAUNCH", path);
    try fixture.tmp.dir.setFilePermissions(std.testing.io, directory_name, .fromMode(0), .{});
    const insecure = read(init, fixture.home, "/store");
    try fixture.tmp.dir.setFilePermissions(std.testing.io, directory_name, .fromMode(0o700), .{});
    try std.testing.expect(try insecure == null);
    try std.testing.expect(!pending(&fixture.environment));
}

test "handoff refuses nonprivate directories and never follows symlinks" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var fixture = try Fixture.create();
    defer fixture.deinit();
    const encoded = try encode(gpa, empty_payload);
    defer gpa.free(encoded);
    const path = try writeEncoded(fixture.init(), fixture.home, encoded);
    defer gpa.free(path);
    const target = try fixture.tmp.dir.createFile(io, "target", .{ .permissions = .fromMode(0o600) });
    target.close(io);
    try std.Io.Dir.cwd().deleteFile(io, path);
    const relative = try std.fs.path.join(gpa, &.{ directory_name, std.fs.path.basename(path) });
    defer gpa.free(relative);
    try fixture.tmp.dir.symLink(io, "../target", relative, .{});
    try fixture.environment.put("RUI_RELAUNCH", path);
    try std.testing.expect(try read(fixture.init(), fixture.home, "/store") == null);
    _ = try fixture.tmp.dir.statFile(io, "target", .{});
    const outside = try std.fs.path.join(gpa, &.{ fixture.home, "target" });
    defer gpa.free(outside);
    try fixture.environment.put("RUI_RELAUNCH", outside);
    try std.testing.expect(try read(fixture.init(), fixture.home, "/store") == null);
    _ = try fixture.tmp.dir.statFile(io, "target", .{});
    try fixture.tmp.dir.setFilePermissions(io, directory_name, .fromMode(0o755), .{});
    try std.testing.expectError(error.InsecureHandoffDirectory, writeEncoded(fixture.init(), fixture.home, encoded));
    try fixture.tmp.dir.setFilePermissions(io, directory_name, .fromMode(0o700), .{});
    try fixture.tmp.dir.rename(directory_name, fixture.tmp.dir, "actual", io);
    try fixture.tmp.dir.symLink(io, "actual", directory_name, .{ .is_directory = true });
    if (writeEncoded(fixture.init(), fixture.home, encoded)) |unexpected| {
        gpa.free(unexpected);
        return error.TestExpectedError;
    } else |_| {}
}

test "handoff sparse drafts have no arbitrary small population cap" {
    const gpa = std.testing.allocator;
    const count = 1025;
    const ids = try gpa.alloc([session_id.bytes]u8, count);
    defer gpa.free(ids);
    const entries = try gpa.alloc(Entry, count);
    defer gpa.free(entries);
    for (entries, ids, 0..) |*entry, *id, index| {
        var remaining = index;
        for (id) |*byte| {
            byte.* = session_id.alphabet[remaining % session_id.alphabet.len];
            remaining /= session_id.alphabet.len;
        }
        entry.* = .{ .id = id, .snapshot = .{ .bytes = "x", .cursor = 1, .anchor = .{ .position = index, .end = index + 1 } } };
    }
    var payload = empty_payload;
    payload.drafts = entries;
    const bytes = try encode(gpa, payload);
    defer gpa.free(bytes);
    const parsed = try decode(gpa, bytes, payload.store);
    defer parsed.deinit();
    try std.testing.expectEqualDeep(payload, parsed.value);
}

test "handoff descriptor checks reject wrong owner when privileged" {
    if (c.geteuid() != 0) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var fixture = try Fixture.create();
    defer fixture.deinit();
    const bytes = try encode(gpa, empty_payload);
    defer gpa.free(bytes);
    const path = try writeEncoded(fixture.init(), fixture.home, bytes);
    defer gpa.free(path);
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    try file.setOwner(io, 1, null);
    try fixture.environment.put("RUI_RELAUNCH", path);
    try std.testing.expect(try read(fixture.init(), fixture.home, "/store") == null);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, path, .{}));
    var directory = try fixture.tmp.dir.openDir(io, directory_name, .{ .iterate = true });
    defer directory.close(io);
    try directory.setOwner(io, 1, null);
    try std.testing.expectError(error.HandoffNotOwned, writeEncoded(fixture.init(), fixture.home, bytes));
}

test "handoff requires an explicit wire version" {
    const unversioned = "{\"store\":\"/store\",\"open\":null,\"overview\":{\"bytes\":\"\",\"cursor\":0,\"anchor\":null,\"rejected\":null},\"drafts\":[],\"line\":\"\"}";
    try std.testing.expectError(error.MissingField, decode(std.testing.allocator, unversioned, "/store"));
}
