const std = @import("std");
const keymap = @import("keymap.zig");
const overview_view = @import("overview_view.zig");
const overview_search = @import("overview_search.zig");
const app_input = @import("app_input.zig");
const session_keys = @import("session_keys.zig");
const image_viewer = @import("image_viewer.zig");

/// The TUI's key tables. Pure cores decide from actions; this file alone says which key means what on each screen.
pub const overview: keymap.Keymap(overview_view.Action) = .init(.{
    .escape = .clear,
    .ctrl_c = .exit,
    .ctrl_d = .exit,
    .ctrl_n = .new_session,
    .ctrl_o = null,
    .ctrl_r = null,
    .ctrl_s = .search,
    .ctrl_x = .stop,
    .alt_up = .previous_session,
    .alt_down = .next_session,
    .up = .previous,
    .down = .next,
    .left = null,
    .right = .open_session,
    .tab = null,
    .shift_tab = null,
    .shift_up = .select_previous,
    .shift_down = .select_next,
    .alt_left = .collapse_tree,
    .alt_right = .expand_tree,
    .page_up = null,
    .page_down = null,
    .home = .first,
    .end = .last,
    .ctrl_end = null,
});

pub const search: keymap.Keymap(overview_search.Action) = blk: {
    var map: keymap.Keymap(overview_search.Action) = .{ .meanings = .initFill(null) };
    for ([_]struct { keymap.Key, overview_search.Action }{ .{ .up, .previous }, .{ .down, .next }, .{ .alt_up, .previous }, .{ .alt_down, .next }, .{ .ctrl_r, .refresh } }) |pair| map.meanings.set(pair[0], pair[1]);
    break :blk map;
};

/// Which kind of press search's routing sees in a key.
pub fn searchPress(press: keymap.Press) overview_search.Press {
    return switch (press) {
        .key => |key| switch (key) {
            .escape => .close,
            .alt_up, .alt_down => .step,
            .ctrl_c, .ctrl_s => .app,
            else => .key,
        },
        .edit => |edit| switch (edit) {
            .tab, .newline => .focus,
            else => .key,
        },
        .text => .text,
        .enter, .chord, .control, .none => .key,
    };
}

/// Focus moves: only tab and shift+tab move focus. app_input decides what a move does.
pub const focus: keymap.Keymap(app_input.Intent) = .init(.{
    .escape = null,
    .ctrl_c = null,
    .ctrl_d = null,
    .ctrl_n = null,
    .ctrl_o = null,
    .ctrl_r = null,
    .ctrl_s = null,
    .ctrl_x = null,
    .alt_up = null,
    .alt_down = null,
    .up = null,
    .down = null,
    .left = null,
    .right = null,
    .tab = .next,
    .shift_tab = .previous,
    .shift_up = null,
    .shift_down = null,
    .alt_left = null,
    .alt_right = null,
    .page_up = null,
    .page_down = null,
    .home = null,
    .end = null,
    .ctrl_end = null,
});

/// App keys that work on every screen: quit, escape, and the overview chords.
pub const root: keymap.Keymap(app_input.Intent) = .init(.{
    .escape = .escape,
    .ctrl_c = .exit,
    .ctrl_d = .exit,
    .ctrl_n = null,
    .ctrl_o = null,
    .ctrl_r = null,
    .ctrl_s = .overview,
    .ctrl_x = null,
    .alt_up = .overview,
    .alt_down = .overview,
    .up = null,
    .down = null,
    .left = null,
    .right = null,
    .tab = null,
    .shift_tab = null,
    .shift_up = null,
    .shift_down = null,
    .alt_left = null,
    .alt_right = null,
    .page_up = null,
    .page_down = null,
    .home = null,
    .end = null,
    .ctrl_end = null,
});

