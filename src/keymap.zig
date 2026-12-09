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

    /// Whether the person hears about it. A key with no meaning here, such as a system shortcut with Cmd that the
    /// terminal passes through, typed nothing and changed nothing, so it is ignored rather than reported as failed typing.
    pub fn told(self: Refusal) bool {
        return self != .unbound;
    }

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
    .{ .key = "⇧tab", .meaning = "previous focus · chat items", .keys = &.{.{ .key = .shift_tab }} },
    .{ .key = "ctrl+x", .meaning = "stop", .keys = &.{.{ .key = .ctrl_x }} },
    .{ .key = "↑↓", .meaning = "earlier/later message", .keys = &.{ .{ .key = .up }, .{ .key = .down } } },
    .{ .key = "⇧↑↓", .meaning = "scroll", .keys = &.{ .{ .key = .shift_up }, .{ .key = .shift_down } }, .aliases = &.{ .page_up, .page_down, .home, .end, .ctrl_end } },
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

pub const retry_hint = hint("ctrl+r", "retries");

fn hint(comptime key: []const u8, comptime does: []const u8) []const u8 {
    for (list) |row| if (std.mem.eql(u8, row.key, key)) return key ++ " " ++ does;
    @compileError("no key " ++ key);
}

test "keys reference gives Enter both its list and chat meanings" {
    try std.testing.expectEqualStrings("enter", list[0].key);
    try std.testing.expectEqualStrings("open / send", list[0].meaning);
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
