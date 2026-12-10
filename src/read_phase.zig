const std = @import("std");

pub const ReadPhase = enum {
    activity,
    fill,
    inspection,
    permission,
    tool,
    recall,
    hint,

    pub fn readsFeed(self: ReadPhase) bool {
        return self == .activity or self == .permission;
    }
};

test "only an activity or permission read reads the feed" {
    const Row = struct { phase: ReadPhase, feed: bool };
    for ([_]Row{
        .{ .phase = .activity, .feed = true },
        .{ .phase = .permission, .feed = true },
        .{ .phase = .inspection, .feed = false },
        .{ .phase = .fill, .feed = false },
        .{ .phase = .tool, .feed = false },
        .{ .phase = .recall, .feed = false },
        .{ .phase = .hint, .feed = false },
    }) |row| {
        try std.testing.expectEqual(row.feed, row.phase.readsFeed());
    }
}