/// The conversation's key table: which action each key binds on the chat box.
pub const session: keymap.Keymap(session_keys.Action) = .init(.{
    .escape = .close,
    .ctrl_c = .detach,
    .ctrl_d = .detach,
    .ctrl_n = .new_chat,
    .ctrl_o = .expand,
    .ctrl_r = .recover,
    .ctrl_s = null,
    .ctrl_x = .stop,
    .alt_up = null,
    .alt_down = null,
    .up = .previous,
    .down = .next,
    .left = null,
    .right = null,
    .tab = null,
    .shift_tab = null,
    .shift_up = .scroll_up,
    .shift_down = .scroll_down,
    .alt_left = null,
    .alt_right = null,
    .page_up = .page_up,
    .page_down = .page_down,
    .home = null,
    .end = .latest,
    .ctrl_end = .latest,
});

/// What a named session key means to the chat box's rules; tab and shift-tab are the focus keys.
fn sessionIntent(name: keymap.Key) session_keys.Intent {
    return switch (name) {
        .up => .up,
        .down => .down,
        .left => .left,
        .right => .right,
        .escape => .escape,
        .tab => .next,
        .shift_tab => .previous,
        else => .other,
    };
}

/// The chat box's input for a pressed named key: its intent, and the action the session table binds it to.
pub fn sessionInput(name: keymap.Key) session_keys.Input {
    return .{ .key = .{ .intent = sessionIntent(name) }, .action = session.get(name) };
}

/// The image viewer's key for a press: arrows step, Backspace and Delete remove, Escape closes; null for any other.
pub fn viewerKey(press: keymap.Press) ?image_viewer.Key {
    return switch (press) {
        .key => |key| switch (key) {
            .left => .previous,
            .right => .next,
            .escape => .close,
            else => null,
        },
        .edit => |edit| switch (edit) {
            .delete_previous, .delete_next => .remove,
            else => null,
        },
        .enter, .chord, .control, .text, .none => null,
    };
}

/// What a pressed key means to the app's rules; null when no rule gives it a meaning.
pub fn intentOf(name: ?keymap.Key) ?app_input.Intent {
    const key = name orelse return null;
    return focus.get(key) orelse root.get(key);
}

/// The Keys page heading for a screen's rows.
pub fn screenTitle(screen: keymap.Screen) []const u8 {
    return switch (screen) {
        .connections => "Connections",
        .sign_in => "Sign-in",
        .host_stopped_chat => "Chat with Host stopped",
    };
}

pub const ListError = enum { empty_row, missing_bound_key, unbound_row, duplicate_key };

pub fn listError(maps: anytype) ?ListError {
    return referenceError(&keymap.list, maps);
}

fn referenceError(rows: []const keymap.Reference, maps: anytype) ?ListError {
    var bound: std.enums.EnumSet(keymap.Key) = .empty;
    inline for (maps) |map| {
        for (std.enums.values(keymap.Key)) |key| if (map.get(key) != null) {
            bound.insert(key);
        };
    }
    var shown: std.enums.EnumSet(keymap.Key) = .empty;
    var other_inputs: std.enums.EnumSet(std.meta.Tag(keymap.ReferenceInput)) = .empty;
    for (rows) |row| {
        if (row.keys.len == 0) return .empty_row;
        for (row.keys) |input| switch (input) {
            .key => |key| {
                if (shown.contains(key)) return .duplicate_key;
                if (!bound.contains(key)) return .unbound_row;
                shown.insert(key);
            },
            .enter, .newline, .slash, .paste_image => {
                const tag = std.meta.activeTag(input);
                if (other_inputs.contains(tag)) return .duplicate_key;
                other_inputs.insert(tag);
            },
        };
        for (row.aliases) |key| {
            if (shown.contains(key)) return .duplicate_key;
            if (!bound.contains(key)) return .unbound_row;
            shown.insert(key);
        }
    }
    return if (shown.eql(bound)) null else .missing_bound_key;
}

const bindable: keymap.Keymap(keymap.Key) = blk: {
    var map = keymap.every;
    map.meanings.set(.left, null);
    break :blk map;
};

test "keys list covers both screens without unbound or duplicate keys" {
    try std.testing.expectEqual(@as(?ListError, null), listError(.{ overview, session, focus, root }));
}

