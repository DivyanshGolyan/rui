const std = @import("std");
const Bounded = @import("bounded.zig").Bounded;
const first_line = @import("first_line.zig");
const tool_presentation = @import("tool_presentation.zig");

pub const max_rows = 16;

pub const Row = struct {
    action: u64,
    words: Bounded(tool_presentation.max_description_bytes),
    line: Bounded(first_line.max_line_bytes),
    since: u64,
};

pub const Rows = struct {
    rows: [max_rows]Row = undefined,
    actions: [max_rows]u64 = undefined,
    len: usize = 0,

    pub fn add(self: *Rows, row: Row) void {
        if (self.len == max_rows) return;
        self.rows[self.len] = row;
        self.actions[self.len] = row.action;
        self.len += 1;
    }

    pub fn shown(self: *const Rows) []const Row {
        return self.rows[0..self.len];
    }

    pub fn listed(self: *const Rows) []const u64 {
        return self.actions[0..self.len];
    }
};

pub const State = struct {
    open: bool = false,
    highlight: ?u64 = null,
    at: usize = 0,

    pub fn shown(self: State) bool {
        return self.open;
    }
};

pub const Event = union(enum) {
    open,
    close,
    up,
    down,
    stop,
    stop_row: u64,
    rows,
};

pub const Effect = union(enum) {
    none,
    take_keys,
    restore_draft,
    stop: u64,
};

pub fn update(state: *State, rows: []const u64, offered: []const u64, event: Event) Effect {
    const listed = rows[0..@min(rows.len, max_rows)];
    switch (event) {
        .open => {
            if (state.open or listed.len == 0) return .none;
            state.open = true;
            state.at = 0;
            state.highlight = listed[0];
            return .take_keys;
        },
        .close => return close(state),
        .up, .down => {
            if (!state.open) return .none;
            const at = indexOf(listed, state.highlight) orelse @min(state.at, listed.len - 1);
            state.at = if (event == .up) at -| 1 else @min(at + 1, listed.len - 1);
            state.highlight = listed[state.at];
            return .none;
        },
        .stop => {
            if (!state.open) return .none;
            return stop(listed, offered, state.highlight orelse return .none);
        },
        .stop_row => |action| {
            if (!state.open) return .none;
            return stop(listed, offered, action);
        },
        .rows => {
            if (!state.open) return .none;
            if (listed.len == 0) return close(state);
            if (indexOf(listed, state.highlight)) |at| {
                state.at = at;
            } else {
                state.at = @min(state.at, listed.len - 1);
                state.highlight = listed[state.at];
            }
            return .none;
        },
    }
}

pub const Key = enum { up, down, enter, escape, tab, other };

pub fn press(state: *State, rows: []const u64, offered: []const u64, key: Key) ?Effect {
    if (!state.open or key == .tab) return null;
    return update(state, rows, offered, switch (key) {
        .up => .up,
        .down => .down,
        .enter => .stop,
        .escape => .close,
        .tab, .other => return .none,
    });
}

fn close(state: *State) Effect {
    if (!state.open) return .none;
    state.open = false;
    state.highlight = null;
    state.at = 0;
    return .restore_draft;
}

fn stop(listed: []const u64, offered: []const u64, action: u64) Effect {
    if (indexOf(listed, action) == null or indexOf(offered, action) == null) return .none;
    return .{ .stop = action };
}

fn indexOf(listed: []const u64, action: ?u64) ?usize {
    return std.mem.indexOfScalar(u64, listed, action orelse return null);
}

