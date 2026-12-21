const std = @import("std");
const named_scratch = @import("named_scratch.zig");
const conversation_read = @import("conversation_read.zig");
const ScratchBudget = @import("ScratchBudget.zig");
const output_record = @import("output_record.zig");

pub const ModelOperationKind = @import("turn_policy.zig").Purpose;
pub const OutputItemKind = output_record.ItemKind;
pub const OutputRecordTag = output_record.Tag;

pub const HostedAction = output_record.HostedAction;

pub const PartKind = output_record.PartKind;
pub const NeutralPhase = output_record.NeutralPhase;
pub const PartArray = output_record.PartArray;
pub const BagScope = output_record.BagScope;

pub const Usage = output_record.Usage;

pub const OutputMetadataRecord = output_record.Record;

pub const output_metadata_record_bytes = output_record.record_bytes;

pub const OutputMetadataWriter = struct {
    io: std.Io,
    file: std.Io.File,
    budget: ScratchBudget,
    charged: u64 = 0,
    records: u64 = 0,
    decoded_length: u64 = 0,
    fail_writes: bool = false,
    sealed: bool = false,

    pub const Faults = struct {
        unlink: bool = false,
        writes: bool = false,
    };

    pub fn init(
        io: std.Io,
        scratch_path: []const u8,
        name: []const u8,
        budget: ScratchBudget,
        faults: Faults,
        retained: *?named_scratch.Owner,
    ) !OutputMetadataWriter {
        const file = try open(io, scratch_path, name, faults.unlink, retained);
        return .{ .io = io, .file = file, .budget = budget, .fail_writes = faults.writes };
    }

    pub fn open(io: std.Io, scratch_path: []const u8, name: []const u8, fail_unlink: bool, retained: *?named_scratch.Owner) !std.Io.File {
        retained.* = null;
        var scratch = try std.Io.Dir.cwd().openDir(io, scratch_path, .{});
        defer scratch.close(io);
        const file = try scratch.createFile(io, name, .{
            .read = true,
            .exclusive = true,
            .permissions = .fromMode(0o600),
        });
        if (fail_unlink) {
            retained.* = .init(
                io,
                file,
                null,
                name,
                null,
                0,
                .injected_failure,
            );
            return error.InjectedMetadataUnlinkFailure;
        }
        scratch.deleteFile(io, name) catch |err| {
            retained.* = .init(io, file, null, name, null, 0, .native);
            return err;
        };
        return file;
    }

    pub fn append(self: *OutputMetadataWriter, record: *const OutputMetadataRecord) !void {
        std.debug.assert(!self.sealed);
        if (self.fail_writes) return error.InjectedMetadataFailure;
        if (!self.budget.allocate(output_metadata_record_bytes)) {
            return error.MetadataScratchExhausted;
        }
        self.charged += output_metadata_record_bytes;
        const bytes = output_record.encode(record);
        try self.file.writePositionalAll(self.io, &bytes, self.charged - bytes.len);
        self.records += 1;
        self.decoded_length = try std.math.add(u64, self.decoded_length, record.messageTextLength());
    }

    pub fn discard(self: *OutputMetadataWriter) !void {
        std.debug.assert(!self.sealed);
        try self.file.setLength(self.io, 0);
        self.budget.release(self.charged);
        self.charged = 0;
        self.records = 0;
        self.decoded_length = 0;
    }

    pub fn sealForRead(self: *OutputMetadataWriter) !void {
        if (self.sealed) return;
        if (try self.file.length(self.io) != self.charged) return error.MetadataSealFailed;
        self.sealed = true;
    }

    pub fn empty(self: *OutputMetadataWriter) !void {
        defer self.* = undefined;
        defer self.budget.release(self.charged);
        try self.file.setLength(self.io, 0);
    }

    pub fn deinit(self: *OutputMetadataWriter) void {
        self.file.close(self.io);
        self.budget.release(self.charged);
        self.* = undefined;
    }
};

pub const OutputMetadataReader = struct {
    io: std.Io,
    file: std.Io.File,
    offset: u64 = 0,
    length: u64,

    pub fn init(io: std.Io, file: std.Io.File) !OutputMetadataReader {
        const length = try file.length(io);
        return .{ .io = io, .file = file, .length = length };
    }

    pub fn since(self: OutputMetadataReader, start: u64) !OutputMetadataReader {
        if (start > self.offset) return error.CorruptOutputMetadata;
        return .{ .io = self.io, .file = self.file, .offset = start, .length = self.offset };
    }

    pub fn next(self: *OutputMetadataReader) !?OutputMetadataRecord {
        if (self.offset == self.length) return null;
        if (self.length - self.offset < output_metadata_record_bytes) return error.CorruptOutputMetadata;
        var bytes: [output_metadata_record_bytes]u8 = undefined;
        const count = try self.file.readPositionalAll(self.io, &bytes, self.offset);
        if (count != bytes.len) return error.CorruptOutputMetadata;
        self.offset += bytes.len;
        return try output_record.decode(&bytes);
    }

    pub fn nextItem(self: *OutputMetadataReader) !?OutputMetadataRecord {
        while (try self.next()) |record| if (record.tag == .item) return record;
        return null;
    }
};

pub const OutputMetadataRecords = struct {
    bytes: []const u8,
    offset: usize = 0,

    pub fn nextItem(self: *OutputMetadataRecords) !?OutputMetadataRecord {
        while (self.offset != self.bytes.len) {
            if (self.bytes.len - self.offset < output_metadata_record_bytes) return error.CorruptOutputMetadata;
            const record = try output_record.decode(self.bytes[self.offset..][0..output_metadata_record_bytes]);
            self.offset += output_metadata_record_bytes;
            if (record.tag == .item) return record;
        }
        return null;
    }
};

