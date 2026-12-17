const std = @import("std");

pub const ReadPhase = enum {
    activity,
    fill,
    inspection,
    permission,
    tool,
    images,
    recall,
    hint,

    pub fn readsFeed(self: ReadPhase) bool {
        return self == .activity or self == .permission;
    }

    pub fn readsConfigure(self: ReadPhase, configure_job: bool) bool {
        return self == .inspection and configure_job;
    }
};

test "only an activity or permission read reads the feed, and only an inspection for a configure job reads a configure" {
    const Row = struct { phase: ReadPhase, feed: bool, configure: bool };
    for ([_]Row{
        .{ .phase = .activity, .feed = true, .configure = false },
        .{ .phase = .permission, .feed = true, .configure = false },
        .{ .phase = .inspection, .feed = false, .configure = true },
        .{ .phase = .fill, .feed = false, .configure = false },
        .{ .phase = .images, .feed = false, .configure = false },
        .{ .phase = .tool, .feed = false, .configure = false },
        .{ .phase = .recall, .feed = false, .configure = false },
        .{ .phase = .hint, .feed = false, .configure = false },
    }) |row| {
        try std.testing.expectEqual(row.feed, row.phase.readsFeed());
        try std.testing.expectEqual(row.configure, row.phase.readsConfigure(true));
        try std.testing.expect(!row.phase.readsConfigure(false));
    }
}
