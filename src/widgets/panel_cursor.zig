const std = @import("std");
const disclosure = @import("disclosure.zig");

pub fn State(comptime List: type) type {
    return struct {
        const Self = @This();

        pub const Open = struct {
            field: usize,
            list: List,
            selected: usize,

            fn contains(self: Open, index: usize) bool {
                return index < self.list.labels.len;
            }
        };
        pub const Hit = union(enum) { row: usize, choice: usize };
        pub const Activation = union(enum) { none, pick: struct { field: usize, value: usize }, activate: usize };

        selected: usize = 0,
        choice: ?Open = null,

        fn eligible(shape: anytype, field: usize) bool {
            return field < shape.fields() and shape.selectable(field);
        }

        pub fn fit(self: *Self, shape: anytype) void {
            self.selected = @min(self.selected, shape.count() -| 1);
            self.fitChoice(shape);
        }

        pub fn fitChoice(self: *Self, shape: anytype) void {
            if (self.choice) |choice| if (!eligible(shape, choice.field)) self.close();
        }

        pub fn place(self: *Self, index: usize) void {
            self.choice = null;
            self.selected = index;
        }

        pub fn select(self: *Self, shape: anytype, index: usize) void {
            if (shape.selectable(index)) self.selected = index;
        }

        pub fn open(self: *Self, shape: anytype, list: List, at: usize) void {
            if (!eligible(shape, self.selected) or list.labels.len == 0) return;
            self.choice = .{ .field = self.selected, .list = list, .selected = @min(at, list.labels.len - 1) };
        }

        pub fn point(self: *Self, index: usize) void {
            if (self.choice) |*choice| if (choice.contains(index)) {
                choice.selected = index;
            };
        }

        pub fn close(self: *Self) void {
            self.choice = null;
        }

        pub fn move(self: *Self, shape: anytype, down: bool, only: ?usize) void {
            if (self.choice) |choice| {
                self.point(if (down) choice.selected + 1 else choice.selected -| 1);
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

        fn pick(self: *Self, shape: anytype, value: usize) Activation {
            const choice = self.choice orelse return .none;
            if (!choice.contains(value)) return .none;
            self.close();
            if (!eligible(shape, choice.field)) return .none;
            return .{ .pick = .{ .field = choice.field, .value = value } };
        }

        pub fn activate(self: *Self, shape: anytype, only: ?usize) Activation {
            if (self.choice) |choice| return self.pick(shape, choice.selected);
            const at = only orelse self.selected;
            if (!shape.selectable(at)) return .none;
            self.selected = at;
            return .{ .activate = at };
        }

        pub fn press(self: *Self, shape: anytype, hit: Hit, only: ?usize) Activation {
            const index = switch (hit) {
                .choice => |value| return self.pick(shape, value),
                .row => |row| row,
            };
            const shown: ?usize = if (only == null) if (self.choice) |choice| choice.field else null else null;
            self.place(index);
            if (disclosure.press(usize, shown, index) == .close) return .none;
            return self.activate(shape, only);
        }

        pub fn current(self: *const Self) usize {
            return if (self.choice) |choice| choice.selected else self.selected;
        }

        pub fn land(self: *Self, index: usize) void {
            if (self.choice != null) self.point(index) else self.selected = index;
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
const Cursor = State(struct { labels: []const u8 });
const rows: TestShape = .{ .rows = &.{ true, false, true, true, true, true }, .field_count = 4 };

test "panel cursor moves over selectable rows, inside an open list, and pinned to one field" {
    const Step = union(enum) { down, up, down_only: usize, open: struct { labels: []const u8, at: usize }, select: usize };
    const cases = [_]struct { name: []const u8, start: usize, steps: []const Step, selected: usize, list: ?usize }{
        .{ .name = "down skips a row that cannot be chosen", .start = 0, .steps = &.{.down}, .selected = 2, .list = null },
        .{ .name = "up skips it too", .start = 2, .steps = &.{.up}, .selected = 0, .list = null },
        .{ .name = "down stops at the last row", .start = 5, .steps = &.{.down}, .selected = 5, .list = null },
        .{ .name = "up stops at the first row", .start = 0, .steps = &.{.up}, .selected = 0, .list = null },
        .{ .name = "a pinned panel stays on its field", .start = 0, .steps = &.{.{ .down_only = 3 }}, .selected = 3, .list = null },
        .{ .name = "select ignores a row that cannot be chosen", .start = 0, .steps = &.{.{ .select = 1 }}, .selected = 0, .list = null },
        .{ .name = "select moves to one that can", .start = 0, .steps = &.{.{ .select = 4 }}, .selected = 4, .list = null },
        .{ .name = "an open list moves inside itself", .start = 2, .steps = &.{ .{ .open = .{ .labels = "abc", .at = 0 } }, .down, .down, .down }, .selected = 2, .list = 2 },
        .{ .name = "an open list stops at its top", .start = 2, .steps = &.{ .{ .open = .{ .labels = "abc", .at = 1 } }, .up, .up }, .selected = 2, .list = 0 },
        .{ .name = "a pinned panel moves inside its open list", .start = 2, .steps = &.{ .{ .open = .{ .labels = "abc", .at = 0 } }, .{ .down_only = 2 } }, .selected = 2, .list = 1 },
        .{ .name = "a list opens at the row in force, kept inside the list", .start = 3, .steps = &.{.{ .open = .{ .labels = "ab", .at = 9 } }}, .selected = 3, .list = 1 },
        .{ .name = "a singleton stays on its only label", .start = 2, .steps = &.{ .{ .open = .{ .labels = "a", .at = 9 } }, .down, .up }, .selected = 2, .list = 0 },
        .{ .name = "no list opens on an action", .start = 4, .steps = &.{.{ .open = .{ .labels = "ab", .at = 0 } }}, .selected = 4, .list = null },
        .{ .name = "no list opens empty", .start = 2, .steps = &.{.{ .open = .{ .labels = "", .at = 0 } }}, .selected = 2, .list = null },
    };
    for (cases) |case| {
        var cursor: Cursor = .{ .selected = case.start };
        for (case.steps) |step| switch (step) {
            .down => cursor.move(rows, true, null),
            .up => cursor.move(rows, false, null),
            .down_only => |field| cursor.move(rows, true, field),
            .open => |open| cursor.open(rows, .{ .labels = open.labels }, open.at),
            .select => |at| cursor.select(rows, at),
        };
        try std.testing.expectEqual(case.selected, cursor.selected);
        try std.testing.expectEqual(case.list, if (cursor.choice) |choice| choice.selected else null);
    }
}

test "panel cursor: Enter and presses pick from the open list, activate a row, and a press on the open list's own row closes it" {
    var cursor: Cursor = .{ .selected = 2 };
    try std.testing.expectEqual(Cursor.Activation{ .activate = 2 }, cursor.activate(rows, null));
    try std.testing.expectEqual(Cursor.Activation.none, cursor.activate(rows, 1));
    try std.testing.expectEqual(Cursor.Activation{ .activate = 3 }, cursor.activate(rows, 3));
    try std.testing.expectEqual(@as(usize, 3), cursor.selected);

    cursor.open(rows, .{ .labels = "abcd" }, 1);
    try std.testing.expectEqual(@as(usize, 1), cursor.current());
    try std.testing.expectEqual(Cursor.Activation{ .pick = .{ .field = 3, .value = 1 } }, cursor.activate(rows, null));
    try std.testing.expect(cursor.choice == null);

    try std.testing.expectEqual(Cursor.Activation.none, cursor.press(rows, .{ .choice = 2 }, null));
    cursor.open(rows, .{ .labels = "abcd" }, 0);
    try std.testing.expectEqual(Cursor.Activation{ .pick = .{ .field = 3, .value = 2 } }, cursor.press(rows, .{ .choice = 2 }, null));
    cursor.open(rows, .{ .labels = "abcd" }, 0);
    try std.testing.expectEqual(Cursor.Activation{ .activate = 5 }, cursor.press(rows, .{ .row = 5 }, null));
    try std.testing.expect(cursor.choice == null);
    cursor.select(rows, 3);
    cursor.open(rows, .{ .labels = "abcd" }, 0);
    try std.testing.expectEqual(Cursor.Activation.none, cursor.press(rows, .{ .row = 3 }, null));
    try std.testing.expect(cursor.choice == null and cursor.selected == 3);
    try std.testing.expectEqual(Cursor.Activation{ .activate = 3 }, cursor.press(rows, .{ .row = 3 }, null));
    cursor.open(rows, .{ .labels = "abcd" }, 0);
    try std.testing.expectEqual(Cursor.Activation{ .activate = 3 }, cursor.press(rows, .{ .row = 3 }, 3));

    cursor.point(9);
    cursor.land(0);
    try std.testing.expectEqual(@as(usize, 0), cursor.current());
    cursor.open(rows, .{ .labels = "abcd" }, 0);
    cursor.point(3);
    cursor.point(9);
    cursor.land(2);
    try std.testing.expect(cursor.selected == 0 and cursor.choice.?.selected == 2 and cursor.current() == 2);
    cursor.close();
    try std.testing.expect(cursor.choice == null);
}

test "panel cursor picks only an eligible field and a label inside its list" {
    var cursor: Cursor = .{};
    cursor.open(rows, .{ .labels = "ab" }, 1);
    try std.testing.expectEqual(Cursor.Activation.none, cursor.press(rows, .{ .choice = 2 }, null));
    cursor.land(2);
    try std.testing.expectEqual(@as(usize, 1), cursor.current());
    const disabled = TestShape{ .rows = &.{false}, .field_count = 1 };
    try std.testing.expectEqual(Cursor.Activation.none, cursor.activate(disabled, null));
    try std.testing.expect(cursor.choice == null);
}

test "panel cursor fits rows that changed" {
    var cursor: Cursor = .{};
    cursor.open(rows, .{ .labels = "ab" }, 0);
    cursor.place(5);
    try std.testing.expect(cursor.selected == 5 and cursor.choice == null);
    cursor.select(rows, 3);
    cursor.open(rows, .{ .labels = "ab" }, 0);
    cursor.fit(TestShape{ .rows = &.{ true, true }, .field_count = 2 });
    try std.testing.expect(cursor.selected == 1 and cursor.choice == null);
    cursor.open(TestShape{ .rows = &.{ true, true }, .field_count = 2 }, .{ .labels = "ab" }, 0);
    cursor.fit(TestShape{ .rows = &.{ true, true, true }, .field_count = 2 });
    try std.testing.expect(cursor.selected == 1 and cursor.choice != null);
    cursor.fit(TestShape{ .rows = &.{}, .field_count = 0 });
    try std.testing.expect(cursor.selected == 0 and cursor.choice == null);
}
