//! The live line's wire format: a 4-byte big-endian length, then one JSON object.
//! Pure: no allocation and no I/O, so the Host and any Zig client share one owner.

const std = @import("std");
const session_id = @import("session_id.zig");

/// The `Upgrade` token that opens the line; the Host and clients both name it from here.
pub const upgrade_token = "rui-line/1";
/// Who the line serves: an interactive client may take any free slot, a background one leaves a reserve.
pub const Use = enum { interactive, background };
/// The upgrade header that names the line's use; absent means interactive.
pub const use_header = "X-Rui-Line-Use";

/// Exact lowercase tag names only; any other value is refused, not guessed at.
pub fn parseUse(value: []const u8) ?Use {
    return std.meta.stringToEnum(Use, value);
}
pub const prefix_bytes = 4;
pub const max_frame_bytes = 16 * 1024;
pub const max_watched = 256;
pub const max_payload_bytes = 256;

pub const Id = [session_id.bytes]u8;

pub const Failure = enum {
    store_failed,
    host_stopping,

    pub fn code(self: Failure) []const u8 {
        return @tagName(self);
    }
};

pub const Watch = union(enum) { all, sessions: usize };

pub const ServerFrame = union(enum) {
    hello: struct { line: u64, instance: [16]u8 },
    changed: Id,
    resync,
    failed: Failure,
    ping,
};

pub const Frame = struct {
    payload: []const u8,
    consumed: usize,
};

/// The first whole frame in `bytes`, or null when it is not yet complete.
pub fn nextFrame(bytes: []const u8) error{ProtocolError}!?Frame {
    if (bytes.len < prefix_bytes) return null;
    const length = std.mem.readInt(u32, bytes[0..prefix_bytes], .big);
    if (length == 0 or length > max_frame_bytes) return error.ProtocolError;
    if (bytes.len < prefix_bytes + length) return null;
    return .{
        .payload = bytes[prefix_bytes..][0..length],
        .consumed = prefix_bytes + length,
    };
}

/// Writes one frame into `out` and returns how many bytes it took.
pub fn writeFrame(out: []u8, payload: []const u8) usize {
    std.debug.assert(payload.len > 0 and payload.len <= max_frame_bytes);
    std.mem.writeInt(u32, out[0..prefix_bytes], @intCast(payload.len), .big);
    @memcpy(out[prefix_bytes..][0..payload.len], payload);
    return prefix_bytes + payload.len;
}

pub fn formatServer(frame: ServerFrame, buf: *[max_payload_bytes]u8) []const u8 {
    const text: []const u8 = switch (frame) {
        .hello => |hello| blk: {
            const hex = std.fmt.bytesToHex(hello.instance, .lower);
            break :blk std.fmt.bufPrint(buf, "{{\"type\":\"hello\",\"line\":{d},\"instance\":\"{s}\"}}", .{ hello.line, &hex }) catch unreachable;
        },
        .changed => |session| std.fmt.bufPrint(buf, "{{\"type\":\"changed\",\"session\":\"{s}\"}}", .{&session}) catch unreachable,
        .resync => "{\"type\":\"resync\"}",
        .failed => |why| std.fmt.bufPrint(buf, "{{\"type\":\"failed\",\"code\":\"{s}\"}}", .{why.code()}) catch unreachable,
        .ping => "{\"type\":\"ping\"}",
    };
    return text;
}

pub fn parseServer(payload: []const u8) error{ProtocolError}!ServerFrame {
    var cursor: Cursor = .{ .bytes = payload };
    try cursor.expect("{");
    try cursor.expect("\"type\"");
    try cursor.expect(":");
    const kind = std.meta.stringToEnum(std.meta.Tag(ServerFrame), try cursor.quoted()) orelse return error.ProtocolError;
    const frame: ServerFrame = switch (kind) {
        .hello => hello: {
            try cursor.expect(",");
            try cursor.expect("\"line\"");
            try cursor.expect(":");
            const line = try cursor.decimal(u64);
            try cursor.expect(",");
            try cursor.expect("\"instance\"");
            try cursor.expect(":");
            const hex = try cursor.quoted();
            var instance: [16]u8 = undefined;
            if (hex.len != 2 * instance.len) return error.ProtocolError;
            _ = std.fmt.hexToBytes(&instance, hex) catch return error.ProtocolError;
            break :hello .{ .hello = .{ .line = line, .instance = instance } };
        },
        .changed => changed: {
            try cursor.expect(",");
            try cursor.expect("\"session\"");
            try cursor.expect(":");
            const text = try cursor.quoted();
            if (!session_id.valid(text)) return error.ProtocolError;
            break :changed .{ .changed = text[0..session_id.bytes].* };
        },
        .resync => .resync,
        .failed => failed: {
            try cursor.expect(",");
            try cursor.expect("\"code\"");
            try cursor.expect(":");
            const why = std.meta.stringToEnum(Failure, try cursor.quoted()) orelse return error.ProtocolError;
            break :failed .{ .failed = why };
        },
        .ping => .ping,
    };
    try cursor.expect("}");
    try cursor.end();
    return frame;
}

