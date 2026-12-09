const std = @import("std");

pub const max_bytes = 4096;

pub fn valid(allocator: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}!bool {
    if (bytes.len > max_bytes) return false;
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, bytes, .{ .duplicate_field_behavior = .@"error" }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer parsed.deinit();
    const object = switch (parsed.value) {
        .object => |object| object,
        else => return false,
    };
    for (object.values()) |value| if (value != .string) return false;
    return true;
}

test "metadata is a flat object of strings within its size" {
    const cases = [_]struct { bytes: []const u8, want: bool }{
        .{ .bytes = "{}", .want = true },
        .{ .bytes = "{\"drift/map\":\"1234\",\"drift/wake\":\"w-9\"}", .want = true },
        .{ .bytes = "{\"n\":1}", .want = false },
        .{ .bytes = "{\"o\":{\"a\":\"b\"}}", .want = false },
        .{ .bytes = "{\"a\":\"1\",\"a\":\"2\"}", .want = false },
        .{ .bytes = "[\"a\"]", .want = false },
        .{ .bytes = "\"a\"", .want = false },
        .{ .bytes = "{", .want = false },
    };
    for (cases) |case| try std.testing.expectEqual(case.want, try valid(std.testing.allocator, case.bytes));
    var large: [max_bytes + 1]u8 = undefined;
    @memset(&large, ' ');
    large[0] = '{';
    large[max_bytes] = '}';
    try std.testing.expect(!try valid(std.testing.allocator, &large));
    large[max_bytes - 1] = '}';
    try std.testing.expect(try valid(std.testing.allocator, large[0..max_bytes]));
}
