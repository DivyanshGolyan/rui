const std = @import("std");

pub const max_message_bytes = 4096;
pub const max_argument_bytes = 32 * 1024;
pub const min_minutes = 1;
pub const max_minutes = 720;
pub const timeout_ms = 24 * std.time.ms_per_hour;
pub const input_schema = std.fmt.comptimePrint(
    "{{\"type\":\"object\",\"properties\":{{\"interval_minutes\":{{\"type\":\"integer\",\"minimum\":{d},\"maximum\":{d}}},\"message\":{{\"type\":\"string\",\"minLength\":1,\"maxLength\":{d},\"description\":\"Reminder text of at most {d} UTF-8 bytes.\"}}}},\"required\":[\"interval_minutes\",\"message\"],\"additionalProperties\":false}}",
    .{ min_minutes, max_minutes, max_message_bytes, max_message_bytes },
);
pub const invalid_text = std.fmt.comptimePrint(
    "Invalid arguments for tool 'timer': expected only interval_minutes (an integer from {d} to {d}) and message (1 to {d} UTF-8 bytes).",
    .{ min_minutes, max_minutes, max_message_bytes },
);

const Message = @import("bounded.zig").Bounded(max_message_bytes);

pub const Arguments = struct {
    interval_minutes: u16,
    message: Message,
};

pub fn valid(source: anytype) !bool {
    var bytes: [max_argument_bytes]u8 = undefined;
    var length: usize = 0;
    while (try source.peek() != null) {
        if (length == bytes.len) return false;
        bytes[length] = try source.take();
        length += 1;
    }
    return parse(bytes[0..length]) != null;
}

pub fn parse(bytes: []const u8) ?Arguments {
    if (bytes.len > max_argument_bytes) return null;
    var memory: [2 * max_argument_bytes]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&memory);
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, fixed.allocator(), bytes, .{}) catch return null;
    if (parsed != .object or parsed.object.count() != 2) return null;
    const interval = parsed.object.get("interval_minutes") orelse return null;
    const message = parsed.object.get("message") orelse return null;
    if (interval != .integer or interval.integer < min_minutes or interval.integer > max_minutes) return null;
    if (message != .string or message.string.len == 0 or !std.unicode.utf8ValidateSlice(message.string)) return null;
    return .{
        .interval_minutes = @intCast(interval.integer),
        .message = Message.from(message.string) catch return null,
    };
}

test "recurring timer arguments require a whole minute interval and bounded UTF-8 text" {
    const minimum = parse("{\"interval_minutes\":1,\"message\":\"caf\\u00e9\\nnow\"}") orelse return error.ExpectedTimer;
    try std.testing.expectEqual(@as(u16, min_minutes), minimum.interval_minutes);
    try std.testing.expectEqualStrings("café\nnow", minimum.message.slice());
    const maximum = parse("{\"message\":\"Reminder\",\"interval_minutes\":720}") orelse return error.ExpectedTimer;
    try std.testing.expectEqual(@as(u16, max_minutes), maximum.interval_minutes);
    for ([_][]const u8{
        "{}",
        "{\"interval_minutes\":0,\"message\":\"x\"}",
        "{\"interval_minutes\":721,\"message\":\"x\"}",
        "{\"interval_minutes\":1.0,\"message\":\"x\"}",
        "{\"interval_minutes\":1e0,\"message\":\"x\"}",
        "{\"interval_minutes\":\"1\",\"message\":\"x\"}",
        "{\"interval_minutes\":1,\"message\":\"\"}",
        "{\"interval_minutes\":1,\"message\":\"\xff\"}",
        "{\"interval_minutes\":1,\"message\":7}",
        "{\"interval_minutes\":1,\"message\":\"x\",\"extra\":0}",
        "{\"interval_minutes\":1,\"message\":\"x\",\"message\":\"y\"}",
        "{\"interval_minutes\":1,\"message\":\"x\"}{}",
    }) |bytes| try std.testing.expect(parse(bytes) == null);

    const escaped = comptime blk: {
        @setEvalBranchQuota(10_000);
        var bytes: [6 * max_message_bytes]u8 = undefined;
        for (0..max_message_bytes) |i| @memcpy(bytes[i * 6 ..][0..6], "\\u0061");
        break :blk bytes;
    };
    const prefix = "{\"interval_minutes\":1,\"message\":\"";
    const suffix = "\"}";
    const full = parse(prefix ++ &escaped ++ suffix) orelse return error.ExpectedMaximumMessage;
    try std.testing.expectEqual(max_message_bytes, full.message.len);
    try std.testing.expect(parse(prefix ++ &escaped ++ "a" ++ suffix) == null);
    const multibyte = comptime blk: {
        @setEvalBranchQuota(10_000);
        var bytes: [max_message_bytes]u8 = undefined;
        for (0..max_message_bytes / 2) |i| @memcpy(bytes[i * 2 ..][0..2], "é");
        break :blk bytes;
    };
    const full_utf8 = parse(prefix ++ &multibyte ++ suffix) orelse return error.ExpectedMaximumMessage;
    try std.testing.expectEqual(max_message_bytes, full_utf8.message.len);
    try std.testing.expect(parse(prefix ++ &multibyte ++ "a" ++ suffix) == null);
}
