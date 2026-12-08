//! What the chat info panel has decided about its rows: the note each row shows, which row is
//! saving, and the setting the user opened on its own. The panel widget sends what happened and
//! runs the returned effect; it keeps no copy of these.
const std = @import("std");
const Focus = @import("chat_info_focus.zig").Focus;
const Original = @import("configure_outcome.zig").Original;
const SaveState = @import("chat_info_save.zig").SaveState;

pub const row_count = @backingInt(Focus.copy) + 1;
pub const not_confirmed = " · not confirmed · /requests";

pub const Standalone = struct { row: usize, unconfirmed: bool = false };

pub const State = struct {
    /// Fixed text shown after a row's value, such as " · couldn't save".
    notes: [row_count]?[]const u8 = @splat(null),
    /// The Configure each row's not-confirmed note waits on.
    unconfirmed: [row_count]?Original = @splat(null),
    saving: ?usize = null,
    standalone: ?Standalone = null,
};

pub const Event = union(enum) {
    /// The user opened one setting on its own. Ignored while a row saves.
    opened: usize,
    /// The setting opened on its own closed; not-confirmed notes go with it.
    closed,
    /// A row's choice opened or its edit began: its note and Configure clear.
    cleared: usize,
    noted: struct { row: usize, note: ?[]const u8 },
    /// A save, archive or copy for the row went out.
    started: usize,
    settled: struct { state: SaveState, read_failed: bool, key: ?Original },
    /// The Host answered a Configure: rows waiting on it clear.
    resolved: Original,
};

pub const Effect = enum { none, cancel_edit, open };

pub fn step(state: *State, event: Event) Effect {
    switch (event) {
        .opened => |row| {
            if (state.saving != null) return .none;
            close(state);
            state.standalone = .{ .row = row };
            return .open;
        },
        .closed => {
            close(state);
            return .cancel_edit;
        },
        .cleared => |row| {
            state.notes[row] = null;
            state.unconfirmed[row] = null;
            settle(state, row, false);
        },
        .noted => |noted| {
            state.notes[noted.row] = noted.note;
            settle(state, noted.row, false);
        },
        .started => |row| state.saving = row,
        .settled => |settled| {
            const row = state.saving orelse return .none;
            if (settled.state == .idle or settled.state == .pending) return .none;
            state.saving = null;
            const failed = settled.state == .failed or settled.state == .unconfirmed or settled.read_failed;
            const effect: Effect = if (failed) .none else .cancel_edit;
            if (failed) settle(state, row, settled.state == .unconfirmed) else close(state);
            if (settled.state == .unconfirmed) state.unconfirmed[row] = settled.key;
            state.notes[row] = if (settled.state == .unconfirmed) not_confirmed else if (settled.state == .failed) switch (row) {
                @backingInt(Focus.archive) => " · couldn't archive",
                @backingInt(Focus.copy) => " · couldn't copy",
                else => " · couldn't save",
            } else if (settled.read_failed) " · couldn't read chat" else null;
            return effect;
        },
        .resolved => |original| for (&state.unconfirmed, &state.notes) |*key, *note| {
            if (key.*) |value| if (std.mem.eql(u8, &value.key, &original.key) and value.store.eql(original.store.slice())) {
                key.* = null;
                note.* = null;
            };
        },
    }
    return .none;
}

pub fn note(state: State, row: usize) ?[]const u8 {
    return state.notes[row];
}

/// The text after a row's value: its note, or " · saving" while it saves.
pub fn tail(state: State, row: usize) ?[]const u8 {
    return state.notes[row] orelse if (state.saving == row) " · saving" else null;
}

/// The setting opened on its own waits on a save, so its choice stays hidden.
pub fn pending(state: State) bool {
    return state.standalone != null and state.saving != null;
}

pub fn standaloneUnconfirmed(state: State) bool {
    return if (state.standalone) |shown| shown.unconfirmed and state.saving == null else false;
}

/// The setting opened on its own shows whether its last save is unconfirmed.
fn settle(state: *State, row: usize, unconfirmed: bool) void {
    if (state.saving == null) if (state.standalone) |*shown| if (shown.row == row) {
        shown.unconfirmed = unconfirmed;
    };
}

fn close(state: *State) void {
    state.standalone = null;
    for (&state.unconfirmed, &state.notes) |*key, *note| if (key.* != null) {
        key.* = null;
        note.* = null;
    };
}

