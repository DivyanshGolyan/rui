const std = @import("std");
const unicode = @import("terminal_unicode");

pub const Key = enum {
    escape,
    ctrl_c,
    ctrl_d,
    ctrl_n,
    ctrl_o,
    ctrl_r,
    ctrl_s,
    ctrl_x,
    alt_up,
    alt_down,
    up,
    down,
    left,
    right,
    tab,
    shift_tab,
    shift_up,
    shift_down,
    alt_left,
    alt_right,
    page_up,
    page_down,
    home,
    end,
    ctrl_end,
};

pub fn Keymap(comptime A: type) type {
    return struct {
        pub const Action = A;
        meanings: std.enums.EnumArray(Key, ?A),

        pub fn init(meanings: std.enums.EnumFieldStruct(Key, ?A, null)) @This() {
            return .{ .meanings = .init(meanings) };
        }

        pub fn get(self: @This(), key: Key) ?A {
            return self.meanings.get(key);
        }
    };
}

pub fn Selection(comptime A: type) type {
    return union(enum) { none, action: A, left, right, enter, text, refused };
}

pub const Refusal = enum {
    invalid,
    overflow,
    paste_overflow,
    edit_rejected,
    unbound,

    pub fn endsLine(self: Refusal) bool {
        return self == .invalid or self == .overflow;
    }
};

pub fn Outcome(comptime A: type) type {
    return union(enum) {
        none,
        append,
        redraw,
        submit,
        refused: Refusal,
        action: A,

        pub fn endsLine(self: @This()) bool {
            return switch (self) {
                .submit => true,
                .refused => |why| why.endsLine(),
                else => false,
            };
        }
    };
}

pub fn textScalar(point: u21, multiline: bool) bool {
    return !((point < 32 and !(point == '\t' or (multiline and point == '\n'))) or
        (point >= 0x7f and point < 0xa0) or
        (point <= 0x10ffff and unicode.generalCategory(point) == .other_format and point != 0x200d));
}

pub const Edit = enum { tab, newline, left, right, line_start, line_end, delete_next, delete_previous, delete_to_line_start, delete_to_line_end, delete_word, delete_word_part, word_left, word_right };

pub const Press = union(enum) {
    key: Key,
    enter,
    edit: Edit,
    chord,
    control,
    text: []const u8,
    none,
};

test "text excludes controls and format characters but keeps the joiner, and a key code past Unicode" {
    for ([_]u21{ 0x00ad, 0x200b, 0x2060, 0xfeff, 0x0600, 0x01, 0x85 }) |point| try std.testing.expect(!textScalar(point, true));
    for ([_]u21{ 0x200d, '\t', 'a', 0x00e9, 0x1f9d1, 0x10ffff + 2 }) |point| try std.testing.expect(textScalar(point, false));
    try std.testing.expect(textScalar('\n', true));
    try std.testing.expect(!textScalar('\n', false));
}

pub const every: Keymap(Key) = blk: {
    var map: Keymap(Key) = .{ .meanings = .initFill(null) };
    for (std.enums.values(Key)) |key| map.meanings.set(key, key);
    break :blk map;
};

pub const ReferenceInput = union(enum) {
    key: Key,
    enter,
    newline,
    slash,
    paste_image,
};

pub const Reference = struct {
    key: []const u8,
    meaning: []const u8,
    keys: []const ReferenceInput = &.{},
    aliases: []const Key = &.{},
};

pub const list = [_]Reference{
    .{ .key = "enter", .meaning = "open / send", .keys = &.{.enter} },
    .{ .key = "esc", .meaning = "back", .keys = &.{.{ .key = .escape }} },
    .{ .key = "⇧enter", .meaning = "new line", .keys = &.{.newline} },
    .{ .key = "tab", .meaning = "next focus", .keys = &.{.{ .key = .tab }} },
    .{ .key = "⇧tab", .meaning = "previous focus", .keys = &.{.{ .key = .shift_tab }} },
    .{ .key = "ctrl+x", .meaning = "stop", .keys = &.{.{ .key = .ctrl_x }} },
    .{ .key = "↑↓", .meaning = "scroll · earlier message (empty box)", .keys = &.{ .{ .key = .up }, .{ .key = .down } }, .aliases = &.{ .shift_up, .shift_down, .page_up, .page_down, .home, .end, .ctrl_end } },
    .{ .key = "←→", .meaning = "open chat · info actions", .keys = &.{.{ .key = .right }} },
    .{ .key = "alt+←→", .meaning = "fold / expand tree", .keys = &.{ .{ .key = .alt_left }, .{ .key = .alt_right } } },
    .{ .key = "ctrl+o", .meaning = "tool output", .keys = &.{.{ .key = .ctrl_o }} },
    .{ .key = "ctrl+n", .meaning = "new chat", .keys = &.{.{ .key = .ctrl_n }} },
    .{ .key = "ctrl+r", .meaning = "retry", .keys = &.{.{ .key = .ctrl_r }} },
    .{ .key = "ctrl+s", .meaning = "search chats", .keys = &.{.{ .key = .ctrl_s }} },
    .{ .key = "ctrl+v", .meaning = "paste image", .keys = &.{.paste_image} },
    .{ .key = "/", .meaning = "skills", .keys = &.{.slash} },
    .{ .key = "alt+↑↓", .meaning = "switch chat", .keys = &.{ .{ .key = .alt_up }, .{ .key = .alt_down } } },
    .{ .key = "ctrl+c", .meaning = "leave", .keys = &.{.{ .key = .ctrl_c }}, .aliases = &.{.ctrl_d} },
};

