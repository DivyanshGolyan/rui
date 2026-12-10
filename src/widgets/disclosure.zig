const std = @import("std");

pub fn Press(comptime View: type) type {
    return union(enum) { open: View, close: View };
}

pub fn press(comptime View: type, shown: ?View, pressed: View) Press(View) {
    if (shown) |view| if (view == pressed) return .{ .close = view };
    return .{ .open = pressed };
}

test "a control that stays on screen closes its own view and opens its view over nothing or another view" {
    const View = enum { tools, model, effort };
    const Case = struct { shown: ?View, pressed: View, result: Press(View) };
    const cases = [_]Case{
        .{ .shown = null, .pressed = .tools, .result = .{ .open = .tools } },
        .{ .shown = null, .pressed = .model, .result = .{ .open = .model } },
        .{ .shown = .tools, .pressed = .tools, .result = .{ .close = .tools } },
        .{ .shown = .model, .pressed = .model, .result = .{ .close = .model } },
        .{ .shown = .effort, .pressed = .effort, .result = .{ .close = .effort } },
        .{ .shown = .model, .pressed = .effort, .result = .{ .open = .effort } },
        .{ .shown = .tools, .pressed = .model, .result = .{ .open = .model } },
        .{ .shown = .effort, .pressed = .tools, .result = .{ .open = .tools } },
    };
    for (cases) |case| try std.testing.expectEqual(case.result, press(View, case.shown, case.pressed));
}
