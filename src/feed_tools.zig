//! What the person opened in the chat feed: which tool rows show their detail and which finished
//! runs of steps are unfolded, keyed by feed row. The feed window draws from it; it keeps no rows.

const std = @import("std");
const tool_fold = @import("tool_fold.zig");

/// The choices for feed rows named by `Key`; the feed window gives its own row key.
pub fn State(comptime Key: type) type {
    return struct {
        const Self = @This();
        /// Open tool rows (one owner of the open-set type: tool_fold.Folds).
        pub const Opened = tool_fold.Folds(Key);

        opened: Opened = .{},
        folds: Opened = .{},

        pub fn isOpen(self: *const Self, key: Key) bool {
            return self.opened.has(key);
        }

        /// The open rows a read renders with their detail.
        pub fn openRows(self: *const Self) Opened {
            return self.opened;
        }

        pub fn openFull(self: *const Self) bool {
            return self.opened.full();
        }

        /// The open state a toggle of this tool row asks for; refuses to open a row past the open-rows cap.
        pub fn toolToggle(self: *const Self, key: Key) error{OpenToolsFull}!bool {
            const has = self.opened.has(key);
            if (!has and self.opened.full()) return error.OpenToolsFull;
            return !has;
        }

        /// Moves the tool row's open state to `open`. toolToggle refuses an opening past capacity before any caller gets here.
        pub fn setOpen(self: *Self, key: Key, open: bool) void {
            if (self.opened.has(key) == open) return;
            self.opened = self.opened.update(.{ .toggle = key }) catch unreachable;
        }

        pub fn toggleGroup(self: *Self, key: Key) error{Full}!void {
            self.folds = try self.folds.update(.{ .toggle = key });
        }

        pub fn groupOpen(self: *const Self, key: Key) bool {
            return self.folds.has(key);
        }
    };
}

const TestKey = struct { position: u64, ordinal: u64 = 0 };
const Tools = State(TestKey);

test "feed tools open, close and fold rows, and refuse an opening past the cap" {
    const cases = [_]struct { name: []const u8, open_first: usize, key: TestKey, toggle: error{OpenToolsFull}!bool }{
        .{ .name = "closed row opens", .open_first = 0, .key = .{ .position = 5 }, .toggle = true },
        .{ .name = "open row closes", .open_first = 6, .key = .{ .position = 5 }, .toggle = false },
        .{ .name = "closed row past the cap is refused", .open_first = Tools.Opened.capacity, .key = .{ .position = 999 }, .toggle = error.OpenToolsFull },
        .{ .name = "open row at the cap still closes", .open_first = Tools.Opened.capacity, .key = .{ .position = 3 }, .toggle = false },
    };
    for (cases) |case| {
        var state: Tools = .{};
        for (0..case.open_first) |position| state.setOpen(.{ .position = position }, true);
        try std.testing.expectEqual(case.toggle, state.toolToggle(case.key));
        const wanted = case.toggle catch continue;
        state.setOpen(case.key, wanted);
        try std.testing.expectEqual(wanted, state.isOpen(case.key));
        state.setOpen(case.key, wanted);
        try std.testing.expectEqual(wanted, state.isOpen(case.key));
    }

    var state: Tools = .{};
    const run: TestKey = .{ .position = 7, .ordinal = 1 };
    try std.testing.expect(!state.groupOpen(run));
    try state.toggleGroup(run);
    try std.testing.expect(state.groupOpen(run) and !state.isOpen(run));
    try state.toggleGroup(run);
    try std.testing.expect(!state.groupOpen(run));
}
