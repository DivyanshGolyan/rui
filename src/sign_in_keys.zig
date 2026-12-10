const std = @import("std");
const core = @import("sign_in.zig");

pub const Press = struct {
    key: Key,
    text: ?[]const u8 = null,

    pub const Key = enum { quit, escape, tab, shift_tab, enter, backspace, up, down, left, right, copy_code, other };
};

pub const Focus = struct { field: ?core.Field = null, action: ?core.Action = null, copy: ?core.Code = null, done: bool = false };

pub const Take = union(enum) {
    none,
    quit,
    activate: core.Action,
    move: bool,
    field_enter: core.Field,
    field_key: core.Field,
    address: Address,

    pub const Address = union(enum) { append: []const u8, erase, confirm };
};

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
        .enter => if (focus.action) |action| .{ .activate = action } else if (focus.done) .{ .activate = .back } else .none,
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
    const done: Focus = .{ .done = true };
    const Row = struct { press: Press, focus: Focus, want: Take };
    const rows = [_]Row{
        .{ .press = .{ .key = .quit }, .focus = in_field, .want = .quit },
        .{ .press = .{ .key = .escape }, .focus = in_field, .want = .{ .activate = .back } },
        .{ .press = .{ .key = .tab }, .focus = on_callback, .want = .{ .move = true } },
        .{ .press = .{ .key = .shift_tab }, .focus = in_field, .want = .{ .move = false } },
        .{ .press = .{ .key = .escape }, .focus = nothing, .want = .{ .activate = .back } },
        .{ .press = .{ .key = .enter }, .focus = done, .want = .{ .activate = .back } },
        .{ .press = .{ .key = .enter }, .focus = in_field, .want = .{ .field_enter = .key } },
        .{ .press = .{ .key = .other, .text = "x" }, .focus = in_field, .want = .{ .field_key = .key } },
        .{ .press = .{ .key = .copy_code, .text = "c" }, .focus = in_field, .want = .{ .field_key = .key } },
        .{ .press = .{ .key = .down }, .focus = in_field, .want = .{ .field_key = .key } },
        .{ .press = .{ .key = .enter }, .focus = on_callback, .want = .{ .address = .confirm } },
        .{ .press = .{ .key = .backspace }, .focus = on_callback, .want = .{ .address = .erase } },
        .{ .press = .{ .key = .copy_code, .text = "c" }, .focus = on_callback, .want = .{ .address = .{ .append = "c" } } },
        .{ .press = .{ .key = .down }, .focus = on_callback, .want = .none },
        .{ .press = .{ .key = .up }, .focus = on_connect, .want = .{ .move = false } },
        .{ .press = .{ .key = .left }, .focus = on_connect, .want = .{ .move = false } },
        .{ .press = .{ .key = .down }, .focus = on_connect, .want = .{ .move = true } },
        .{ .press = .{ .key = .right }, .focus = nothing, .want = .{ .move = true } },
        .{ .press = .{ .key = .enter }, .focus = on_connect, .want = .{ .activate = .connect } },
        .{ .press = .{ .key = .enter }, .focus = nothing, .want = .none },
        .{ .press = .{ .key = .copy_code, .text = "c" }, .focus = with_code, .want = .{ .activate = .{ .copy = code } } },
        .{ .press = .{ .key = .copy_code, .text = "c" }, .focus = on_connect, .want = .none },
        .{ .press = .{ .key = .other, .text = "h" }, .focus = nothing, .want = .none },
        .{ .press = .{ .key = .backspace }, .focus = on_connect, .want = .none },
    };
    for (rows) |row| {
        try std.testing.expectEqualDeep(row.want, take(row.press, row.focus));
    }
}
