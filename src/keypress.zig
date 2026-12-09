const std = @import("std");
const vaxis = @import("vaxis");
const keymap = @import("keymap.zig");
const session_keys = @import("session_keys.zig");
const sign_in_keys = @import("sign_in_keys.zig");
const tui_keys = @import("tui_keys.zig");
const Key = keymap.Key;
const Press = keymap.Press;
const Selection = keymap.Selection;
const textScalar = keymap.textScalar;

const chords = std.enums.EnumArray(Key, []const Chord).init(.{
    .escape = &.{ .{ .code = vaxis.Key.escape }, .{ .code = vaxis.Key.escape, .mods = .{ .alt = true } } },
    .ctrl_c = &.{.{ .code = 'c', .mods = .{ .ctrl = true } }},
    .ctrl_d = &.{.{ .code = 'd', .mods = .{ .ctrl = true } }},
    .ctrl_n = &.{.{ .code = 'n', .mods = .{ .ctrl = true } }},
    .ctrl_o = &.{.{ .code = 'o', .mods = .{ .ctrl = true } }},
    .ctrl_r = &.{.{ .code = 'r', .mods = .{ .ctrl = true } }},
    .ctrl_s = &.{.{ .code = 's', .mods = .{ .ctrl = true } }},
    .ctrl_x = &.{.{ .code = 'x', .mods = .{ .ctrl = true } }},
    .alt_up = &.{.{ .code = vaxis.Key.up, .mods = .{ .alt = true } }},
    .alt_down = &.{.{ .code = vaxis.Key.down, .mods = .{ .alt = true } }},
    // Terminals in the alternate screen also deliver mouse wheel and
    // trackpad scrolling as these arrow keys.
    .up = &.{.{ .code = vaxis.Key.up }},
    .down = &.{.{ .code = vaxis.Key.down }},
    .left = &.{.{ .code = vaxis.Key.left }},
    .right = &.{.{ .code = vaxis.Key.right }},
    .shift_up = &.{.{ .code = vaxis.Key.up, .mods = .{ .shift = true } }},
    .shift_down = &.{.{ .code = vaxis.Key.down, .mods = .{ .shift = true } }},
    .alt_left = &.{.{ .code = vaxis.Key.left, .mods = .{ .alt = true } }},
    .alt_right = &.{.{ .code = vaxis.Key.right, .mods = .{ .alt = true } }},
    .page_up = &.{ .{ .code = vaxis.Key.page_up }, .{ .code = vaxis.Key.page_up, .mods = .{ .shift = true } } },
    .page_down = &.{ .{ .code = vaxis.Key.page_down }, .{ .code = vaxis.Key.page_down, .mods = .{ .shift = true } } },
    .home = &.{.{ .code = vaxis.Key.home }},
    .end = &.{.{ .code = vaxis.Key.end }},
    .ctrl_end = &.{.{ .code = vaxis.Key.end, .mods = .{ .ctrl = true } }},
    .tab = &.{.{ .code = vaxis.Key.tab }},
    .shift_tab = &.{.{ .code = vaxis.Key.tab, .mods = .{ .shift = true } }},
});
const Chord = struct { code: u21, mods: vaxis.Key.Modifiers = .{} };

pub fn named(value: vaxis.Key) ?Key {
    for (std.enums.values(Key)) |candidate| {
        for (chords.get(candidate)) |chord| if (value.matchExact(chord.code, chord.mods)) return candidate;
    }
    return null;
}

pub fn isEnter(value: vaxis.Key) bool {
    return value.matchExact(vaxis.Key.enter, .{});
}

fn isDelete(value: vaxis.Key) bool {
    return value.matchExact(vaxis.Key.delete, .{});
}

/// A screen's own letter, as the Keys page lists it: the plain letter with no modifier held.
fn isLetter(value: vaxis.Key, comptime action: keymap.Local) bool {
    return value.matchExact(keymap.letter(action), .{});
}

