const std = @import("std");

pub const Cursor = struct {
    at: u8 = 0,

    pub fn next(cursor: Cursor, has_work: []const bool) ?u8 {
        const len = has_work.len;
        const start = cursor.at % len;
        var offset: usize = 0;
        while (offset < len) : (offset += 1) {
            const index = (start + offset) % len;
            if (has_work[index]) return @intCast(index);
        }
        return null;
    }

    pub fn served(cursor: *Cursor, index: u8, count: u8) void {
        cursor.at = @intCast((@as(usize, index) + 1) % count);
    }

    pub fn order(cursor: Cursor, has_work: []const bool, out: []u8) []u8 {
        const len = has_work.len;
        if (len == 0) return out[0..0];
        const start = cursor.at % len;
        var count: usize = 0;
        var offset: usize = 0;
        while (offset < len) : (offset += 1) {
            const index = (start + offset) % len;
            if (!has_work[index]) continue;
            out[count] = @intCast(index);
            count += 1;
        }
        return out[0..count];
    }
};

test "L1 W1 a single lane returns its index only while it has work" {
    const cursor: Cursor = .{};
    const working = [_]bool{true};
    const idle = [_]bool{false};
    try std.testing.expectEqual(@as(?u8, 0), cursor.next(&working));
    try std.testing.expectEqual(@as(?u8, null), cursor.next(&idle));
}

test "L1 W1 rotation over three busy lanes visits each in turn" {
    var cursor: Cursor = .{};
    const has_work = [_]bool{ true, true, true };
    try std.testing.expectEqual(@as(?u8, 0), cursor.next(&has_work));
    cursor.served(0, 3);
    try std.testing.expectEqual(@as(?u8, 1), cursor.next(&has_work));
    cursor.served(1, 3);
    try std.testing.expectEqual(@as(?u8, 2), cursor.next(&has_work));
    cursor.served(2, 3);
    try std.testing.expectEqual(@as(?u8, 0), cursor.next(&has_work));
}

test "L1 W1 idle lanes are skipped and the scan wraps around" {
    var cursor: Cursor = .{};
    const has_work = [_]bool{ true, false, true, false };
    try std.testing.expectEqual(@as(?u8, 0), cursor.next(&has_work));
    cursor.served(0, 4);
    try std.testing.expectEqual(@as(?u8, 2), cursor.next(&has_work));
    cursor.served(2, 4);
    try std.testing.expectEqual(@as(?u8, 0), cursor.next(&has_work));
}

test "L1 W1 a peek without served leaves the cursor where it was" {
    var cursor: Cursor = .{};
    const has_work = [_]bool{ true, true, true };
    try std.testing.expectEqual(@as(?u8, 0), cursor.next(&has_work));
    try std.testing.expectEqual(@as(?u8, 0), cursor.next(&has_work));
    try std.testing.expectEqual(@as(u8, 0), cursor.at);
}

test "L1 W1 serving the last lane wraps the cursor to the first" {
    var cursor: Cursor = .{};
    cursor.served(2, 3);
    try std.testing.expectEqual(@as(u8, 0), cursor.at);
    cursor.served(15, 16);
    try std.testing.expectEqual(@as(u8, 0), cursor.at);
}

test "L1 W1 no lane with work returns null from any cursor position" {
    const cursor: Cursor = .{ .at = 2 };
    const idle = [_]bool{ false, false, false, false };
    try std.testing.expectEqual(@as(?u8, null), cursor.next(&idle));
}

test "L1 W2d order starts at the cursor and rotates through every busy lane" {
    var out: [4]u8 = undefined;
    const cursor: Cursor = .{ .at = 1 };
    const has_work = [_]bool{ true, true, true };
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 0 }, cursor.order(&has_work, &out));
}

test "L1 W2d order skips idle lanes" {
    var out: [4]u8 = undefined;
    const has_work = [_]bool{ true, false, true, false };
    try std.testing.expectEqualSlices(u8, &.{ 0, 2 }, (Cursor{}).order(&has_work, &out));
    try std.testing.expectEqualSlices(u8, &.{ 2, 0 }, (Cursor{ .at = 2 }).order(&has_work, &out));
}

test "L1 W2d order wraps past the last lane back to the first" {
    var out: [4]u8 = undefined;
    const cursor: Cursor = .{ .at = 3 };
    const has_work = [_]bool{ true, false, false, true };
    try std.testing.expectEqualSlices(u8, &.{ 3, 0 }, cursor.order(&has_work, &out));
}

test "L1 W2d order is empty when no lane has work" {
    var out: [4]u8 = undefined;
    const cursor: Cursor = .{ .at = 2 };
    const idle = [_]bool{ false, false, false, false };
    try std.testing.expectEqual(@as(usize, 0), cursor.order(&idle, &out).len);
}
