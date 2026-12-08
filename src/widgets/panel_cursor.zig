//! Which row of a panel the person is on, and the value list they opened under a field with the
//! row they are on inside it. The panel draws from this and finds rows under the pointer; every
//! move, open, pick and close is decided here.
//!
//! `shape` arguments describe the panel's rows: `fields()` (rows that can open a list), `count()`
//! (fields then actions) and `selectable(at)`.

const std = @import("std");

/// `List` is what an open value list shows, which the panel's parent passes down.
pub fn State(comptime List: type) type {
    return struct {
        const Self = @This();

        pub const Open = struct { field: usize, list: List, count: usize, selected: usize };
        /// What Enter or a click does: nothing, pick a value from the open list, or activate a row.
        pub const Activation = union(enum) { none, pick: struct { field: usize, value: usize }, activate: usize };

        selected: usize = 0,
        choice: ?Open = null,

        /// The panel's rows changed: the cursor stays on a row, and a list under a field that went closes.
        pub fn fit(self: *Self, shape: anytype) void {
            self.selected = @min(self.selected, shape.count() -| 1);
            if (self.choice) |choice| if (choice.field >= shape.fields()) {
                self.choice = null;
            };
        }

        /// The panel's parent puts the cursor on `index` before its rows are known; `fit` keeps it in range.
        pub fn place(self: *Self, index: usize) void {
            self.choice = null;
            self.selected = index;
        }

        pub fn select(self: *Self, shape: anytype, index: usize) void {
            if (shape.selectable(index)) self.selected = index;
        }

        /// Opens `list` (with `count` values, the cursor on `at`) under the row the cursor is on, when
        /// that row is a selectable field and the list has values.
        pub fn open(self: *Self, shape: anytype, list: List, count: usize, at: usize) void {
            if (self.selected >= shape.fields() or !shape.selectable(self.selected) or count == 0) return;
            self.choice = .{ .field = self.selected, .list = list, .count = count, .selected = @min(at, count - 1) };
        }

        /// Puts the open list's cursor on value `index`.
        pub fn point(self: *Self, index: usize) void {
            if (self.choice) |*choice| if (index < choice.count) {
                choice.selected = index;
            };
        }

        pub fn close(self: *Self) void {
            self.choice = null;
        }

        /// Up or down: inside an open list, or to the next selectable row. `only` pins a panel that
        /// stands for one field.
        pub fn move(self: *Self, shape: anytype, down: bool, only: ?usize) void {
            if (self.choice) |*choice| {
                if (down) choice.selected = @min(choice.selected + 1, choice.count - 1) else choice.selected -|= 1;
                return;
            }
            if (only) |field| {
                self.selected = field;
                return;
            }
            const count = shape.count();
            if (count == 0) return;
            var at = @min(self.selected, count - 1);
            while (if (down) at + 1 < count else at > 0) {
                at = if (down) at + 1 else at - 1;
                if (shape.selectable(at)) {
                    self.selected = at;
                    return;
                }
            }
        }

        /// Enter: picks the open list's value (closing it), or activates the row the cursor (or `only`) is on.
        pub fn activate(self: *Self, shape: anytype, only: ?usize) Activation {
            if (self.choice) |choice| {
                self.choice = null;
                return .{ .pick = .{ .field = choice.field, .value = choice.selected } };
            }
            const at = only orelse self.selected;
            if (!shape.selectable(at)) return .none;
            self.selected = at;
            return .{ .activate = at };
        }

        /// A press on a row (`in_list` when it is a value of the open list) moves there and activates it.
        pub fn press(self: *Self, shape: anytype, index: usize, in_list: bool, only: ?usize) Activation {
            if (in_list) {
                if (self.choice == null) return .none;
                self.point(index);
            } else {
                self.close();
                self.selected = index;
            }
            return self.activate(shape, only);
        }

        /// The row Tab moves from: the open list's cursor, or the panel's.
        pub fn current(self: *const Self) usize {
            return if (self.choice) |choice| choice.selected else self.selected;
        }

        /// Tab landed on `index`, inside the open list when there is one.
        pub fn land(self: *Self, index: usize) void {
            if (self.choice) |*choice| choice.selected = index else self.selected = index;
        }
    };
}

const TestShape = struct {
    rows: []const bool,
    field_count: usize,

    fn count(self: TestShape) usize {
        return self.rows.len;
    }
    fn fields(self: TestShape) usize {
        return self.field_count;
    }
    fn selectable(self: TestShape, at: usize) bool {
        return at < self.rows.len and self.rows[at];
    }
};
const Cursor = State(u8);
/// Fields 0..3 with field 1 not selectable, then actions 4 and 5.
const rows: TestShape = .{ .rows = &.{ true, false, true, true, true, true }, .field_count = 4 };

