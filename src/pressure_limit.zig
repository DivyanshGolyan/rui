const std = @import("std");

pub fn stored(limit: u64) u64 {
    return @min(limit, std.math.maxInt(i64));
}

pub const Prepared = union(enum) {
    compact,
    parts: u64,

    pub fn of(compacting: ?u64) Prepared {
        const limit = compacting orelse return .compact;
        return .{ .parts = stored(limit) };
    }
};

test "a pressure guard's byte limit is stored as an i64, so a larger limit is capped there" {
    const Row = struct { limit: u64, want: u64 };
    for ([_]Row{
        .{ .limit = 0, .want = 0 },
        .{ .limit = 4096, .want = 4096 },
        .{ .limit = std.math.maxInt(i64), .want = std.math.maxInt(i64) },
        .{ .limit = std.math.maxInt(i64) + 1, .want = std.math.maxInt(i64) },
        .{ .limit = std.math.maxInt(u64), .want = std.math.maxInt(i64) },
    }) |row| try std.testing.expectEqual(row.want, stored(row.limit));
}

test "a ready preparation still over the band compacts, and one inside it guards parts at the adjusted limit capped to i64" {
    const Row = struct { adjusted: ?u64, want: Prepared };
    for ([_]Row{
        .{ .adjusted = null, .want = .compact },
        .{ .adjusted = 0, .want = .{ .parts = 0 } },
        .{ .adjusted = 4096, .want = .{ .parts = 4096 } },
        .{ .adjusted = std.math.maxInt(u64), .want = .{ .parts = std.math.maxInt(i64) } },
    }) |row| try std.testing.expectEqual(row.want, Prepared.of(row.adjusted));
}
