//! The draft's image viewer: which held image it shows, and what each of its keys does. The draft owns the images; the
//! viewer holds only the place of the one it shows, so a removal here and the draft's own count cannot disagree.
const std = @import("std");

pub const Key = enum { previous, next, remove, close };

/// What a key leaves: the place now shown, or the viewer closed; `removed` names the place the draft must drop first.
pub const Outcome = struct { removed: ?usize = null, shown: ?usize };

/// The outcome of `key` while the viewer shows place `at` of `count` held images. Arrows stop at the ends; removing
/// shows the image that took the removed one's place, or the one before it at the end, and closes on the last.
fn step(at: usize, count: usize, key: Key) Outcome {
    std.debug.assert(at < count);
    return switch (key) {
        .previous => .{ .shown = at -| 1 },
        .next => .{ .shown = @min(at + 1, count - 1) },
        .remove => .{ .removed = at, .shown = if (count == 1) null else @min(at, count - 2) },
        .close => .{ .shown = null },
    };
}

/// The viewer the chat holds: which place it shows, if any. Each answer takes the draft's current image count.
pub const Viewer = struct {
    at: ?usize = null,

    /// A click opens a place, a tile's own remove closes the viewer, and a key steps it.
    pub const Event = union(enum) { open: usize, close, key: Key };

    /// Steps the viewer over `count` held images; returns the place the draft must drop first, if any. A key
    /// while nothing is shown does nothing.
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

    /// A place the draft no longer holds closes the viewer for good, so a later paste cannot reopen it.
    pub fn settle(self: *Viewer, count: usize) void {
        self.at = self.shown(count);
    }
};

/// Which image the viewer shows over the screen: one the draft holds, or one a sent message carries.
pub const Shown = enum { draft, history };

/// The key a shown image takes: a draft image all four, a sent message's image only close; null leaves the key unused
/// and the viewer as it is.
pub fn takes(shown: Shown, key: ?Key) ?Key {
    const taken = key orelse return null;
    return switch (shown) {
        .draft => taken,
        .history => if (taken == .close) .close else null,
    };
}

/// The place the viewer shows while the draft holds `count` images: none once its place is gone.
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