test "panel cursor moves over selectable rows, inside an open list, and pinned to one field" {
    const Step = union(enum) { down, up, down_only: usize, open: struct { count: usize, at: usize }, select: usize };
    const cases = [_]struct { name: []const u8, start: usize, steps: []const Step, selected: usize, list: ?usize }{
        .{ .name = "down skips a row that cannot be chosen", .start = 0, .steps = &.{.down}, .selected = 2, .list = null },
        .{ .name = "up skips it too", .start = 2, .steps = &.{.up}, .selected = 0, .list = null },
        .{ .name = "down stops at the last row", .start = 5, .steps = &.{.down}, .selected = 5, .list = null },
        .{ .name = "up stops at the first row", .start = 0, .steps = &.{.up}, .selected = 0, .list = null },
        .{ .name = "a pinned panel stays on its field", .start = 0, .steps = &.{.{ .down_only = 3 }}, .selected = 3, .list = null },
        .{ .name = "select ignores a row that cannot be chosen", .start = 0, .steps = &.{.{ .select = 1 }}, .selected = 0, .list = null },
        .{ .name = "select moves to one that can", .start = 0, .steps = &.{.{ .select = 4 }}, .selected = 4, .list = null },
        .{ .name = "an open list moves inside itself", .start = 2, .steps = &.{ .{ .open = .{ .count = 3, .at = 0 } }, .down, .down, .down }, .selected = 2, .list = 2 },
        .{ .name = "an open list stops at its top", .start = 2, .steps = &.{ .{ .open = .{ .count = 3, .at = 1 } }, .up, .up }, .selected = 2, .list = 0 },
        .{ .name = "a pinned panel moves inside its open list", .start = 2, .steps = &.{ .{ .open = .{ .count = 3, .at = 0 } }, .{ .down_only = 2 } }, .selected = 2, .list = 1 },
        .{ .name = "a list opens at the row in force, kept inside the list", .start = 3, .steps = &.{.{ .open = .{ .count = 2, .at = 9 } }}, .selected = 3, .list = 1 },
        .{ .name = "no list opens on an action", .start = 4, .steps = &.{.{ .open = .{ .count = 2, .at = 0 } }}, .selected = 4, .list = null },
        .{ .name = "no list opens empty", .start = 2, .steps = &.{.{ .open = .{ .count = 0, .at = 0 } }}, .selected = 2, .list = null },
    };
    for (cases) |case| {
        var cursor: Cursor = .{ .selected = case.start };
        for (case.steps) |step| switch (step) {
            .down => cursor.move(rows, true, null),
            .up => cursor.move(rows, false, null),
            .down_only => |field| cursor.move(rows, true, field),
            .open => |open| cursor.open(rows, 7, open.count, open.at),
            .select => |at| cursor.select(rows, at),
        };
        try std.testing.expectEqual(case.selected, cursor.selected);
        try std.testing.expectEqual(case.list, if (cursor.choice) |choice| choice.selected else null);
    }
}

test "panel cursor: Enter and presses pick from the open list or activate a row" {
    var cursor: Cursor = .{ .selected = 2 };
    try std.testing.expectEqual(Cursor.Activation{ .activate = 2 }, cursor.activate(rows, null));
    try std.testing.expectEqual(Cursor.Activation.none, cursor.activate(rows, 1));
    try std.testing.expectEqual(Cursor.Activation{ .activate = 3 }, cursor.activate(rows, 3));
    try std.testing.expectEqual(@as(usize, 3), cursor.selected);

    cursor.open(rows, 7, 4, 1);
    try std.testing.expectEqual(@as(usize, 1), cursor.current());
    try std.testing.expectEqual(Cursor.Activation{ .pick = .{ .field = 3, .value = 1 } }, cursor.activate(rows, null));
    try std.testing.expect(cursor.choice == null);

    try std.testing.expectEqual(Cursor.Activation.none, cursor.press(rows, 2, true, null));
    cursor.open(rows, 7, 4, 0);
    try std.testing.expectEqual(Cursor.Activation{ .pick = .{ .field = 3, .value = 2 } }, cursor.press(rows, 2, true, null));
    cursor.open(rows, 7, 4, 0);
    try std.testing.expectEqual(Cursor.Activation{ .activate = 5 }, cursor.press(rows, 5, false, null));
    try std.testing.expect(cursor.choice == null);

    cursor.point(9);
    cursor.land(0);
    try std.testing.expectEqual(@as(usize, 0), cursor.current());
    cursor.open(rows, 7, 4, 0);
    cursor.point(3);
    cursor.point(9);
    cursor.land(2);
    try std.testing.expect(cursor.selected == 0 and cursor.choice.?.selected == 2 and cursor.current() == 2);
    cursor.close();
    try std.testing.expect(cursor.choice == null);
}

test "panel cursor fits rows that changed" {
    var cursor: Cursor = .{};
    cursor.open(rows, 7, 2, 0);
    cursor.place(5);
    try std.testing.expect(cursor.selected == 5 and cursor.choice == null);
    cursor.select(rows, 3);
    cursor.open(rows, 7, 2, 0);
    cursor.fit(TestShape{ .rows = &.{ true, true }, .field_count = 2 });
    try std.testing.expect(cursor.selected == 1 and cursor.choice == null);
    cursor.open(TestShape{ .rows = &.{ true, true }, .field_count = 2 }, 7, 2, 0);
    cursor.fit(TestShape{ .rows = &.{ true, true, true }, .field_count = 2 });
    try std.testing.expect(cursor.selected == 1 and cursor.choice != null);
    cursor.fit(TestShape{ .rows = &.{}, .field_count = 0 });
    try std.testing.expect(cursor.selected == 0 and cursor.choice == null);
}