pub fn parseWatch(payload: []const u8, sessions: *[max_watched]Id) error{ProtocolError}!Watch {
    var cursor: Cursor = .{ .bytes = payload };
    try cursor.expect("{");
    try cursor.expect("\"type\"");
    try cursor.expect(":");
    try cursor.expect("\"watch\"");
    try cursor.expect(",");
    try cursor.expect("\"sessions\"");
    try cursor.expect(":");
    cursor.skipSpace();
    if (cursor.consume("\"all\"")) {
        cursor.skipSpace();
        try cursor.expect("}");
        try cursor.end();
        return .all;
    }
    try cursor.expect("[");
    var count: usize = 0;
    cursor.skipSpace();
    if (!cursor.consume("]")) while (true) {
        cursor.skipSpace();
        if (count == max_watched) return error.ProtocolError;
        const text = try cursor.quoted();
        if (!session_id.valid(text)) return error.ProtocolError;
        sessions[count] = text[0..session_id.bytes].*;
        count += 1;
        cursor.skipSpace();
        if (cursor.consume("]")) break;
        try cursor.expect(",");
    };
    cursor.skipSpace();
    try cursor.expect("}");
    try cursor.end();
    return .{ .sessions = count };
}

/// `sessions` holds the Sessions of a `.sessions` watch and is ignored for `.all`.
pub fn formatWatch(watch: Watch, sessions: []const Id, buf: *[max_frame_bytes]u8) []const u8 {
    var length = (std.fmt.bufPrint(buf, "{{\"type\":\"watch\",\"sessions\":", .{}) catch unreachable).len;
    switch (watch) {
        .all => length += (std.fmt.bufPrint(buf[length..], "\"all\"", .{}) catch unreachable).len,
        .sessions => |count| {
            std.debug.assert(count == sessions.len);
            length += (std.fmt.bufPrint(buf[length..], "[", .{}) catch unreachable).len;
            for (sessions, 0..) |*session, index| {
                if (index != 0) length += (std.fmt.bufPrint(buf[length..], ",", .{}) catch unreachable).len;
                length += (std.fmt.bufPrint(buf[length..], "\"{s}\"", .{session}) catch unreachable).len;
            }
            length += (std.fmt.bufPrint(buf[length..], "]", .{}) catch unreachable).len;
        },
    }
    length += (std.fmt.bufPrint(buf[length..], "}}", .{}) catch unreachable).len;
    return buf[0..length];
}

const Cursor = struct {
    bytes: []const u8,
    index: usize = 0,

    fn skipSpace(self: *Cursor) void {
        while (self.index < self.bytes.len) : (self.index += 1) switch (self.bytes[self.index]) {
            ' ', '\t', '\r', '\n' => {},
            else => return,
        };
    }

    fn consume(self: *Cursor, literal: []const u8) bool {
        if (!std.mem.startsWith(u8, self.bytes[self.index..], literal)) return false;
        self.index += literal.len;
        return true;
    }

    fn expect(self: *Cursor, literal: []const u8) error{ProtocolError}!void {
        self.skipSpace();
        if (!self.consume(literal)) return error.ProtocolError;
    }

    /// A string with no escapes; the text between the quotes.
    fn quoted(self: *Cursor) error{ProtocolError}![]const u8 {
        try self.expect("\"");
        const start = self.index;
        while (self.index < self.bytes.len and self.bytes[self.index] != '"') : (self.index += 1) {
            if (self.bytes[self.index] == '\\') return error.ProtocolError;
        }
        const text = self.bytes[start..self.index];
        try self.expect("\"");
        return text;
    }

    fn decimal(self: *Cursor, comptime T: type) error{ProtocolError}!T {
        self.skipSpace();
        const start = self.index;
        while (self.index < self.bytes.len and std.ascii.isDigit(self.bytes[self.index])) : (self.index += 1) {}
        const text = self.bytes[start..self.index];
        if (text.len == 0 or (text.len > 1 and text[0] == '0')) return error.ProtocolError;
        return std.fmt.parseInt(T, text, 10) catch return error.ProtocolError;
    }

    fn end(self: *Cursor) error{ProtocolError}!void {
        self.skipSpace();
        if (self.index != self.bytes.len) return error.ProtocolError;
    }
};

