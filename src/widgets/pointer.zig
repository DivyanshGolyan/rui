const vaxis = @import("vaxis");

pub fn isWheel(button: vaxis.Mouse.Button) bool {
    return switch (button) {
        .wheel_up, .wheel_down, .wheel_left, .wheel_right => true,
        else => false,
    };
}
