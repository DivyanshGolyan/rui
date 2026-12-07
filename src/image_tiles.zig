//! The keyboard's place among the draft's image tiles: which tile is selected, and what each key does with it. The draft owns
//! the images and the composer draws the tiles; the selection holds only the place of one tile, so a removal and the tiles
//! shown cannot disagree.
const std = @import("std");

/// The keys that act on a selected tile. `other` is any key the tiles do not claim: it returns the caret to the draft.
pub const Key = enum { previous, next, open, remove, leave, other };

/// What a key leaves: the tile now selected (null returns to the draft), the tile to open, or the tile to remove first.
pub const Outcome = struct { selected: ?usize = null, opened: ?usize = null, removed: ?usize = null };

/// The outcome of `key` while tile `at` of `count` tiles shown is selected. Arrows stop at the ends and do not wrap.
/// Removing selects the tile that took the removed one's place, or the one before it at the end, and returns to the
/// draft when none is left.
pub fn step(at: usize, count: usize, key: Key) Outcome {
    std.debug.assert(at < count);
    return switch (key) {
        .previous => .{ .selected = at -| 1 },
        .next => .{ .selected = @min(at + 1, count - 1) },
        .open => .{ .opened = at },
        .remove => .{ .removed = at, .selected = if (count == 1) null else @min(at, count - 2) },
        .leave, .other => .{},
    };
}

/// The tile the selection names while `count` tiles are shown: none once its tile is gone.
pub fn shown(selected: ?usize, count: usize) ?usize {
    const at = selected orelse return null;
    return if (at < count) at else null;
}

test "the tile keys move the selection between shown tiles, stop at the ends and return to the draft on leave or other" {
    const Case = struct { at: usize, count: usize, key: Key, outcome: Outcome };
    const cases = [_]Case{
        .{ .at = 0, .count = 3, .key = .previous, .outcome = .{ .selected = 0 } },
        .{ .at = 2, .count = 3, .key = .previous, .outcome = .{ .selected = 1 } },
        .{ .at = 1, .count = 3, .key = .next, .outcome = .{ .selected = 2 } },
        .{ .at = 2, .count = 3, .key = .next, .outcome = .{ .selected = 2 } },
        .{ .at = 0, .count = 1, .key = .previous, .outcome = .{ .selected = 0 } },
        .{ .at = 0, .count = 1, .key = .next, .outcome = .{ .selected = 0 } },
        .{ .at = 1, .count = 3, .key = .open, .outcome = .{ .opened = 1 } },
        .{ .at = 0, .count = 3, .key = .remove, .outcome = .{ .removed = 0, .selected = 0 } },
        .{ .at = 1, .count = 3, .key = .remove, .outcome = .{ .removed = 1, .selected = 1 } },
        .{ .at = 2, .count = 3, .key = .remove, .outcome = .{ .removed = 2, .selected = 1 } },
        .{ .at = 0, .count = 1, .key = .remove, .outcome = .{ .removed = 0, .selected = null } },
        .{ .at = 1, .count = 3, .key = .leave, .outcome = .{} },
        .{ .at = 1, .count = 3, .key = .other, .outcome = .{} },
    };
    for (cases) |case| try std.testing.expectEqual(case.outcome, step(case.at, case.count, case.key));
}

test "the selection names a tile only while the tiles shown still include it" {
    try std.testing.expectEqual(@as(?usize, null), shown(null, 3));
    try std.testing.expectEqual(@as(?usize, 2), shown(2, 3));
    try std.testing.expectEqual(@as(?usize, null), shown(3, 3));
    try std.testing.expectEqual(@as(?usize, null), shown(0, 0));
}
