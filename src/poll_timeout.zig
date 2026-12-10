const std = @import("std");

const ns_per_ms: i128 = 1_000_000;
const unbounded: c_int = -1;

pub fn passed(deadline: ?i128, now: i128) bool {
    const end = deadline orelse return false;
    return now >= end;
}

pub fn milliseconds(deadline: ?i128, now: i128, longest: ?u31) ?c_int {
    if (passed(deadline, now)) return null;
    const end = deadline orelse return if (longest) |ms| ms else unbounded;
    const left = @divTrunc(end - now + ns_per_ms - 1, ns_per_ms);
    return @intCast(@min(left, longest orelse std.math.maxInt(c_int)));
}

test "a deadline has passed from its own instant on, and no deadline never passes" {
    const Row = struct { deadline: ?i128, at: i128, want: bool };
    for ([_]Row{
        .{ .deadline = null, .at = 0, .want = false },
        .{ .deadline = null, .at = std.math.maxInt(i64), .want = false },
        .{ .deadline = 10, .at = 9, .want = false },
        .{ .deadline = 10, .at = 10, .want = true },
        .{ .deadline = 10, .at = 11, .want = true },
        .{ .deadline = -5, .at = 0, .want = true },
    }) |row| try std.testing.expectEqual(row.want, passed(row.deadline, row.at));
}

test "a poll waits whole milliseconds rounded up toward its deadline, at most its longest slice, and without bound when it has neither" {
    const Row = struct { deadline: ?i128, at: i128, longest: ?u31, want: ?c_int };
    const huge: i128 = (@as(i128, std.math.maxInt(c_int)) + 5) * ns_per_ms;
    for ([_]Row{
        .{ .deadline = null, .at = 0, .longest = null, .want = -1 },
        .{ .deadline = null, .at = 0, .longest = 100, .want = 100 },
        .{ .deadline = null, .at = 0, .longest = 0, .want = 0 },
        .{ .deadline = 0, .at = 0, .longest = null, .want = null },
        .{ .deadline = 0, .at = 0, .longest = 100, .want = null },
        .{ .deadline = 0, .at = 1, .longest = 100, .want = null },
        .{ .deadline = 0, .at = ns_per_ms, .longest = null, .want = null },
        .{ .deadline = 1, .at = 0, .longest = null, .want = 1 },
        .{ .deadline = ns_per_ms, .at = 0, .longest = null, .want = 1 },
        .{ .deadline = ns_per_ms + 1, .at = 0, .longest = null, .want = 2 },
        .{ .deadline = 5 * ns_per_ms, .at = ns_per_ms, .longest = 100, .want = 4 },
        .{ .deadline = 100 * ns_per_ms, .at = 0, .longest = 100, .want = 100 },
        .{ .deadline = 100 * ns_per_ms + 1, .at = 0, .longest = 100, .want = 100 },
        .{ .deadline = 60_000 * ns_per_ms, .at = 0, .longest = 60_000, .want = 60_000 },
        .{ .deadline = huge, .at = 0, .longest = null, .want = std.math.maxInt(c_int) },
        .{ .deadline = huge, .at = 0, .longest = 100, .want = 100 },
    }) |row| try std.testing.expectEqual(row.want, milliseconds(row.deadline, row.at, row.longest));
}