test "background list event table: opening, moving, stopping and closing over closed, open and empty lists" {
    const three = [_]u64{ 7, 9, 12 };
    const Case = struct { open: bool, highlight: ?u64 = null, rows: []const u64, event: Event, effect: Effect, after_open: bool, after_highlight: ?u64 };
    const cases = [_]Case{
        .{ .open = false, .rows = &three, .event = .open, .effect = .take_keys, .after_open = true, .after_highlight = 7 },
        .{ .open = false, .rows = &.{}, .event = .open, .effect = .none, .after_open = false, .after_highlight = null },
        .{ .open = true, .highlight = 9, .rows = &three, .event = .open, .effect = .none, .after_open = true, .after_highlight = 9 },
        .{ .open = true, .highlight = 9, .rows = &three, .event = .close, .effect = .restore_draft, .after_open = false, .after_highlight = null },
        .{ .open = false, .rows = &three, .event = .close, .effect = .none, .after_open = false, .after_highlight = null },
        .{ .open = true, .highlight = 7, .rows = &three, .event = .down, .effect = .none, .after_open = true, .after_highlight = 9 },
        .{ .open = true, .highlight = 12, .rows = &three, .event = .down, .effect = .none, .after_open = true, .after_highlight = 12 },
        .{ .open = true, .highlight = 9, .rows = &three, .event = .up, .effect = .none, .after_open = true, .after_highlight = 7 },
        .{ .open = true, .highlight = 7, .rows = &three, .event = .up, .effect = .none, .after_open = true, .after_highlight = 7 },
        .{ .open = false, .rows = &three, .event = .down, .effect = .none, .after_open = false, .after_highlight = null },
        .{ .open = true, .highlight = 9, .rows = &three, .event = .stop, .effect = .{ .stop = 9 }, .after_open = true, .after_highlight = 9 },
        .{ .open = true, .highlight = 9, .rows = &three, .event = .{ .stop_row = 12 }, .effect = .{ .stop = 12 }, .after_open = true, .after_highlight = 9 },
        .{ .open = true, .highlight = 9, .rows = &three, .event = .{ .stop_row = 40 }, .effect = .none, .after_open = true, .after_highlight = 9 },
        .{ .open = false, .rows = &three, .event = .stop, .effect = .none, .after_open = false, .after_highlight = null },
        .{ .open = true, .highlight = 9, .rows = &.{}, .event = .rows, .effect = .restore_draft, .after_open = false, .after_highlight = null },
        .{ .open = true, .highlight = 9, .rows = &.{ 7, 12 }, .event = .rows, .effect = .none, .after_open = true, .after_highlight = 12 },
        .{ .open = true, .highlight = 12, .rows = &.{7}, .event = .rows, .effect = .none, .after_open = true, .after_highlight = 7 },
        .{ .open = true, .highlight = 9, .rows = &.{ 3, 7, 9, 12 }, .event = .rows, .effect = .none, .after_open = true, .after_highlight = 9 },
    };
    for (cases, 0..) |case, index| {
        errdefer std.debug.print("case {d}\n", .{index});
        var state: State = .{ .open = case.open, .highlight = case.highlight };
        if (case.highlight) |action| state.at = indexOf(&three, action).?;
        try std.testing.expectEqualDeep(case.effect, update(&state, case.rows, &three, case.event));
        try std.testing.expectEqual(case.after_open, state.open);
        try std.testing.expectEqual(case.after_highlight, state.highlight);
    }
}

test "background list keys: the list takes every key but Tab while open, and none while closed" {
    const rows = [_]u64{ 7, 9 };
    var state: State = .{};
    for (std.enums.values(Key)) |key| try std.testing.expectEqual(@as(?Effect, null), press(&state, &rows, &rows, key));
    _ = update(&state, &rows, &rows, .open);
    try std.testing.expectEqual(@as(?Effect, null), press(&state, &rows, &rows, .tab));
    try std.testing.expectEqualDeep(@as(?Effect, .none), press(&state, &rows, &rows, .other));
    try std.testing.expectEqualDeep(@as(?Effect, .none), press(&state, &rows, &rows, .down));
    try std.testing.expectEqualDeep(@as(?Effect, .{ .stop = 9 }), press(&state, &rows, &rows, .enter));
    try std.testing.expectEqualDeep(@as(?Effect, .none), press(&state, &rows, &rows, .up));
    try std.testing.expectEqualDeep(@as(?Effect, .restore_draft), press(&state, &rows, &rows, .escape));
    try std.testing.expect(!state.open);
}

test "background list keeps at most max_rows rows and never stops one past them" {
    var rows: [max_rows + 3]u64 = undefined;
    for (&rows, 0..) |*row, index| row.* = index + 1;
    var state: State = .{};
    _ = update(&state, &rows, &rows, .open);
    for (0..max_rows + 5) |_| _ = update(&state, &rows, &rows, .down);
    try std.testing.expectEqual(@as(?u64, max_rows), state.highlight);
    try std.testing.expectEqualDeep(Effect.none, update(&state, &rows, &rows, .{ .stop_row = max_rows + 1 }));
    try std.testing.expectEqualDeep(Effect{ .stop = max_rows }, update(&state, &rows, &rows, .{ .stop_row = max_rows }));
}

test "background rows keep the first max_rows tools in order" {
    var rows: Rows = .{};
    for (0..max_rows + 2) |index| rows.add(.{ .action = 100 + index, .words = try .from("Run parser tests"), .line = .{}, .since = 1000 + index });
    try std.testing.expectEqual(@as(usize, max_rows), rows.shown().len);
    try std.testing.expectEqualSlices(u64, &.{ 100, 101, 102 }, rows.listed()[0..3]);
    try std.testing.expectEqual(@as(u64, 100 + max_rows - 1), rows.listed()[max_rows - 1]);
    try std.testing.expectEqual(@as(u64, 1001), rows.shown()[1].since);
}

test "background list admits clicks and Enter only for actions both listed and offered in the last frame" {
    const rows = [_]u64{ 7, 9 };
    var state: State = .{};
    _ = update(&state, &rows, &.{}, .open);
    for ([_][]const u64{ &.{}, &.{9}, &.{40} }) |offers| {
        try std.testing.expectEqualDeep(@as(?Effect, .none), press(&state, &rows, offers, .enter));
        try std.testing.expectEqualDeep(Effect.none, update(&state, &rows, offers, .{ .stop_row = 7 }));
    }
    try std.testing.expectEqualDeep(Effect.none, update(&state, &rows, &.{40}, .{ .stop_row = 40 }));
    try std.testing.expectEqualDeep(@as(?Effect, .{ .stop = 7 }), press(&state, &rows, &.{7}, .enter));
    try std.testing.expectEqualDeep(Effect{ .stop = 9 }, update(&state, &rows, &.{9}, .{ .stop_row = 9 }));
}