/// The image paste key: Ctrl-V everywhere, and Cmd-V where the platform has a command key or Alt-V where it does not, for
/// terminals that keep Ctrl-V for their own text paste, as Windows Terminal does. macOS's Option-V types a character.
fn isPasteImage(value: vaxis.Key, command_key: bool) bool {
    return value.matchExact('v', .{ .ctrl = true }) or value.matchExact(0x16, .{}) or
        (command_key and value.matchExact('v', .{ .super = true })) or
        (!command_key and value.matchExact('v', .{ .alt = true }));
}

/// The chat box's input for an event: what the key means, and the action the session table binds it to. `command_key`
/// says whether the platform has a command key for the image paste.
pub fn sessionInput(event: vaxis.vxfw.Event, command_key: bool) session_keys.Input {
    return switch (event) {
        .paste_start => .{ .key = .paste_start },
        .paste_end => .{ .key = .paste_end },
        .key_press => |key| if (isPasteImage(key, command_key)) .{ .key = .paste_image } else if (named(key)) |name| tui_keys.sessionInput(name) else if (isEnter(key)) .{ .key = .enter } else if (isLetter(key, .start_host)) .{ .key = .host_start } else if (key.matchExact(vaxis.Key.backspace, .{})) .{ .key = .backspace } else if (isDelete(key)) .{ .key = .delete } else switch (selectKey(tui_keys.session, key)) {
            .text => .{ .key = .text },
            else => .{ .key = .other },
        },
        else => unreachable,
    };
}

/// A key as the sign-in screen reads it: its copy letter, or a named key from the key table.
pub fn signInPress(value: vaxis.Key) sign_in_keys.Press {
    if (isLetter(value, .copy_code)) return .{ .key = .copy_code, .text = value.text };
    const key: sign_in_keys.Press.Key = switch (classify(value)) {
        .key => |name| switch (name) {
            .ctrl_c => .quit,
            .escape => .escape,
            .shift_tab => .shift_tab,
            .up => .up,
            .down => .down,
            .left => .left,
            .right => .right,
            else => .other,
        },
        .edit => |edit| switch (edit) {
            .tab => .tab,
            .delete_previous => .backspace,
            else => .other,
        },
        .enter => .enter,
        else => .other,
    };
    return .{ .key = key, .text = value.text };
}

pub fn classify(value: vaxis.Key) Press {
    // Every binding matches exact modifiers. Vaxis's looser match accepts a
    // key's associated text or shifted key and drops Shift, so Ctrl-Shift-J
    // with text j would send and Shift-Enter with text CR would too.
    if (value.matchExact(vaxis.Key.tab, .{})) return .{ .edit = .tab };
    if (named(value)) |key_name| return .{ .key = key_name };
    if (isEnter(value)) return .enter;
    // Alt-Enter adds a line in every form: Ghostty and other terminals send
    // Shift-Enter as ESC CR, which decodes exactly as Kitty's Alt-Enter.
    if (value.matchExact(vaxis.Key.enter, .{ .shift = true }) or value.matchExact(vaxis.Key.enter, .{ .alt = true }) or value.matchExact('j', .{ .ctrl = true })) return .{ .edit = .newline };
    if (value.matchExact('b', .{ .ctrl = true })) return .{ .edit = .left };
    if (value.matchExact('f', .{ .ctrl = true })) return .{ .edit = .right };
    if (value.matchExact('a', .{ .ctrl = true })) return .{ .edit = .line_start };
    if (value.matchExact('e', .{ .ctrl = true })) return .{ .edit = .line_end };
    if (value.matchExact(vaxis.Key.delete, .{})) return .{ .edit = .delete_next };
    if (value.matchExact(vaxis.Key.backspace, .{})) return .{ .edit = .delete_previous };
    if (value.matchExact('u', .{ .ctrl = true })) return .{ .edit = .delete_to_line_start };
    if (value.matchExact('k', .{ .ctrl = true })) return .{ .edit = .delete_to_line_end };
    if (value.matchExact('w', .{ .ctrl = true })) return .{ .edit = .delete_word };
    if (value.matchExact(vaxis.Key.backspace, .{ .alt = true }) or value.matchExact(127, .{ .alt = true })) return .{ .edit = .delete_word_part };
    if (value.matchExact('b', .{ .alt = true })) return .{ .edit = .word_left };
    if (value.matchExact('f', .{ .alt = true })) return .{ .edit = .word_right };
    if (value.mods.alt or value.mods.super or value.mods.hyper or value.mods.meta) return .chord;
    const control = value.codepoint < 0x20 and value.codepoint != vaxis.Key.enter and value.codepoint != vaxis.Key.tab and value.codepoint != vaxis.Key.escape;
    if (value.mods.ctrl or control) return .chord;
    if (!textScalar(value.codepoint, false)) return .control;
    if (value.text) |text| return .{ .text = text };
    return .none;
}

