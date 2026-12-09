const std = @import("std");

pub const Key = enum { previous, next, open, remove, leave, other };

pub const Outcome = struct { selected: ?usize = null, opened: ?usize = null, removed: ?usize = null };

fn step(at: usize, count: usize, key: Key) Outcome {
    std.debug.assert(at < count);
    return switch (key) {
        .previous => .{ .selected = at -| 1 },
        .next => .{ .selected = @min(at + 1, count - 1) },
        .open => .{ .opened = at },
        .remove => .{ .removed = at, .selected = if (count == 1) null else @min(at, count - 2) },
        .leave, .other => .{},
    };
}

pub fn shown(selected: ?usize, count: usize) ?usize {
    const at = selected orelse return null;
    return if (at < count) at else null;
}

pub const Selection = struct {
    at: ?usize = null,

    pub fn enter(self: *Selection, count: usize) void {
        std.debug.assert(count != 0);
        self.at = count - 1;
    }

    pub fn press(self: *Selection, at: usize, count: usize, key: Key) Outcome {
        const outcome = step(at, count, key);
        self.at = outcome.selected;
        return outcome;
    }

    pub fn leave(self: *Selection) void {
        self.at = null;
    }

    pub fn selected(self: *const Selection, count: usize) ?usize {
        return shown(self.at, count);
    }

    pub fn settle(self: *Selection, count: usize) void {
        self.at = shown(self.at, count);
    }
};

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

test "a selection enters at the last tile, follows each key's outcome, and drops a tile no longer shown" {
    var selection: Selection = .{};
    try std.testing.expectEqual(@as(?usize, null), selection.selected(3));
    selection.enter(3);
    try std.testing.expectEqual(@as(?usize, 2), selection.selected(3));
    try std.testing.expectEqual(Outcome{ .removed = 2, .selected = 1 }, selection.press(2, 3, .remove));
    try std.testing.expectEqual(@as(?usize, 1), selection.selected(2));
    try std.testing.expectEqual(Outcome{ .opened = 1 }, selection.press(1, 2, .open));
    try std.testing.expectEqual(@as(?usize, null), selection.selected(2));
    selection.enter(2);
    selection.settle(1);
    try std.testing.expectEqual(@as(?usize, null), selection.selected(2));
    selection.enter(2);
    selection.leave();
    try std.testing.expectEqual(@as(?usize, null), selection.selected(2));
}
