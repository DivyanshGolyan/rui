const std = @import("std");
const vaxis = @import("vaxis");

pub fn wheelDown(button: vaxis.Mouse.Button) ?bool {
    return switch (button) {
        .wheel_up => false,
        .wheel_down => true,
        else => null,
    };
}

pub fn isWheel(button: vaxis.Mouse.Button) bool {
    return wheelDown(button) != null or button == .wheel_left or button == .wheel_right;
}

test "wheel classification includes both axes but only vertical buttons step rows" {
    for (std.enums.values(vaxis.Mouse.Button)) |button| {
        const down: ?bool = switch (button) {
            .wheel_up => false,
            .wheel_down => true,
            else => null,
        };
        try std.testing.expectEqual(down, wheelDown(button));
        try std.testing.expectEqual(switch (button) {
            .wheel_up, .wheel_down, .wheel_left, .wheel_right => true,
            else => false,
        }, isWheel(button));
    }
}