/// A letter that acts on one screen only. Each row is the one owner of its letter: the screen reads the letter with
/// `letter`, and the Keys page lists the row under the screen's title, so the page and the screen cannot disagree.
pub const Screen = enum { connections, sign_in, host_stopped_chat };

pub const Local = enum { check, up, down, restart, add, edit, remove, copy_code, start_host };

pub const LocalRow = struct { screen: Screen, action: Local, letter: u21, meaning: []const u8 };

pub const screen_rows = [_]LocalRow{
    .{ .screen = .connections, .action = .check, .letter = 'c', .meaning = "check" },
    .{ .screen = .connections, .action = .up, .letter = 'u', .meaning = "up" },
    .{ .screen = .connections, .action = .down, .letter = 'd', .meaning = "down" },
    .{ .screen = .connections, .action = .restart, .letter = 'r', .meaning = "restart" },
    .{ .screen = .connections, .action = .add, .letter = 'a', .meaning = "add" },
    .{ .screen = .connections, .action = .edit, .letter = 'e', .meaning = "edit" },
    .{ .screen = .connections, .action = .remove, .letter = 'x', .meaning = "remove" },
    .{ .screen = .sign_in, .action = .copy_code, .letter = 'c', .meaning = "copy code" },
    .{ .screen = .host_stopped_chat, .action = .start_host, .letter = 'r', .meaning = "start Host" },
};

/// The letter a screen reads for `action`, as a comptime-known codepoint.
pub fn letter(comptime action: Local) u21 {
    inline for (screen_rows) |row| if (row.action == action) return row.letter;
    @compileError("no screen key for " ++ @tagName(action));
}

/// The Keys page heading for a screen's rows.
pub fn screenTitle(screen: Screen) []const u8 {
    return switch (screen) {
        .connections => "Connections",
        .sign_in => "Sign-in",
        .host_stopped_chat => "Chat with Host stopped",
    };
}

pub const retry_hint = hint("ctrl+r", "retries");

fn hint(comptime key: []const u8, comptime does: []const u8) []const u8 {
    for (list) |row| if (std.mem.eql(u8, row.key, key)) return key ++ " " ++ does;
    @compileError("no key " ++ key);
}

pub const ListError = enum { empty_row, missing_bound_key, unbound_row, duplicate_key };

pub fn listError(maps: anytype) ?ListError {
    return referenceError(&list, maps);
}