fn sessionFor(index: usize) Id {
    var id: Id = "000000".*;
    id[0] = session_id.alphabet[index % session_id.alphabet.len];
    id[1] = session_id.alphabet[(index / session_id.alphabet.len) % session_id.alphabet.len];
    id[2] = session_id.alphabet[index / (session_id.alphabet.len * session_id.alphabet.len)];
    return id;
}

test "a watch frame accepts only the documented shapes" {
    var sessions: [max_watched]Id = undefined;
    try std.testing.expectEqual(Watch.all, try parseWatch("{\"type\":\"watch\",\"sessions\":\"all\"}", &sessions));
    try std.testing.expectEqual(Watch.all, try parseWatch(" { \"type\" : \"watch\" , \"sessions\" : \"all\" } ", &sessions));
    try std.testing.expectEqual(@as(usize, 0), (try parseWatch("{\"type\":\"watch\",\"sessions\":[]}", &sessions)).sessions);
    const two = try parseWatch("{\"type\":\"watch\",\"sessions\":[\"k7m2qx\", \"a00000\"]}", &sessions);
    try std.testing.expectEqual(@as(usize, 2), two.sessions);
    try std.testing.expectEqualStrings("k7m2qx", &sessions[0]);
    try std.testing.expectEqualStrings("a00000", &sessions[1]);
    const refused = [_][]const u8{
        "",
        "{}",
        "{\"type\":\"serve\",\"sessions\":\"all\"}",
        "{\"sessions\":\"all\",\"type\":\"watch\"}",
        "{\"type\":\"watch\",\"sessions\":\"ALL\"}",
        "{\"type\":\"watch\",\"sessions\":\"all\"} x",
        "{\"type\":\"watch\",\"sessions\":\"all\",}",
        "{\"type\":\"watch\",\"sessions\":[\"k7m2q\"]}",
        "{\"type\":\"watch\",\"sessions\":[\"K7M2QX\"]}",
        "{\"type\":\"watch\",\"sessions\":[\"k7m2qi\"]}",
        "{\"type\":\"watch\",\"sessions\":[\"k7m\\u0032x\"]}",
        "{\"type\":\"watch\",\"sessions\":[\"k7m2qx\"",
        "{\"type\":\"watch\",\"sessions\":[\"k7m2qx\" \"a00000\"]}",
        "{\"type\":\"watch\",\"sessions\":[,]}",
        "{\"type\":\"watch\",\"sessions\":null}",
    };
    for (refused) |payload| try std.testing.expectError(error.ProtocolError, parseWatch(payload, &sessions));
    var too_many: [4096]u8 = undefined;
    var length: usize = 0;
    length += (try std.fmt.bufPrint(too_many[length..], "{{\"type\":\"watch\",\"sessions\":[", .{})).len;
    for (0..max_watched + 1) |index| {
        if (index != 0) length += (try std.fmt.bufPrint(too_many[length..], ",", .{})).len;
        length += (try std.fmt.bufPrint(too_many[length..], "\"{s}\"", .{"k7m2qx"})).len;
    }
    length += (try std.fmt.bufPrint(too_many[length..], "]}}", .{})).len;
    try std.testing.expectError(error.ProtocolError, parseWatch(too_many[0..length], &sessions));
}

test "a formatted watch frame parses back to the same watch and Sessions" {
    var sessions: [max_watched]Id = undefined;
    var buf: [max_frame_bytes]u8 = undefined;
    for ([_]usize{ 0, 1, max_watched }) |count| {
        var ids: [max_watched]Id = undefined;
        for (ids[0..count], 0..) |*id, index| id.* = sessionFor(index);
        const text = formatWatch(.{ .sessions = count }, ids[0..count], &buf);
        try std.testing.expectEqual(Watch{ .sessions = count }, try parseWatch(text, &sessions));
        try std.testing.expectEqualSlices(Id, ids[0..count], sessions[0..count]);
    }
    const all = formatWatch(.all, sessions[0..0], &buf);
    try std.testing.expectEqual(Watch.all, try parseWatch(all, &sessions));
}