pub fn selectEvent(comptime keys: anytype, event: vaxis.vxfw.Event, pasting: bool) Selection(@TypeOf(keys).Action) {
    return switch (event) {
        .paste_start => .text,
        .paste_end => .refused,
        .key_press => |pressed| if (pasting) .text else selectKey(keys, pressed),
        else => .none,
    };
}

pub fn selectKey(comptime keys: anytype, pressed: vaxis.Key) Selection(@TypeOf(keys).Action) {
    return switch (classify(pressed)) {
        .key => |key_name| if (keys.get(key_name)) |action| .{ .action = action } else switch (key_name) {
            .left => .left,
            .right => .right,
            .alt_left, .alt_right => .refused,
            else => .none,
        },
        .enter => .enter,
        .edit => if (pressed.mods.ctrl or pressed.mods.alt or pressed.mods.super or pressed.mods.hyper or pressed.mods.meta) .refused else .none,
        .chord, .control => .refused,
        .text => |text| if (text.len != 0) .text else .none,
        .none => .none,
    };
}

test "a choice takes its arrows and Enter, the screen's keys and typing, and refuses chords" {
    const Name = Key;
    const keys = comptime blk: {
        var map = keymap.every;
        map.meanings.set(.left, null);
        map.meanings.set(.right, null);
        break :blk map;
    };
    const AppEvents = @import("testing/app_events.zig").Events;
    const Case = struct { bytes: []const u8, expected: Selection(Name) };
    for ([_]Case{
        .{ .bytes = "\x1b[D", .expected = .left },
        .{ .bytes = "\x1b[C", .expected = .right },
        .{ .bytes = "\r", .expected = .enter },
        .{ .bytes = "\x1b[A", .expected = .{ .action = .up } },
        .{ .bytes = "\x1b[6~", .expected = .{ .action = .page_down } },
        .{ .bytes = "\x07", .expected = .refused },
        .{ .bytes = "\x12", .expected = .{ .action = .ctrl_r } },
        .{ .bytes = "\x1b[114;5u", .expected = .{ .action = .ctrl_r } },
        .{ .bytes = "\x1b[27;5;114~", .expected = .{ .action = .ctrl_r } },
        .{ .bytes = "a", .expected = .text },
        .{ .bytes = "/", .expected = .text },
        .{ .bytes = "\xc3\xa9", .expected = .text },
        .{ .bytes = "\x1b[200~", .expected = .text },
        .{ .bytes = "\x1ba", .expected = .refused },
        .{ .bytes = "\x1b[97;3u", .expected = .refused },
        .{ .bytes = "\x1b[27;3;97~", .expected = .refused },
        .{ .bytes = "\x1bu", .expected = .refused },
        .{ .bytes = "\x1bs", .expected = .refused },
        .{ .bytes = "\x1c", .expected = .refused },
        .{ .bytes = "\x1b[113;5u", .expected = .refused },
        .{ .bytes = "\x01", .expected = .refused },
        .{ .bytes = "\x1b[1;3D", .expected = .{ .action = .alt_left } },
        .{ .bytes = "\x1b[1;3C", .expected = .{ .action = .alt_right } },
        .{ .bytes = "\x02", .expected = .refused },
        .{ .bytes = "\x06", .expected = .refused },
        .{ .bytes = "\x1b[98;5u", .expected = .refused },
        .{ .bytes = "\x1b[102;5u", .expected = .refused },
        .{ .bytes = "\x1b[27;5;98~", .expected = .refused },
        .{ .bytes = "\x1b[27;5;102~", .expected = .refused },
        .{ .bytes = "\x1b\x7f", .expected = .refused },
        .{ .bytes = "\x7f", .expected = .none },
        .{ .bytes = "\t", .expected = .none },
    }) |case| {
        errdefer std.debug.print("bytes={any}\n", .{case.bytes});
        var events: AppEvents = .init(case.bytes);
        var last: Selection(Name) = .none;
        while (events.next()) |event| {
            const selection = selectEvent(keys, event, events.pasting);
            if (selection != .none) last = selection;
        }
        try std.testing.expectEqual(case.expected, last);
    }
    try std.testing.expectEqual(Selection(Name){ .action = .right }, selectKey(keymap.every, .{ .codepoint = vaxis.Key.right }));
    try std.testing.expectEqual(Selection(Name){ .action = .left }, selectKey(keymap.every, .{ .codepoint = vaxis.Key.left }));
}