fn referenceError(rows: []const Reference, maps: anytype) ?ListError {
    var bound: std.enums.EnumSet(Key) = .empty;
    inline for (maps) |map| {
        for (std.enums.values(Key)) |key| if (map.get(key) != null) {
            bound.insert(key);
        };
    }
    var shown: std.enums.EnumSet(Key) = .empty;
    var other_inputs: std.enums.EnumSet(std.meta.Tag(ReferenceInput)) = .empty;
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

const bindable: Keymap(Key) = blk: {
    var map = every;
    map.meanings.set(.left, null);
    break :blk map;
};

test "keys reference rejects unbound rows and covers every screen key" {
    try std.testing.expectEqual(@as(?ListError, null), listError(.{bindable}));
    var missing = bindable;
    missing.meanings.set(.ctrl_x, null);
    try std.testing.expectEqual(@as(?ListError, .unbound_row), listError(.{missing}));
    try std.testing.expectEqual(@as(?ListError, null), listError(.{ missing, bindable }));
    try std.testing.expectEqual(@as(?ListError, .missing_bound_key), referenceError(list[0 .. list.len - 1], .{bindable}));
    const duplicate = list ++ .{list[list.len - 1]};
    try std.testing.expectEqual(@as(?ListError, .duplicate_key), referenceError(&duplicate, .{bindable}));
}

test "keys reference gives Enter both its list and chat meanings" {
    try std.testing.expectEqualStrings("enter", list[0].key);
    try std.testing.expectEqualStrings("open / send", list[0].meaning);
}

test "keys reference aliases are explicit under their listed rows" {
    for ([_]struct { key: Key, row: []const u8 }{
        .{ .key = .ctrl_d, .row = "ctrl+c" },
        .{ .key = .shift_up, .row = "↑↓" },
        .{ .key = .shift_down, .row = "↑↓" },
        .{ .key = .page_up, .row = "↑↓" },
        .{ .key = .page_down, .row = "↑↓" },
        .{ .key = .home, .row = "↑↓" },
        .{ .key = .end, .row = "↑↓" },
        .{ .key = .ctrl_end, .row = "↑↓" },
    }) |expected| {
        var found = false;
        for (list) |row| for (row.aliases) |key| if (key == expected.key) {
            try std.testing.expectEqualStrings(expected.row, row.key);
            found = true;
        };
        try std.testing.expect(found);
    }
    var missing_alias = list;
    missing_alias[list.len - 1].aliases = &.{};
    try std.testing.expectEqual(@as(?ListError, .missing_bound_key), referenceError(&missing_alias, .{bindable}));
    var duplicate = list;
    duplicate[1].aliases = &.{.escape};
    try std.testing.expectEqual(@as(?ListError, .duplicate_key), referenceError(&duplicate, .{bindable}));
    duplicate[1].aliases = &.{ .ctrl_d, .ctrl_d };
    try std.testing.expectEqual(@as(?ListError, .duplicate_key), referenceError(&duplicate, .{bindable}));
    var unbound = bindable;
    unbound.meanings.set(.ctrl_d, null);
    try std.testing.expectEqual(@as(?ListError, .unbound_row), referenceError(&list, .{unbound}));
}

test "every keys reference row names its input including non-table input" {
    for (list, 0..) |row, index| {
        try std.testing.expect(row.keys.len > 0);
        var empty = list;
        empty[index].keys = &.{};
        try std.testing.expectEqual(@as(?ListError, .empty_row), referenceError(&empty, .{bindable}));
    }
    for ([_]struct { key: []const u8, input: ReferenceInput }{
        .{ .key = "enter", .input = .enter },
        .{ .key = "⇧enter", .input = .newline },
        .{ .key = "ctrl+v", .input = .paste_image },
        .{ .key = "/", .input = .slash },
    }) |expected| {
        const index = for (list, 0..) |row, at| {
            if (std.mem.eql(u8, expected.key, row.key)) break at;
        } else return error.MissingReferenceRow;
        try std.testing.expectEqual(expected.input, list[index].keys[0]);
        const duplicate = list ++ .{list[index]};
        try std.testing.expectEqual(@as(?ListError, .duplicate_key), referenceError(&duplicate, .{bindable}));
    }
    const option = for (list) |row| {
        if (std.mem.eql(u8, "alt+←→", row.key)) break row;
    } else return error.MissingReferenceRow;
    try std.testing.expectEqualStrings("fold / expand tree", option.meaning);
    try std.testing.expectEqualSlices(ReferenceInput, &.{ .{ .key = .alt_left }, .{ .key = .alt_right } }, option.keys);
}

test "the retry hint names the listed retry key and what it does" {
    try std.testing.expectEqualStrings("ctrl+r retries", retry_hint);
    for (list) |row| if (std.mem.eql(u8, row.key, "ctrl+r")) return try std.testing.expectEqualStrings("retry", row.meaning);
    return error.RetryKeyNotListed;
}

test "each screen key names one action, and a screen's letters are distinct" {
    for (std.enums.values(Local)) |action| {
        var count: usize = 0;
        for (screen_rows) |row| count += @intFromBool(row.action == action);
        try std.testing.expectEqual(@as(usize, 1), count);
    }
    for (screen_rows, 0..) |row, index| for (screen_rows[index + 1 ..]) |other| {
        if (row.screen == other.screen) try std.testing.expect(row.letter != other.letter);
    };
    try std.testing.expectEqual(@as(u21, 'c'), letter(.check));
    try std.testing.expectEqual(@as(u21, 'c'), letter(.copy_code));
    try std.testing.expectEqual(@as(u21, 'r'), letter(.start_host));
}
