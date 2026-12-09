const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const Self = @This();

pub const Rect = struct {
    row: i17,
    col: i17 = 0,
    width: u16,
    height: u16 = 1,

    pub fn contains(self: Rect, col: i17, row: i17) bool {
        return col >= self.col and col < self.col + self.width and row >= self.row and row < self.row + self.height;
    }
};

pub fn look(style: vaxis.Style, hover: vaxis.Style) vaxis.Style {
    var drawn = style;
    drawn.bg = hover.bg;
    drawn.reverse = hover.reverse;
    drawn.ul_style = hover.ul_style;
    return drawn;
}

pub fn underlined(style: vaxis.Style) vaxis.Style {
    var drawn = style;
    drawn.ul_style = .single;
    return drawn;
}

/// Counts key presses. A point remembers the count it was set at and shows only while no key has come since, so a key
/// hides every hover until its pointer moves again, whichever widget handled the key. There is one keyboard and one
/// pointer per terminal, so this count is one per process.
var presses_this_process: u32 = 0;

/// The keyboard took over. Root calls this for every key press before routing it.
pub fn keyPressed() void {
    presses_this_process +%= 1;
}

const Point = struct { col: i17, row: i17, presses_when_set: u32 };
point: ?Point = null,
pointing: bool = false,
targets: []const Rect = &.{},

pub fn contains(self: *const Self, rect: Rect) bool {
    const point = self.point orelse return false;
    return point.presses_when_set == presses_this_process and rect.contains(point.col, point.row);
}

pub fn handleEvent(self: *Self, ctx: *vxfw.EventContext, input: vxfw.Event) !void {
    const previous = self.point;
    const pointing = switch (input) {
        .mouse => |mouse| pointing: {
            self.point = .{ .col = mouse.col, .row = mouse.row, .presses_when_set = presses_this_process };
            break :pointing for (self.targets) |rect| {
                if (self.contains(rect)) break true;
            } else false;
        },
        .mouse_leave => leave: {
            self.point = null;
            break :leave false;
        },
        .mouse_enter => return,
        else => return,
    };
    if (!std.meta.eql(previous, self.point)) ctx.redraw = true;
    if (pointing != self.pointing) {
        self.pointing = pointing;
        try ctx.setMouseShape(if (pointing) .pointer else .default);
    }
}

test "a key press hides every widget's hover until its pointer moves again" {
    const rect: Rect = .{ .row = 2, .col = 3, .width = 4 };
    var first: Self = .{ .point = .{ .col = 4, .row = 2, .presses_when_set = presses_this_process } };
    var second: Self = .{ .point = .{ .col = 5, .row = 2, .presses_when_set = presses_this_process } };
    try std.testing.expect(first.contains(rect) and second.contains(rect));
    keyPressed();
    try std.testing.expect(!first.contains(rect) and !second.contains(rect));
    first.point = .{ .col = 4, .row = 2, .presses_when_set = presses_this_process };
    try std.testing.expect(first.contains(rect) and !second.contains(rect));
}
