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

test "feed tools open and fold rows independently, and refuse either past its cap" {
    const Set = enum { opened, folds };
    const Answer = enum { opens, closes, refused };
    const key: TestKey = .{ .position = 20 };
    const cap = Tools.Opened.capacity;
    const cases = [_]struct { name: []const u8, set: Set, before: usize, has: bool, other_has: bool, answer: Answer }{
        .{ .name = "closed tool row opens", .set = .opened, .before = 0, .has = false, .other_has = false, .answer = .opens },
        .{ .name = "open tool row closes", .set = .opened, .before = 5, .has = true, .other_has = false, .answer = .closes },
        .{ .name = "tool row past the cap is refused", .set = .opened, .before = cap, .has = false, .other_has = false, .answer = .refused },
        .{ .name = "open tool row at the cap closes", .set = .opened, .before = cap, .has = true, .other_has = false, .answer = .closes },
        .{ .name = "tool row opens without unfolding its run", .set = .opened, .before = 5, .has = false, .other_has = true, .answer = .opens },
        .{ .name = "folded run unfolds", .set = .folds, .before = 0, .has = false, .other_has = false, .answer = .opens },
        .{ .name = "unfolded run folds", .set = .folds, .before = 5, .has = true, .other_has = false, .answer = .closes },
        .{ .name = "run past the cap is refused", .set = .folds, .before = cap, .has = false, .other_has = false, .answer = .refused },
        .{ .name = "unfolded run at the cap folds", .set = .folds, .before = cap, .has = true, .other_has = false, .answer = .closes },
        .{ .name = "run unfolds without opening its tool row", .set = .folds, .before = 5, .has = false, .other_has = true, .answer = .opens },
    };
    for (cases) |case| {
        var state: Tools = .{};
        const filler = case.before - @intFromBool(case.has);
        for (0..filler) |i| {
            const other: TestKey = .{ .position = 100 + i };
            switch (case.set) {
                .opened => state.setOpen(other, true),
                .folds => try state.toggleGroup(other),
            }
        }
        if (case.has) switch (case.set) {
            .opened => state.setOpen(key, true),
            .folds => try state.toggleGroup(key),
        };
        if (case.other_has) switch (case.set) {
            .opened => try state.toggleGroup(key),
            .folds => state.setOpen(key, true),
        };
        const other_before = switch (case.set) {
            .opened => state.groupOpen(key),
            .folds => state.isOpen(key),
        };
        switch (case.set) {
            .opened => {
                const asked = state.toolToggle(key);
                if (case.answer == .refused) {
                    try std.testing.expectError(error.OpenToolsFull, asked);
                } else {
                    const open = try asked;
                    try std.testing.expectEqual(case.answer == .opens, open);
                    state.setOpen(key, open);
                    try std.testing.expectEqual(open, state.isOpen(key));
                    state.setOpen(key, open);
                    try std.testing.expectEqual(open, state.isOpen(key));
                }
                try std.testing.expectEqual(case.before == cap and case.answer != .closes, state.openFull());
            },
            .folds => {
                const toggled = state.toggleGroup(key);
                if (case.answer == .refused) {
                    try std.testing.expectError(error.Full, toggled);
                    try std.testing.expect(!state.groupOpen(key));
                } else {
                    try toggled;
                    try std.testing.expectEqual(case.answer == .opens, state.groupOpen(key));
                }
            },
        }
        const other_after = switch (case.set) {
            .opened => state.groupOpen(key),
            .folds => state.isOpen(key),
        };
        try std.testing.expectEqual(other_before, other_after);
        if (case.set == .opened and case.answer == .opens) try std.testing.expect(state.openRows().has(key));
    }
}