pub fn decodeScalar(source: anytype, encoded: *[4]u8) !usize {
    const byte = try source.take();
    if (byte != '\\') {
        encoded[0] = byte;
        return 1;
    }
    const escape = try source.take();
    encoded[0] = switch (escape) {
        '"', '\\', '/' => escape,
        'b' => 8,
        'f' => 12,
        'n' => '\n',
        'r' => '\r',
        't' => '\t',
        'u' => {
            var scalar = try readHexScalar(source);
            if (scalar >= 0xd800 and scalar <= 0xdbff) {
                if (try source.take() != '\\' or try source.take() != 'u') return error.InvalidJsonSurrogate;
                const low = try readHexScalar(source);
                if (low < 0xdc00 or low > 0xdfff) return error.InvalidJsonSurrogate;
                scalar = 0x10000 + ((scalar - 0xd800) << 10) + (low - 0xdc00);
            } else if (scalar >= 0xdc00 and scalar <= 0xdfff) return error.InvalidJsonSurrogate;
            return try std.unicode.utf8Encode(scalar, encoded);
        },
        else => return error.InvalidJsonEscape,
    };
    return 1;
}

pub fn readHexScalar(source: anytype) !u21 {
    var value: u21 = 0;
    for (0..4) |_| {
        const byte = try source.take();
        const digit = std.fmt.charToDigit(byte, 16) catch return error.InvalidJsonEscape;
        value = value * 16 + digit;
    }
    return value;
}

pub const EncodedStringReader = EncodedStringWindow(conversation_read.content_window_bytes);

pub const NameReader = EncodedStringWindow(64);

pub fn EncodedStringWindow(comptime window_bytes: usize) type {
    return struct {
        const Self = @This();

        io: std.Io,
        file: std.Io.File,
        position: u64,
        end: u64,
        buffer_start: u64 = 0,
        buffer_length: usize = 0,
        buffer: [window_bytes]u8 = undefined,
        pending: [4]u8 = undefined,
        pending_start: u3 = 0,
        pending_end: u3 = 0,

        pub fn take(self: *Self) !u8 {
            if (self.position == self.end) return error.InvalidEncodedString;
            if (self.position < self.buffer_start or self.position >= self.buffer_start + self.buffer_length) {
                self.buffer_start = self.position;
                const wanted: usize = @intCast(@min(self.end - self.position, self.buffer.len));
                const count = try self.file.readPositionalAll(self.io, self.buffer[0..wanted], self.position);
                if (count != wanted) return error.ShortOutputRead;
                self.buffer_length = count;
            }
            const byte = self.buffer[@intCast(self.position - self.buffer_start)];
            self.position += 1;
            if (byte < 0x20) return error.InvalidEncodedString;
            return byte;
        }

        pub fn next(self: *Self) !?u8 {
            if (self.pending_start == self.pending_end) {
                if (self.position == self.end) return null;
                self.pending_end = @intCast(try decodeScalar(self, &self.pending));
                self.pending_start = 0;
            }
            const byte = self.pending[self.pending_start];
            self.pending_start += 1;
            return byte;
        }
    };
}

pub const JsonStringSource = struct {
    encoded: EncodedStringReader,
    lookahead: ?u8 = null,
    has_lookahead: bool = false,

    pub fn peek(self: *JsonStringSource) !?u8 {
        if (!self.has_lookahead) {
            self.lookahead = try self.encoded.next();
            self.has_lookahead = true;
        }
        return self.lookahead;
    }

    pub fn take(self: *JsonStringSource) !u8 {
        const byte = try self.peek() orelse return error.InvalidDescriptorJson;
        self.has_lookahead = false;
        return byte;
    }
};

test "an injected metadata fault fails at the step it names, and a write fault charges no scratch" {
    const Row = struct {
        faults: OutputMetadataWriter.Faults,
        init_error: ?anyerror,
        append_error: ?anyerror,
        charged: u64,
    };
    const rows = [_]Row{
        .{ .faults = .{}, .init_error = null, .append_error = null, .charged = output_metadata_record_bytes },
        .{ .faults = .{ .unlink = true }, .init_error = error.InjectedMetadataUnlinkFailure, .append_error = null, .charged = 0 },
        .{ .faults = .{ .writes = true }, .init_error = null, .append_error = error.InjectedMetadataFailure, .charged = 0 },
    };
    for (rows) |row| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root: [4096]u8 = undefined;
        const root_length = try tmp.dir.realPath(std.testing.io, &root);
        var used: std.atomic.Value(u64) = .init(0);
        var retained: ?named_scratch.Owner = null;
        const opened = OutputMetadataWriter.init(std.testing.io, root[0..root_length], "metadata", .{ .used = &used, .limit = 4096 }, row.faults, &retained);
        if (row.init_error) |expected| {
            try std.testing.expectError(expected, opened);
            var owner = retained.?;
            owner.resources.?.removal = .native;
            try std.testing.expectEqual(named_scratch.Reclamation.removed, try owner.reclaim(root[0..root_length]));
            continue;
        }
        var metadata = try opened;
        defer metadata.deinit();
        const record: OutputMetadataRecord = .{ .tag = .item, .start = 0, .length = 1 };
        if (row.append_error) |expected| {
            try std.testing.expectError(expected, metadata.append(&record));
        } else {
            try metadata.append(&record);
        }
        try std.testing.expectEqual(row.charged, metadata.charged);
    }
}