test "every server frame the Host writes parses back to the frame it formats" {
    const frames = [_]ServerFrame{
        .{ .hello = .{ .line = 0, .instance = @splat(0) } },
        .{ .hello = .{ .line = 7, .instance = @splat(0xab) } },
        .{ .hello = .{ .line = std.math.maxInt(u64), .instance = @splat(0xff) } },
        .{ .changed = sessionFor(0) },
        .{ .changed = sessionFor(255) },
        .resync,
        .{ .failed = .store_failed },
        .{ .failed = .host_stopping },
        .ping,
    };
    var buf: [max_payload_bytes]u8 = undefined;
    for (frames) |frame| {
        const text = formatServer(frame, &buf);
        try std.testing.expectEqualDeep(frame, try parseServer(text));
    }
}

test "a server frame refuses any payload the Host never writes" {
    const refused = [_][]const u8{
        "",
        "{}",
        "{\"type\":\"pong\"}",
        "{\"type\":\"resync\"} x",
        "{\"type\":\"ping\",}",
        "{\"type\":\"failed\"}",
        "{\"type\":\"failed\",\"code\":\"unknown\"}",
        "{\"type\":\"changed\",\"session\":\"K7M2QX\"}",
        "{\"type\":\"changed\",\"session\":\"k7m2q\"}",
        "{\"type\":\"hello\",\"line\":01,\"instance\":\"" ++ "00000000000000000000000000000000" ++ "\"}",
        "{\"type\":\"hello\",\"line\":-1,\"instance\":\"" ++ "00000000000000000000000000000000" ++ "\"}",
        "{\"type\":\"hello\",\"line\":18446744073709551616,\"instance\":\"" ++ "00000000000000000000000000000000" ++ "\"}",
        "{\"type\":\"hello\",\"line\":1,\"instance\":\"00\"}",
        "{\"type\":\"hello\",\"line\":1,\"instance\":\"" ++ "0g0g0g0g0g0g0g0g0g0g0g0g0g0g0g0g" ++ "\"}",
    };
    for (refused) |payload| try std.testing.expectError(error.ProtocolError, parseServer(payload));
}

test "nextFrame yields each whole frame and waits for the rest of a split one" {
    const first_payload = "{\"type\":\"ping\"}";
    const second_payload = "{\"type\":\"resync\"}";
    var bytes: [64]u8 = undefined;
    var length = writeFrame(&bytes, first_payload);
    length += writeFrame(bytes[length..], second_payload);

    const first = (try nextFrame(bytes[0..length])).?;
    try std.testing.expectEqualStrings(first_payload, first.payload);
    try std.testing.expectEqual(prefix_bytes + first_payload.len, first.consumed);
    const second = (try nextFrame(bytes[first.consumed..length])).?;
    try std.testing.expectEqualStrings(second_payload, second.payload);
    try std.testing.expectEqual(length, first.consumed + second.consumed);

    for (0..first.consumed) |cut| try std.testing.expect((try nextFrame(bytes[0..cut])) == null);
    try std.testing.expect((try nextFrame(bytes[0..first.consumed])) != null);
}

test "nextFrame refuses a zero or oversized length and accepts the largest one" {
    var zero: [prefix_bytes]u8 = undefined;
    std.mem.writeInt(u32, &zero, 0, .big);
    try std.testing.expectError(error.ProtocolError, nextFrame(&zero));
    var oversize: [prefix_bytes]u8 = undefined;
    std.mem.writeInt(u32, &oversize, max_frame_bytes + 1, .big);
    try std.testing.expectError(error.ProtocolError, nextFrame(&oversize));
    var largest: [prefix_bytes]u8 = undefined;
    std.mem.writeInt(u32, &largest, max_frame_bytes, .big);
    try std.testing.expect((try nextFrame(&largest)) == null);
}

test "the line use header accepts only the exact lowercase tag names" {
    try std.testing.expectEqual(Use.interactive, parseUse("interactive").?);
    try std.testing.expectEqual(Use.background, parseUse("background").?);
    try std.testing.expectEqual(@as(?Use, null), parseUse("Background"));
    try std.testing.expectEqual(@as(?Use, null), parseUse(""));
    try std.testing.expectEqual(@as(?Use, null), parseUse("background "));
}