test "Option session navigation decodes exact Alt arrows without losing modifiers" {
    const Events = @import("testing/app_events.zig").Events;
    for ([_]struct { bytes: []const u8, name: []const u8 }{
        .{ .bytes = "\x1b[1;3A", .name = "alt_up" },
        .{ .bytes = "\x1b[1;3B", .name = "alt_down" },
        .{ .bytes = "\x1b[1;3:1A", .name = "alt_up" },
        .{ .bytes = "\x1b[1;3:1B", .name = "alt_down" },
    }) |case| {
        var events: Events = .init(case.bytes);
        const event = events.next().?;
        try std.testing.expect(event == .key_press);
        const name = named(event.key_press);
        try std.testing.expect(name != null);
        try std.testing.expectEqualStrings(case.name, @tagName(name.?));
        try std.testing.expect(events.next() == null);
    }
}

test "Option question is no longer a key and reaches no action" {
    const Events = @import("testing/app_events.zig").Events;
    for ([_][]const u8{ "\x1b?", "\x1b[63;3u", "\x1b[27;3;63~", "\x1b[47;4u" }) |bytes| {
        var events: Events = .init(bytes);
        const event = events.next().?;
        try std.testing.expect(event == .key_press);
        try std.testing.expect(named(event.key_press) == null);
        try std.testing.expect(classify(event.key_press) == .chord);
        try std.testing.expect(events.next() == null);
    }
}

test "Option session navigation rejects additional chord modifiers" {
    for ([_]u21{ vaxis.Key.up, vaxis.Key.down }) |code| {
        for ([_]vaxis.Key.Modifiers{
            .{ .alt = true, .shift = true },
            .{ .alt = true, .ctrl = true },
            .{ .alt = true, .super = true },
            .{ .alt = true, .meta = true },
            .{ .alt = true, .hyper = true },
        }) |mods| {
            const key: vaxis.Key = .{ .codepoint = code, .mods = mods };
            try std.testing.expect(named(key) == null);
            try std.testing.expect(classify(key) == .chord);
        }
    }
}

test "Delete is read exactly and keeps its forward edit in the draft" {
    const delete: vaxis.Key = .{ .codepoint = vaxis.Key.delete };
    try std.testing.expect(isDelete(delete));
    try std.testing.expectEqual(Press{ .edit = .delete_next }, classify(delete));
    try std.testing.expect(!isDelete(.{ .codepoint = vaxis.Key.delete, .mods = .{ .shift = true } }));
    try std.testing.expect(!isDelete(.{ .codepoint = vaxis.Key.backspace }));
}