test "the conversation binds Ctrl-N to a new chat, Ctrl-X to stop and Esc to close, and leaves Home unbound" {
    try std.testing.expectEqual(@as(?session_keys.Action, .new_chat), session.get(.ctrl_n));
    try std.testing.expectEqual(@as(?session_keys.Action, .stop), session.get(.ctrl_x));
    try std.testing.expectEqual(@as(?session_keys.Action, .close), session.get(.escape));
    try std.testing.expectEqual(@as(?session_keys.Action, null), session.get(.home));
    try std.testing.expectEqual(@as(?session_keys.Action, .latest), session.get(.end));
    try std.testing.expectEqual(@as(?session_keys.Action, .latest), session.get(.ctrl_end));
}

test "the chat box takes Up, Tab and Ctrl-X as intents with their bound actions" {
    try std.testing.expectEqual(session_keys.Input{ .key = .{ .intent = .up }, .action = .previous }, sessionInput(.up));
    try std.testing.expectEqual(session_keys.Input{ .key = .{ .intent = .next }, .action = null }, sessionInput(.tab));
    try std.testing.expectEqual(session_keys.Input{ .key = .{ .intent = .other }, .action = .stop }, sessionInput(.ctrl_x));
}

test "app intents map focus and quit keys to their intents" {
    try std.testing.expectEqual(@as(?app_input.Intent, .next), intentOf(.tab));
    try std.testing.expectEqual(@as(?app_input.Intent, .previous), intentOf(.shift_tab));
    try std.testing.expectEqual(@as(?app_input.Intent, .exit), intentOf(.ctrl_c));
    try std.testing.expectEqual(@as(?app_input.Intent, .exit), intentOf(.ctrl_d));
    try std.testing.expectEqual(@as(?app_input.Intent, .escape), intentOf(.escape));
    try std.testing.expectEqual(@as(?app_input.Intent, .overview), intentOf(.alt_up));
    try std.testing.expectEqual(@as(?app_input.Intent, .overview), intentOf(.alt_down));
    try std.testing.expectEqual(@as(?app_input.Intent, .overview), intentOf(.ctrl_s));
    try std.testing.expectEqual(@as(?app_input.Intent, null), intentOf(.up));
    try std.testing.expectEqual(@as(?app_input.Intent, null), intentOf(.ctrl_x));
    try std.testing.expectEqual(@as(?app_input.Intent, null), intentOf(null));
}

test "keys reference rejects unbound rows and covers every screen key" {
    try std.testing.expectEqual(@as(?ListError, null), listError(.{bindable}));
    var missing = bindable;
    missing.meanings.set(.ctrl_x, null);
    try std.testing.expectEqual(@as(?ListError, .unbound_row), listError(.{missing}));
    try std.testing.expectEqual(@as(?ListError, null), listError(.{ missing, bindable }));
    try std.testing.expectEqual(@as(?ListError, .missing_bound_key), referenceError(keymap.list[0 .. keymap.list.len - 1], .{bindable}));
    const duplicate = keymap.list ++ .{keymap.list[keymap.list.len - 1]};
    try std.testing.expectEqual(@as(?ListError, .duplicate_key), referenceError(&duplicate, .{bindable}));
}

test "keys reference aliases are explicit under their listed rows" {
    for ([_]struct { key: keymap.Key, row: []const u8 }{
        .{ .key = .ctrl_d, .row = "ctrl+c" },
        .{ .key = .page_up, .row = "⇧↑↓" },
        .{ .key = .page_down, .row = "⇧↑↓" },
        .{ .key = .home, .row = "⇧↑↓" },
        .{ .key = .end, .row = "⇧↑↓" },
        .{ .key = .ctrl_end, .row = "⇧↑↓" },
    }) |expected| {
        var found = false;
        for (keymap.list) |row| for (row.aliases) |key| if (key == expected.key) {
            try std.testing.expectEqualStrings(expected.row, row.key);
            found = true;
        };
        try std.testing.expect(found);
    }
    var missing_alias = keymap.list;
    missing_alias[keymap.list.len - 1].aliases = &.{};
    try std.testing.expectEqual(@as(?ListError, .missing_bound_key), referenceError(&missing_alias, .{bindable}));
    var duplicate = keymap.list;
    duplicate[1].aliases = &.{.escape};
    try std.testing.expectEqual(@as(?ListError, .duplicate_key), referenceError(&duplicate, .{bindable}));
    duplicate[1].aliases = &.{ .ctrl_d, .ctrl_d };
    try std.testing.expectEqual(@as(?ListError, .duplicate_key), referenceError(&duplicate, .{bindable}));
    var unbound = bindable;
    unbound.meanings.set(.ctrl_d, null);
    try std.testing.expectEqual(@as(?ListError, .unbound_row), referenceError(&keymap.list, .{unbound}));
}

