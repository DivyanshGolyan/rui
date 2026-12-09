const std = @import("std");

pub const Key = enum { previous, next, remove, close };

pub const Outcome = struct { removed: ?usize = null, shown: ?usize };

fn step(at: usize, count: usize, key: Key) Outcome {
    std.debug.assert(at < count);
    return switch (key) {
        .previous => .{ .shown = at -| 1 },
        .next => .{ .shown = @min(at + 1, count - 1) },
        .remove => .{ .removed = at, .shown = if (count == 1) null else @min(at, count - 2) },
        .close => .{ .shown = null },
    };
}

pub const Viewer = struct {
    at: ?usize = null,

    pub const Event = union(enum) { open: usize, close, key: Key };

    pub fn update(self: *Viewer, count: usize, event: Event) ?usize {
        switch (event) {
            .open => |place| self.at = place,
            .close => self.at = null,
            .key => |key| {
                const at = self.shown(count) orelse return null;
                const outcome = step(at, count, key);
                self.at = outcome.shown;
                return outcome.removed;
            },
        }
        return null;
    }

    pub fn shown(self: *const Viewer, count: usize) ?usize {
        return shownOf(self.at, count);
    }

    pub fn settle(self: *Viewer, count: usize) void {
        self.at = self.shown(count);
    }
};

pub const Shown = enum { draft, history };

pub fn takes(shown: Shown, key: ?Key) ?Key {
    const taken = key orelse return null;
    return switch (shown) {
        .draft => taken,
        .history => if (taken == .close) .close else null,
    };
}

fn shownOf(viewing: ?usize, count: usize) ?usize {
    const at = viewing orelse return null;
    return if (at < count) at else null;
}

test "the viewer's keys move between held images, stop at the ends, remove in place and close on the last" {
    const Case = struct { at: usize, count: usize, key: Key, outcome: Outcome };
    const cases = [_]Case{
        .{ .at = 0, .count = 3, .key = .previous, .outcome = .{ .shown = 0 } },
        .{ .at = 2, .count = 3, .key = .previous, .outcome = .{ .shown = 1 } },
        .{ .at = 1, .count = 3, .key = .next, .outcome = .{ .shown = 2 } },
        .{ .at = 2, .count = 3, .key = .next, .outcome = .{ .shown = 2 } },
        .{ .at = 0, .count = 3, .key = .remove, .outcome = .{ .removed = 0, .shown = 0 } },
        .{ .at = 1, .count = 3, .key = .remove, .outcome = .{ .removed = 1, .shown = 1 } },
        .{ .at = 2, .count = 3, .key = .remove, .outcome = .{ .removed = 2, .shown = 1 } },
        .{ .at = 0, .count = 1, .key = .remove, .outcome = .{ .removed = 0, .shown = null } },
        .{ .at = 1, .count = 3, .key = .close, .outcome = .{ .shown = null } },
    };
    for (cases) |case| try std.testing.expectEqual(case.outcome, step(case.at, case.count, case.key));
    try std.testing.expectEqual(@as(?usize, null), shownOf(null, 3));
    try std.testing.expectEqual(@as(?usize, 2), shownOf(2, 3));
    try std.testing.expectEqual(@as(?usize, null), shownOf(3, 3));
}

test "the viewer opens on a click, steps on keys only while shown, and closes for good once its place is gone" {
    var viewer: Viewer = .{};
    try std.testing.expectEqual(@as(?usize, null), viewer.update(3, .{ .key = .remove }));
    try std.testing.expectEqual(@as(?usize, null), viewer.shown(3));
    _ = viewer.update(3, .{ .open = 2 });
    try std.testing.expectEqual(@as(?usize, 2), viewer.shown(3));
    try std.testing.expectEqual(@as(?usize, 2), viewer.update(3, .{ .key = .remove }));
    try std.testing.expectEqual(@as(?usize, 1), viewer.shown(2));
    viewer.settle(1);
    try std.testing.expectEqual(@as(?usize, null), viewer.shown(3));
    _ = viewer.update(3, .{ .open = 0 });
    _ = viewer.update(3, .close);
    try std.testing.expectEqual(@as(?usize, null), viewer.shown(3));
}

test "a draft image takes every viewer key and a sent message's image only close" {
    const keys = [_]?Key{ null, .previous, .next, .remove, .close };
    for (std.enums.values(Shown)) |shown| for (keys) |key| {
        errdefer std.debug.print("shown={s} key={?}\n", .{ @tagName(shown), key });
        const want: ?Key = switch (shown) {
            .draft => key,
            .history => if (key == .close) .close else null,
        };
        try std.testing.expectEqual(want, takes(shown, key));
    };
}
