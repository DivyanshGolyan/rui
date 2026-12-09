//! What a key press does on the sign-in screen, decided from the press and where the drawn focus sat.
const std = @import("std");
const core = @import("sign_in.zig");

/// A key press as the sign-in screen reads it: which key it is, and the text it types, if any.
pub const Press = struct {
    key: Key,
    text: ?[]const u8 = null,

    pub const Key = enum { quit, escape, tab, shift_tab, enter, backspace, up, down, left, right, copy_code, other };
};

/// Where focus sat on the drawn screen: the field keys edit, the drawn focused action, and the code drawn to copy.
pub const Focus = struct { field: ?core.Field = null, action: ?core.Action = null, copy: ?core.Code = null };

pub const Take = union(enum) {
    none,
    quit,
    activate: core.Action,
    /// Focus moves to the next control (true) or the one before.
    move: bool,
    /// Enter in a field: its editor decides whether the field submits.
    field_enter: core.Field,
    /// Any other key in a field goes to its editor.
    field_key: core.Field,
    /// A key on the callback address edits the address.
    address: Address,

    pub const Address = union(enum) { append: []const u8, erase, confirm };
};

/// Ctrl+C, Escape and Tab act everywhere; then a focused field takes every key, the callback address takes
/// Enter, Backspace and typed text, and elsewhere arrows move, Enter activates and the copy letter copies.
pub fn take(press: Press, focus: Focus) Take {
    switch (press.key) {
        .quit => return .quit,
        .escape => return .{ .activate = .back },
        .tab => return .{ .move = true },
        .shift_tab => return .{ .move = false },
        else => {},
    }
    if (focus.field) |field| return if (press.key == .enter) .{ .field_enter = field } else .{ .field_key = field };
    if (focus.action != null and focus.action.? == .callback) return switch (press.key) {
        .enter => .{ .address = .confirm },
        .backspace => .{ .address = .erase },
        else => if (press.text) |text| .{ .address = .{ .append = text } } else .none,
    };
    return switch (press.key) {
        .up, .left => .{ .move = false },
        .down, .right => .{ .move = true },
        .enter => if (focus.action) |action| .{ .activate = action } else .none,
        .copy_code => if (focus.copy) |code| .{ .activate = .{ .copy = code } } else .none,
        else => .none,
    };
}

test "sign-in keys: global keys first, then the focused field, the callback address, or the page's controls" {
    var code: core.Code = .{};
    try code.set("ABCD-1234");
    const in_field: Focus = .{ .field = .key, .action = .{ .field = .key } };
    const on_callback: Focus = .{ .action = .callback };
    const on_connect: Focus = .{ .action = .connect };
    const with_code: Focus = .{ .action = .{ .open = "https://example.test/device" }, .copy = code };
    const nothing: Focus = .{};
    const Row = struct { press: Press, focus: Focus, want: Take };
    const rows = [_]Row{
        // Ctrl+C, Escape and Tab win over every focus, a field's included.
        .{ .press = .{ .key = .quit }, .focus = in_field, .want = .quit },
        .{ .press = .{ .key = .escape }, .focus = in_field, .want = .{ .activate = .back } },
        .{ .press = .{ .key = .tab }, .focus = on_callback, .want = .{ .move = true } },
        .{ .press = .{ .key = .shift_tab }, .focus = in_field, .want = .{ .move = false } },
        .{ .press = .{ .key = .escape }, .focus = nothing, .want = .{ .activate = .back } },
        // A focused field takes every other key, the copy letter and arrows included.
        .{ .press = .{ .key = .enter }, .focus = in_field, .want = .{ .field_enter = .key } },
        .{ .press = .{ .key = .other, .text = "x" }, .focus = in_field, .want = .{ .field_key = .key } },
        .{ .press = .{ .key = .copy_code, .text = "c" }, .focus = in_field, .want = .{ .field_key = .key } },
        .{ .press = .{ .key = .down }, .focus = in_field, .want = .{ .field_key = .key } },
        // The callback address takes Enter, Backspace and text; other keys do nothing there.
        .{ .press = .{ .key = .enter }, .focus = on_callback, .want = .{ .address = .confirm } },
        .{ .press = .{ .key = .backspace }, .focus = on_callback, .want = .{ .address = .erase } },
        .{ .press = .{ .key = .copy_code, .text = "c" }, .focus = on_callback, .want = .{ .address = .{ .append = "c" } } },
        .{ .press = .{ .key = .down }, .focus = on_callback, .want = .none },
        // Elsewhere arrows move, Enter activates the drawn focused action, and the copy letter copies a drawn code.
        .{ .press = .{ .key = .up }, .focus = on_connect, .want = .{ .move = false } },
        .{ .press = .{ .key = .left }, .focus = on_connect, .want = .{ .move = false } },
        .{ .press = .{ .key = .down }, .focus = on_connect, .want = .{ .move = true } },
        .{ .press = .{ .key = .right }, .focus = nothing, .want = .{ .move = true } },
        .{ .press = .{ .key = .enter }, .focus = on_connect, .want = .{ .activate = .connect } },
        .{ .press = .{ .key = .enter }, .focus = nothing, .want = .none },
        .{ .press = .{ .key = .copy_code, .text = "c" }, .focus = with_code, .want = .{ .activate = .{ .copy = code } } },
        .{ .press = .{ .key = .copy_code, .text = "c" }, .focus = on_connect, .want = .none },
        // Typing where nothing takes text does nothing (the account page, a stale draw).
        .{ .press = .{ .key = .other, .text = "h" }, .focus = nothing, .want = .none },
        .{ .press = .{ .key = .backspace }, .focus = on_connect, .want = .none },
    };
    for (rows) |row| {
        try std.testing.expectEqualDeep(row.want, take(row.press, row.focus));
    }
}
