const std = @import("std");
const Kind = @import("session_mail.zig").Kind;

pub const limit = 256;
const header = 3;

pub const Inline = union(enum) {
    clear,
    bytes: []const u8,
    number: u64,
    gone: u64,

    pub fn encode(value: Inline, buffer: *[limit]u8) ![]const u8 {
        const len: usize = switch (value) {
            .clear => 0,
            .bytes => |bytes| bytes.len,
            .number, .gone => 8,
        };
        if (len > limit - header) return error.ValueTooLong;
        buffer[0] = switch (value) {
            .clear => 1,
            .bytes => 2,
            .number => 3,
            .gone => |id| if (validId(id)) 4 else return error.CorruptStore,
        };
        std.mem.writeInt(u16, buffer[1..3], @intCast(len), .little);
        switch (value) {
            .clear => {},
            .bytes => |bytes| @memcpy(buffer[header..][0..len], bytes),
            .number, .gone => |n| std.mem.writeInt(u64, buffer[header..][0..8], n, .little),
        }
        return buffer[0 .. header + len];
    }

    pub fn decode(frame: []const u8) error{CorruptStore}!Inline {
        if (frame.len < header or frame.len > limit) return error.CorruptStore;
        const body = frame[header..];
        if (std.mem.readInt(u16, frame[1..3], .little) != body.len) return error.CorruptStore;
        return switch (frame[0]) {
            1 => if (body.len == 0) .clear else error.CorruptStore,
            2 => .{ .bytes = body },
            3, 4 => blk: {
                if (body.len != 8) return error.CorruptStore;
                const n = std.mem.readInt(u64, body[0..8], .little);
                if (frame[0] == 3) break :blk .{ .number = n };
                if (!validId(n)) return error.CorruptStore;
                break :blk .{ .gone = n };
            },
            else => error.CorruptStore,
        };
    }
};

pub fn validId(id: u64) bool {
    return id > 0 and id <= std.math.maxInt(i64);
}

pub const Value = union(enum) {
    small: Inline,
    content: u64,

    pub fn validate(self: Value, kind: Kind) !void {
        switch (self) {
            .small => |small| if (kind == .create or (small == .gone and kind != .reply)) return error.CorruptStore,
            .content => |id| if (!validId(id)) return error.CorruptStore,
        }
    }

    pub fn load(kind: Kind, frame: ?[]const u8, id: ?u64) !Value {
        if ((frame == null) == (id == null)) return error.CorruptStore;
        const value: Value = if (frame) |bytes| .{ .small = try Inline.decode(bytes) } else .{ .content = id.? };
        try value.validate(kind);
        return value;
    }
};

const protocol = @import("session_mail.zig");
const session_id = @import("../session_id.zig");

pub const StopCause = struct {
    origin: protocol.Birth,
    position: u64,
    fan_out: bool = true,

    const body_size = session_id.bytes + 17;
    pub const Frame = [body_size + 3]u8;

    pub fn encode(cause: StopCause) !Frame {
        var body: [body_size]u8 = undefined;
        @memcpy(body[0..session_id.bytes], &cause.origin.ref);
        std.mem.writeInt(u64, body[session_id.bytes..][0..8], cause.origin.id, .little);
        std.mem.writeInt(u64, body[session_id.bytes + 8 ..][0..8], cause.position, .little);
        body[body_size - 1] = @intFromBool(cause.fan_out);
        var buffer: [limit]u8 = undefined;
        const value: Inline = .{ .bytes = &body };
        return (try value.encode(&buffer))[0..@sizeOf(Frame)].*;
    }

    pub fn decode(value: Inline) !StopCause {
        if (value != .bytes or value.bytes.len != body_size) return error.CorruptStore;
        const ref = value.bytes[0..session_id.bytes];
        const birth = std.mem.readInt(u64, value.bytes[session_id.bytes..][0..8], .little);
        const position = std.mem.readInt(u64, value.bytes[session_id.bytes + 8 ..][0..8], .little);
        if (!session_id.valid(ref) or !validId(birth) or !validId(position)) return error.CorruptStore;
        const flag = value.bytes[body_size - 1];
        if (flag > 1) return error.CorruptStore;
        return .{ .origin = .{ .ref = ref.*, .id = birth }, .position = position, .fan_out = flag == 1 };
    }
};

test "Session mail inline frames distinguish clear, empty bytes, numbers and correlated gone replies" {
    var buffer: [limit]u8 = undefined;
    const cases = [_]struct { value: Inline, encoded: []const u8 }{
        .{ .value = .clear, .encoded = "\x01\x00\x00" },
        .{ .value = .{ .bytes = "" }, .encoded = "\x02\x00\x00" },
        .{ .value = .{ .bytes = "\xff\x00" }, .encoded = "\x02\x02\x00\xff\x00" },
        .{ .value = .{ .number = 0x103 }, .encoded = "\x03\x08\x00\x03\x01" ++ @as([6]u8, @splat(0)) },
        .{ .value = .{ .gone = 1 }, .encoded = "\x04\x08\x00\x01" ++ @as([7]u8, @splat(0)) },
    };
    for (cases) |case| {
        try std.testing.expectEqualSlices(u8, case.encoded, try case.value.encode(&buffer));
        try std.testing.expectEqualDeep(case.value, try Inline.decode(case.encoded));
        for (0..case.encoded.len) |len| try std.testing.expectError(error.CorruptStore, Inline.decode(case.encoded[0..len]));
    }
    const bytes: [limit - header]u8 = @splat('x');
    const full: Inline = .{ .bytes = &bytes };
    try std.testing.expectEqualDeep(full, try Inline.decode(try full.encode(&buffer)));
    const over: Inline = .{ .bytes = &bytes ++ "x" };
    try std.testing.expectError(error.ValueTooLong, over.encode(&buffer));
}

test "Session mail rejects malformed frames and ambiguous or invalid content references" {
    for ([_][]const u8{ "\x00\x00\x00", "\x05\x00\x00", "\x01\x01\x00x", "\x01\x00\x00x", "\x02\xff\xff", "\x03\x01\x00x", "\x04\x08\x00" ++ @as([8]u8, @splat(0)), "\x02\xfe\x00" ++ @as([254]u8, @splat('x')) }) |bytes| {
        try std.testing.expectError(error.CorruptStore, Inline.decode(bytes));
    }
    const clear = "\x01\x00\x00";
    try std.testing.expectError(error.CorruptStore, Value.load(.owed, null, null));
    try std.testing.expectError(error.CorruptStore, Value.load(.owed, clear, 1));
    try std.testing.expectError(error.CorruptStore, Value.load(.create, clear, null));
    for ([_]u64{ 0, 1 << 63 }) |id| try std.testing.expectError(error.CorruptStore, Value.load(.create, null, id));
    try std.testing.expectEqual(17, (try Value.load(.create, null, 17)).content);
}
