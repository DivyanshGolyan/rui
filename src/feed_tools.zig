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

        /// One part of one tool row, which opens on its own inside the open row.
        pub const Part = struct { key: Key, side: tool_fold.Side };
        pub const OpenParts = tool_fold.Folds(Part);

        opened: Opened = .{},
        folds: Opened = .{},
        parts: OpenParts = .{},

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
        pub fn setOpen(self: *Self, key: Key, open: bool) error{OpenToolsFull}!void {
            if (self.opened.has(key) == open) return;
            self.opened = self.opened.update(.{ .toggle = key }) catch return error.OpenToolsFull;
        }

        /// The parts the read draws whole, across every tool row.
        pub fn openParts(self: *const Self) OpenParts {
            return self.parts;
        }

        pub fn partsOf(self: *const Self, key: Key) tool_fold.Parts {
            return partsIn(self.parts, key);
        }

        /// The parts of one row that a set of open parts holds; a read asks this of the set it was given.
        pub fn partsIn(parts: OpenParts, key: Key) tool_fold.Parts {
            return .{ .input = parts.has(.{ .key = key, .side = .input }), .output = parts.has(.{ .key = key, .side = .output }) };
        }

        /// The parts a toggle of one part asks for; refuses to open a part past the open-parts cap.
        pub fn partToggle(self: *const Self, key: Key, side: tool_fold.Side) error{OpenToolsFull}!tool_fold.Parts {
            const parts = self.partsOf(key);
            const open = !parts.of(side);
            if (open and self.parts.full()) return error.OpenToolsFull;
            return parts.with(side, open);
        }

        /// Moves the row's parts to `parts`. partToggle refuses an opening past capacity before any caller gets here.
        pub fn setParts(self: *Self, key: Key, parts: tool_fold.Parts) error{OpenToolsFull}!void {
            var next = self.parts;
            inline for (.{ tool_fold.Side.input, tool_fold.Side.output }) |side| {
                const part: Part = .{ .key = key, .side = side };
                if (next.has(part) != parts.of(side)) next = next.update(.{ .toggle = part }) catch return error.OpenToolsFull;
            }
            self.parts = next;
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
                .opened => try state.setOpen(other, true),
                .folds => try state.toggleGroup(other),
            }
        }
        if (case.has) switch (case.set) {
            .opened => try state.setOpen(key, true),
            .folds => try state.toggleGroup(key),
        };
        if (case.other_has) switch (case.set) {
            .opened => try state.toggleGroup(key),
            .folds => try state.setOpen(key, true),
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
                    try state.setOpen(key, open);
                    try std.testing.expectEqual(open, state.isOpen(key));
                    try state.setOpen(key, open);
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

test "feed tools open a tool row's input and output on their own, and refuse a part past the cap" {
    const key: TestKey = .{ .position = 20 };
    var state: Tools = .{};
    try std.testing.expectEqual(tool_fold.Parts{}, state.partsOf(key));
    const input = try state.partToggle(key, .input);
    try std.testing.expectEqual(tool_fold.Parts{ .input = true }, input);
    try state.setParts(key, input);
    try std.testing.expect(!state.isOpen(key));
    try std.testing.expectEqual(tool_fold.Parts{ .input = true, .output = true }, try state.partToggle(key, .output));
    try std.testing.expectEqual(tool_fold.Parts{}, try state.partToggle(key, .input));
    try std.testing.expectEqual(tool_fold.Parts{}, state.partsOf(.{ .position = 21 }));
    for (1..Tools.OpenParts.capacity) |i| try state.setParts(.{ .position = 100 + i }, .{ .input = true });
    try std.testing.expectError(error.OpenToolsFull, state.partToggle(.{ .position = 99 }, .output));
    try std.testing.expectEqual(tool_fold.Parts{}, try state.partToggle(key, .input));
}

test "feed tools refuse an open committed past the cap after its toggle was allowed, and keep the set unchanged" {
    const Kind = enum { row, part, both_parts };
    const cases = [_]struct { name: []const u8, kind: Kind, first_closes: bool, second_fits: bool }{
        .{ .name = "two rows asked at one free slot", .kind = .row, .first_closes = false, .second_fits = false },
        .{ .name = "a row close then a row open at one free slot", .kind = .row, .first_closes = true, .second_fits = true },
        .{ .name = "two parts asked at one free slot", .kind = .part, .first_closes = false, .second_fits = false },
        .{ .name = "a part close then a part open at one free slot", .kind = .part, .first_closes = true, .second_fits = true },
        .{ .name = "both parts of one row at one free slot open neither", .kind = .both_parts, .first_closes = false, .second_fits = false },
    };
    const a: TestKey = .{ .position = 1 };
    const b: TestKey = .{ .position = 2 };
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        var state: Tools = .{};
        const cap: usize = if (case.kind == .row) Tools.Opened.capacity else Tools.OpenParts.capacity;
        for (0..cap - 1 - @intFromBool(case.first_closes)) |i| switch (case.kind) {
            .row => try state.setOpen(.{ .position = 100 + i }, true),
            .part, .both_parts => try state.setParts(.{ .position = 100 + i }, .{ .input = true }),
        };
        if (case.first_closes) switch (case.kind) {
            .row => try state.setOpen(a, true),
            .part, .both_parts => try state.setParts(a, .{ .input = true }),
        };
        var before: Tools = undefined;
        const committed: error{OpenToolsFull}!void = switch (case.kind) {
            .row => blk: {
                const first = try state.toolToggle(a);
                const second = try state.toolToggle(b);
                try state.setOpen(a, first);
                before = state;
                break :blk state.setOpen(b, second);
            },
            .part => blk: {
                const first = try state.partToggle(a, .input);
                const second = try state.partToggle(b, .input);
                try state.setParts(a, first);
                before = state;
                break :blk state.setParts(b, second);
            },
            .both_parts => blk: {
                before = state;
                break :blk state.setParts(b, .{ .input = true, .output = true });
            },
        };
        if (case.second_fits) {
            try committed;
            try std.testing.expect(state.isOpen(b) or state.partsOf(b).input);
        } else {
            try std.testing.expectError(error.OpenToolsFull, committed);
            try std.testing.expectEqual(before.opened, state.opened);
            try std.testing.expectEqual(before.parts, state.parts);
        }
    }
}