test "chat info rows answer every save outcome for a panel row and the setting opened on its own" {
    const effort = @backingInt(Focus.effort);
    const archive = @backingInt(Focus.archive);
    const key: Original = .{ .key = "01234567-89ab-4cde-8012-0123456789ab".*, .store = try .from("/store") };
    const Case = struct { row: usize, standalone: bool, state: SaveState, read_failed: bool, note: ?[]const u8, open: bool, effect: Effect };
    const cases = [_]Case{
        .{ .row = effort, .standalone = true, .state = .idle, .read_failed = false, .note = null, .open = false, .effect = .none },
        .{ .row = effort, .standalone = true, .state = .pending, .read_failed = false, .note = null, .open = false, .effect = .none },
        .{ .row = effort, .standalone = true, .state = .saved, .read_failed = false, .note = null, .open = false, .effect = .cancel_edit },
        .{ .row = effort, .standalone = true, .state = .saved, .read_failed = true, .note = " · couldn't read chat", .open = true, .effect = .none },
        .{ .row = effort, .standalone = true, .state = .failed, .read_failed = false, .note = " · couldn't save", .open = true, .effect = .none },
        .{ .row = effort, .standalone = true, .state = .unconfirmed, .read_failed = false, .note = not_confirmed, .open = true, .effect = .none },
        .{ .row = effort, .standalone = false, .state = .unconfirmed, .read_failed = true, .note = not_confirmed, .open = false, .effect = .none },
        .{ .row = archive, .standalone = false, .state = .failed, .read_failed = false, .note = " · couldn't archive", .open = false, .effect = .none },
        .{ .row = archive + 1, .standalone = false, .state = .failed, .read_failed = false, .note = " · couldn't copy", .open = false, .effect = .none },
    };
    for (cases) |case| {
        errdefer std.debug.print("row={d} standalone={} state={s} read_failed={}\n", .{ case.row, case.standalone, @tagName(case.state), case.read_failed });
        var state: State = .{};
        if (case.standalone) try std.testing.expectEqual(Effect.open, step(&state, .{ .opened = case.row }));
        _ = step(&state, .{ .noted = .{ .row = case.row, .note = " · old" } });
        _ = step(&state, .{ .cleared = case.row });
        try std.testing.expectEqual(@as(?[]const u8, null), state.notes[case.row]);
        _ = step(&state, .{ .started = case.row });
        try std.testing.expectEqual(case.standalone, pending(state));
        try std.testing.expectEqual(Effect.none, step(&state, .{ .opened = effort }));
        const settled = case.state != .idle and case.state != .pending;
        try std.testing.expectEqual(case.effect, step(&state, .{ .settled = .{ .state = case.state, .read_failed = case.read_failed, .key = key } }));
        try std.testing.expectEqual(!settled, state.saving != null);
        try std.testing.expectEqual(case.open or (case.standalone and !settled), state.standalone != null);
        if (settled) try std.testing.expectEqual(case.note, state.notes[case.row]);
        try std.testing.expectEqual(case.state == .unconfirmed, state.unconfirmed[case.row] != null);
        try std.testing.expectEqual(case.standalone and case.state == .unconfirmed, standaloneUnconfirmed(state));
    }
}

test "chat info rows clear not-confirmed notes for the answered Configure or when the setting closes" {
    const store = try @import("bounded.zig").Bounded(@import("store_path.zig").max_bytes).from("/store-a");
    const a: Original = .{ .key = "01234567-89ab-4cde-8012-0123456789ab".*, .store = store };
    const b: Original = .{ .key = "01234567-89ab-4cde-8012-0123456789ac".*, .store = store };
    const other: Original = .{ .key = a.key, .store = try .from("/store-b") };
    var state: State = .{};
    for ([_]Original{ a, b, other }, 0..) |original, row| {
        state.unconfirmed[row] = original;
        state.notes[row] = not_confirmed;
    }
    state.notes[3] = " · couldn't save";
    try std.testing.expectEqual(Effect.none, step(&state, .{ .resolved = a }));
    try std.testing.expect(state.notes[0] == null and state.unconfirmed[0] == null);
    try std.testing.expect(state.notes[1] != null and state.notes[2] != null);
    try std.testing.expectEqual(Effect.open, step(&state, .{ .opened = 0 }));
    try std.testing.expect(state.notes[1] == null and state.notes[2] == null and state.unconfirmed[2] == null);
    try std.testing.expectEqualStrings(" · couldn't save", state.notes[3].?);
    state.standalone.?.unconfirmed = true;
    _ = step(&state, .{ .noted = .{ .row = 4, .note = " · models unavailable" } });
    try std.testing.expect(standaloneUnconfirmed(state));
    _ = step(&state, .{ .noted = .{ .row = 0, .note = null } });
    try std.testing.expect(!standaloneUnconfirmed(state));
    try std.testing.expectEqual(Effect.cancel_edit, step(&state, .closed));
    try std.testing.expect(state.standalone == null);
}