test "every keys reference row names its input including non-table input" {
    for (keymap.list, 0..) |row, index| {
        try std.testing.expect(row.keys.len > 0);
        var empty = keymap.list;
        empty[index].keys = &.{};
        try std.testing.expectEqual(@as(?ListError, .empty_row), referenceError(&empty, .{bindable}));
    }
    for ([_]struct { key: []const u8, input: keymap.ReferenceInput }{
        .{ .key = "enter", .input = .enter },
        .{ .key = "⇧enter", .input = .newline },
        .{ .key = "ctrl+v", .input = .paste_image },
        .{ .key = "/", .input = .slash },
    }) |expected| {
        const index = for (keymap.list, 0..) |row, at| {
            if (std.mem.eql(u8, expected.key, row.key)) break at;
        } else return error.MissingReferenceRow;
        try std.testing.expectEqual(expected.input, keymap.list[index].keys[0]);
        const duplicate = keymap.list ++ .{keymap.list[index]};
        try std.testing.expectEqual(@as(?ListError, .duplicate_key), referenceError(&duplicate, .{bindable}));
    }
    const option = for (keymap.list) |row| {
        if (std.mem.eql(u8, "alt+←→", row.key)) break row;
    } else return error.MissingReferenceRow;
    try std.testing.expectEqualStrings("fold / expand tree", option.meaning);
    try std.testing.expectEqualSlices(keymap.ReferenceInput, &.{ .{ .key = .alt_left }, .{ .key = .alt_right } }, option.keys);
}

test "the image viewer reads arrows as steps, Backspace and Delete as remove, Escape as close, and nothing else" {
    for ([_]struct { keymap.Press, ?image_viewer.Key }{
        .{ .{ .key = .left }, .previous },
        .{ .{ .key = .right }, .next },
        .{ .{ .key = .escape }, .close },
        .{ .{ .edit = .delete_previous }, .remove },
        .{ .{ .edit = .delete_next }, .remove },
        .{ .{ .key = .up }, null },
        .{ .{ .key = .alt_left }, null },
        .{ .{ .edit = .left }, null },
        .{ .{ .edit = .tab }, null },
        .{ .{ .text = "x" }, null },
        .{ .enter, null },
        .{ .chord, null },
        .{ .control, null },
        .{ .none, null },
    }) |case| try std.testing.expectEqual(case[1], viewerKey(case[0]));
}

test "search reads Esc as close, Option-arrows as steps, Ctrl-C and Ctrl-S as the app's, Tab and newline as focus moves" {
    for ([_]struct { keymap.Press, overview_search.Press }{
        .{ .{ .key = .escape }, .close },
        .{ .{ .key = .alt_up }, .step },
        .{ .{ .key = .alt_down }, .step },
        .{ .{ .key = .ctrl_c }, .app },
        .{ .{ .key = .ctrl_s }, .app },
        .{ .{ .key = .ctrl_x }, .key },
        .{ .{ .key = .up }, .key },
        .{ .{ .edit = .tab }, .focus },
        .{ .{ .edit = .newline }, .focus },
        .{ .{ .edit = .delete_word }, .key },
        .{ .{ .text = "a" }, .text },
        .{ .enter, .key },
        .{ .chord, .key },
    }) |case| try std.testing.expectEqual(case[1], searchPress(case[0]));
}
