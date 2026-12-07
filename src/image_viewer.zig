//! The draft's image viewer: which held image it shows, and what each of its keys does. The draft owns the images; the
//! viewer holds only the place of the one it shows, so a removal here and the draft's own count cannot disagree.
const std = @import("std");

pub const Key = enum { previous, next, remove, close };

/// What a key leaves: the place now shown, or the viewer closed; `removed` names the place the draft must drop first.
pub const Outcome = struct { removed: ?usize = null, shown: ?usize };

/// The outcome of `key` while the viewer shows place `at` of `count` held images. Arrows stop at the ends; removing
/// shows the image that took the removed one's place, or the one before it at the end, and closes on the last.
pub fn step(at: usize, count: usize, key: Key) Outcome {
    std.debug.assert(at < count);
    return switch (key) {
        .previous => .{ .shown = at -| 1 },
        .next => .{ .shown = @min(at + 1, count - 1) },
        .remove => .{ .removed = at, .shown = if (count == 1) null else @min(at, count - 2) },
        .close => .{ .shown = null },
    };
}

/// The place the viewer shows while the draft holds `count` images: none once its place is gone.
pub fn shown(viewing: ?usize, count: usize) ?usize {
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
    try std.testing.expectEqual(@as(?usize, null), shown(null, 3));
    try std.testing.expectEqual(@as(?usize, 2), shown(2, 3));
    try std.testing.expectEqual(@as(?usize, null), shown(3, 3));
}
