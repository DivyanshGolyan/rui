const std = @import("std");
const Delivery = @import("github_sample.zig").Delivery;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;
const Text = []const u8;

fn prefix(text: Text, limit: usize) Text {
    if (text.len <= limit) return text;
    var end = limit;
    while (end > 0 and text[end] & 0xc0 == 0x80) end -= 1;
    return text[0..end];
}

fn bounded(arena: Allocator, value: Value, limit: usize, truncated: *bool) !Value {
    switch (value) {
        .string => |s| {
            if (s.len > limit) truncated.* = true;
            return .{ .string = prefix(s, limit) };
        },
        .object => |object| {
            var result: Value = .{ .object = .empty };
            var it = object.iterator();
            while (it.next()) |entry| {
                const child = try bounded(arena, entry.value_ptr.*, limit, truncated);
                try result.object.put(arena, entry.key_ptr.*, child);
            }
            return result;
        },
        else => return value,
    }
}

pub fn encode(arena: Allocator, delivery: Delivery, max: usize) !Text {
    var limit: usize = 4096;
    while (limit >= 64) : (limit /= 2) {
        var truncated = false;
        var payload = try bounded(arena, delivery.payload, limit, &truncated);
        if (truncated) try payload.object.put(arena, "truncated", .{ .bool = true });
        if (delivery.end) |reason| {
            try payload.object.put(arena, "outcome", .{ .string = "completed" });
            try payload.object.put(arena, "reason", .{ .string = @tagName(reason) });
        }
        const text = try std.json.Stringify.valueAlloc(arena, payload, .{});
        if (text.len <= max) return text;
    }
    return error.EventTooLarge;
}

test "GitHub delivery bounds escaped text without modifying the matched payload" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const letters: [4095]u8 = @splat('a');
    const body: []const u8 = &(letters ++ "🦋");
    const raw = try std.json.Stringify.valueAlloc(arena, .{ .event = "issue_comment", .comment = .{ .body = body } }, .{});
    const full = try std.json.parseFromSliceLeaky(Value, arena, raw, .{});
    const encoded = try encode(arena, .{ .payload = full, .end = .until_matched }, 8192);
    const got = try std.json.parseFromSliceLeaky(Value, arena, encoded, .{});
    try std.testing.expect(got.object.get("truncated").?.bool);
    try std.testing.expectEqualStrings("until_matched", got.object.get("reason").?.string);
    try std.testing.expectEqual(4095, got.object.get("comment").?.object.get("body").?.string.len);
    try std.testing.expectEqualStrings(body, full.object.get("comment").?.object.get("body").?.string);
    const newlines: [4096]u8 = @splat('\n');
    var escaped: Value = .{ .object = .empty };
    try escaped.object.put(arena, "body", .{ .string = &newlines });
    try std.testing.expect((try encode(arena, .{ .payload = escaped }, 8192)).len <= 8192);
}
