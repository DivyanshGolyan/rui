//! What the person opened in the chat feed: which tool rows show their detail and which finished
//! runs of steps are unfolded, keyed by feed row. The feed window draws from it; it keeps no rows.

const std = @import("std");
const tool_fold = @import("tool_fold.zig");

/// A feed row: its message position, and its place among rows that share the position.
pub const Key = struct {
    position: u64,
    ordinal: u64 = 0,

    pub fn order(a: Key, b: Key) std.math.Order {
        const primary = std.math.order(a.position, b.position);
        return if (primary == .eq) std.math.order(a.ordinal, b.ordinal) else primary;
    }
};

/// Open tool rows (one owner of the open-set type: tool_fold.Folds).
pub const Opened = tool_fold.Folds(Key);

pub const State = struct {
    opened: Opened = .{},
    folds: Opened = .{},

    pub fn isOpen(self: *const State, key: Key) bool {
        return self.opened.has(key);
    }

    /// The open rows a read renders with their detail.
    pub fn openRows(self: *const State) Opened {
        return self.opened;
    }

    pub fn openFull(self: *const State) bool {
        return self.opened.full();
    }

    /// The open state a toggle of this tool row asks for; refuses to open a row past the open-rows cap.
    pub fn toolToggle(self: *const State, key: Key) error{OpenToolsFull}!bool {
        const has = self.opened.has(key);
        if (!has and self.opened.full()) return error.OpenToolsFull;
        return !has;
    }

    /// Moves the tool row's open state to `open`. toolToggle refuses an opening past capacity before any caller gets here.
    pub fn setOpen(self: *State, key: Key, open: bool) void {
        if (self.opened.has(key) == open) return;
        self.opened = self.opened.update(.{ .toggle = key }) catch unreachable;
    }

    pub fn toggleGroup(self: *State, key: Key) error{Full}!void {
        self.folds = try self.folds.update(.{ .toggle = key });
    }

    pub fn groupOpen(self: *const State, key: Key) bool {
        return self.folds.has(key);
    }
};

test "feed tools open, close and fold rows, and refuse an opening past the cap" {
    const cases = [_]struct { name: []const u8, open_first: usize, key: Key, toggle: error{OpenToolsFull}!bool }{
        .{ .name = "closed row opens", .open_first = 0, .key = .{ .position = 5 }, .toggle = true },
        .{ .name = "open row closes", .open_first = 6, .key = .{ .position = 5 }, .toggle = false },
        .{ .name = "closed row past the cap is refused", .open_first = Opened.capacity, .key = .{ .position = 999 }, .toggle = error.OpenToolsFull },
        .{ .name = "open row at the cap still closes", .open_first = Opened.capacity, .key = .{ .position = 3 }, .toggle = false },
    };
    for (cases) |case| {
        var state: State = .{};
        for (0..case.open_first) |position| state.setOpen(.{ .position = position }, true);
        try std.testing.expectEqual(case.toggle, state.toolToggle(case.key));
        const wanted = case.toggle catch continue;
        state.setOpen(case.key, wanted);
        try std.testing.expectEqual(wanted, state.isOpen(case.key));
        state.setOpen(case.key, wanted);
        try std.testing.expectEqual(wanted, state.isOpen(case.key));
    }

    var state: State = .{};
    const run: Key = .{ .position = 7, .ordinal = 1 };
    try std.testing.expect(!state.groupOpen(run));
    try state.toggleGroup(run);
    try std.testing.expect(state.groupOpen(run) and !state.isOpen(run));
    try state.toggleGroup(run);
    try std.testing.expect(!state.groupOpen(run));
}

test "feed keys order by position, then ordinal" {
    try std.testing.expectEqual(std.math.Order.lt, Key.order(.{ .position = 1, .ordinal = 9 }, .{ .position = 2 }));
    try std.testing.expectEqual(std.math.Order.gt, Key.order(.{ .position = 2, .ordinal = 1 }, .{ .position = 2 }));
    try std.testing.expectEqual(std.math.Order.eq, Key.order(.{ .position = 2 }, .{ .position = 2 }));
}