test "Tab names are central while the draft retains its Tab edit" {
    const tab: vaxis.Key = .{ .codepoint = vaxis.Key.tab };
    const previous: vaxis.Key = .{ .codepoint = vaxis.Key.tab, .mods = .{ .shift = true } };
    try std.testing.expectEqual(Key.tab, named(tab).?);
    try std.testing.expectEqual(Key.shift_tab, named(previous).?);
    try std.testing.expectEqual(Press{ .edit = .tab }, classify(tab));
    try std.testing.expect(named(.{ .codepoint = vaxis.Key.tab, .mods = .{ .ctrl = true } }) == null);
}

test "every encoding a terminal sends for a chat key reads as that one key, and Shift or a release never does" {
    const Events = @import("testing/app_events.zig").Events;
    // null: the bytes make no key press at all (a Kitty release event).
    const Case = struct { bytes: []const u8, press: ?Press };
    const ctrl_d: Press = .{ .key = .ctrl_d };
    const ctrl_r: Press = .{ .key = .ctrl_r };
    const end: Press = .{ .key = .end };
    const ctrl_end: Press = .{ .key = .ctrl_end };
    const tab: Press = .{ .edit = .tab };
    const shift_tab: Press = .{ .key = .shift_tab };
    const newline: Press = .{ .edit = .newline };
    const question: Press = .{ .text = "?" };
    for ([_]Case{
        .{ .bytes = "\x04", .press = ctrl_d },
        .{ .bytes = "\x1b[100;5u", .press = ctrl_d },
        .{ .bytes = "\x1b[100;5;100u", .press = ctrl_d },
        .{ .bytes = "\x1b[27;5;100~", .press = ctrl_d },
        .{ .bytes = "\x12", .press = ctrl_r },
        .{ .bytes = "\x1b[114;5u", .press = ctrl_r },
        .{ .bytes = "\x1b[114;69u", .press = ctrl_r },
        .{ .bytes = "\x1b[27;5;114~", .press = ctrl_r },
        .{ .bytes = "\x1b[114;6;114u", .press = .chord },
        .{ .bytes = "\x1b[114:114;6u", .press = .chord },
        .{ .bytes = "\x1b[F", .press = end },
        .{ .bytes = "\x1bOF", .press = end },
        .{ .bytes = "\x1b[4~", .press = end },
        .{ .bytes = "\x1b[1;5F", .press = ctrl_end },
        .{ .bytes = "\x1b[4;5~", .press = ctrl_end },
        .{ .bytes = "\t", .press = tab },
        .{ .bytes = "\x1b[9u", .press = tab },
        .{ .bytes = "\x1b[9;1u", .press = tab },
        .{ .bytes = "\x1b[9;1:1u", .press = tab },
        .{ .bytes = "\x1b[9;1:2u", .press = tab },
        .{ .bytes = "\x1b[27;1;9~", .press = tab },
        .{ .bytes = "\x1b[Z", .press = shift_tab },
        .{ .bytes = "\x1b[9;2u", .press = shift_tab },
        .{ .bytes = "\x1b[27;2;9~", .press = shift_tab },
        .{ .bytes = "\x1b[9;1:3u", .press = null },
        .{ .bytes = "\n", .press = newline },
        .{ .bytes = "\x1b[13;2u", .press = newline },
        .{ .bytes = "\x1b\r", .press = newline },
        .{ .bytes = "\x1b[13;3u", .press = newline },
        .{ .bytes = "\x1b[27;3;13~", .press = newline },
        .{ .bytes = "\x1bj", .press = .chord },
        .{ .bytes = "\x1b[106;3u", .press = .chord },
        .{ .bytes = "\x1b[27;3;106~", .press = .chord },
        .{ .bytes = "?", .press = question },
        .{ .bytes = "\x1b[47;2;63u", .press = question },
        .{ .bytes = "\x1b[63;2;63u", .press = question },
    }) |case| {
        errdefer std.debug.print("bytes={any}\n", .{case.bytes});
        var events: Events = .init(case.bytes);
        const event = events.next().?;
        try std.testing.expect(events.next() == null);
        const expected = case.press orelse {
            try std.testing.expect(event == .key_release);
            continue;
        };
        try std.testing.expect(event == .key_press);
        const actual = classify(event.key_press);
        if (expected == .text) {
            try std.testing.expect(actual == .text);
            try std.testing.expectEqualStrings(expected.text, actual.text);
        } else try std.testing.expectEqual(expected, actual);
    }
}

