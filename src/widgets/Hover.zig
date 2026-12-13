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

var presses_this_process: u32 = 0;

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

pub fn route(self: *Self, ctx: *vxfw.EventContext, mouse: vaxis.Mouse, owner: anytype, comptime resolve: anytype, comptime dispatch: anytype) !void {
    const hit = resolve(owner, mouse);
    try self.update(ctx, mouse, hit != null);
    try dispatch(owner, ctx, mouse, hit);
}

pub fn handleEvent(self: *Self, ctx: *vxfw.EventContext, input: vxfw.Event) !void {
    switch (input) {
        .mouse => |mouse| {
            for (self.targets) |rect| {
                if (rect.contains(mouse.col, mouse.row)) return self.update(ctx, mouse, true);
            }
            try self.update(ctx, mouse, false);
        },
        .mouse_leave => try self.update(ctx, null, false),
        else => {},
    }
}

fn update(self: *Self, ctx: *vxfw.EventContext, mouse: ?vaxis.Mouse, pointing: bool) !void {
    const previous = self.point;
    self.point = if (mouse) |at| .{ .col = at.col, .row = at.row, .presses_when_set = presses_this_process } else null;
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