test "the Host start letter and the image paste key match their own chord alone, on either platform" {
    try std.testing.expect(isLetter(.{ .codepoint = keymap.letter(.start_host) }, .start_host));
    try std.testing.expect(!isLetter(.{ .codepoint = keymap.letter(.start_host), .mods = .{ .ctrl = true } }, .start_host));
    try std.testing.expect(!isLetter(.{ .codepoint = 'R' }, .start_host));
    try std.testing.expect(!isLetter(.{ .codepoint = keymap.letter(.copy_code) }, .start_host));
    const Case = struct { key: vaxis.Key, command_key: bool, pastes: bool };
    for ([_]Case{
        .{ .key = .{ .codepoint = 'v', .mods = .{ .ctrl = true } }, .command_key = true, .pastes = true },
        .{ .key = .{ .codepoint = 'v', .mods = .{ .ctrl = true } }, .command_key = false, .pastes = true },
        .{ .key = .{ .codepoint = 0x16 }, .command_key = true, .pastes = true },
        .{ .key = .{ .codepoint = 'v', .mods = .{ .super = true } }, .command_key = true, .pastes = true },
        .{ .key = .{ .codepoint = 'v', .mods = .{ .super = true } }, .command_key = false, .pastes = false },
        .{ .key = .{ .codepoint = 'v', .mods = .{ .alt = true } }, .command_key = false, .pastes = true },
        .{ .key = .{ .codepoint = 'v', .mods = .{ .alt = true } }, .command_key = true, .pastes = false },
        .{ .key = .{ .codepoint = 'v', .mods = .{ .ctrl = true, .shift = true } }, .command_key = false, .pastes = false },
        .{ .key = .{ .codepoint = 'v', .mods = .{ .alt = true, .shift = true } }, .command_key = false, .pastes = false },
        .{ .key = .{ .codepoint = 'v', .text = "v" }, .command_key = false, .pastes = false },
    }) |case| {
        errdefer std.debug.print("key={any} command_key={}\n", .{ case.key, case.command_key });
        try std.testing.expectEqual(case.pastes, isPasteImage(case.key, case.command_key));
    }
}

test "the sign-in screen reads its keys from the key table and its copy letter" {
    const Row = struct { key: vaxis.Key, want: sign_in_keys.Press.Key };
    const rows = [_]Row{
        .{ .key = .{ .codepoint = 'c', .mods = .{ .ctrl = true } }, .want = .quit },
        .{ .key = .{ .codepoint = vaxis.Key.escape }, .want = .escape },
        .{ .key = .{ .codepoint = vaxis.Key.tab }, .want = .tab },
        .{ .key = .{ .codepoint = vaxis.Key.tab, .mods = .{ .shift = true } }, .want = .shift_tab },
        .{ .key = .{ .codepoint = vaxis.Key.enter }, .want = .enter },
        .{ .key = .{ .codepoint = vaxis.Key.backspace }, .want = .backspace },
        .{ .key = .{ .codepoint = vaxis.Key.up }, .want = .up },
        .{ .key = .{ .codepoint = vaxis.Key.right }, .want = .right },
        .{ .key = .{ .codepoint = keymap.letter(.copy_code), .text = "c" }, .want = .copy_code },
        .{ .key = .{ .codepoint = 'x', .text = "x" }, .want = .other },
        .{ .key = .{ .codepoint = vaxis.Key.enter, .mods = .{ .shift = true } }, .want = .other },
    };
    for (rows) |row| try std.testing.expectEqual(row.want, signInPress(row.key).key);
}
