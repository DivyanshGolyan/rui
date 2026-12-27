const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const Hover = @import("widgets/Hover.zig");
const lit = @import("widgets/lit.zig");
const Self = @This();

label: []const u8,
style: vaxis.Style = .{},
hover: vaxis.Style = Hover.underlined(.{}),
method: vaxis.gwidth.Method = .unicode,
userdata: *anyopaque,
on_click: *const fn (*anyopaque, *vxfw.EventContext) anyerror!void,
pressed: bool = false,
hovered: bool = false,
focused: bool = false,

pub fn widget(self: *Self) vxfw.Widget {
    return .{ .userdata = self, .eventHandler = event, .drawFn = draw };
}

pub fn offer(self: *Self, label: []const u8, on_click: @FieldType(Self, "on_click")) void {
    if (self.on_click != on_click) self.cancelPress();
    self.label = label;
    self.on_click = on_click;
}

pub fn cancelPress(self: *Self) void {
    self.pressed = false;
}

pub fn width(self: *const Self) u16 {
    return @intCast(@min(vaxis.gwidth.gwidth(self.label, self.method), std.math.maxInt(u16)));
}

pub fn activate(raw: *anyopaque, ctx: *vxfw.EventContext) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    ctx.consumeAndRedraw();
    try self.on_click(self.userdata, ctx);
}

fn event(raw: *anyopaque, ctx: *vxfw.EventContext, input: vxfw.Event) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    switch (input) {
        .mouse => |mouse| {
            if (mouse.button == .left and mouse.type == .press) {
                self.pressed = true;
                return ctx.consumeAndRedraw();
            }
            if (mouse.releases(.left) and self.pressed) {
                self.cancelPress();
                ctx.consumeAndRedraw();
                return self.on_click(self.userdata, ctx);
            }
        },
        .mouse_enter => {
            self.hovered = true;
            try ctx.setMouseShape(.pointer);
            ctx.redraw = true;
        },
        .mouse_leave => {
            self.hovered = false;
            self.cancelPress();
            try ctx.setMouseShape(.default);
            ctx.redraw = true;
        },
        else => {},
    }
}

fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *Self = @ptrCast(@alignCast(raw));
    const max = ctx.max.size();
    const size: vxfw.Size = .{ .width = @min(self.width(), max.width), .height = @min(1, max.height) };
    const surface = try vxfw.Surface.init(ctx.cell_arena, self.widget(), size);
    const control = lit.control(.{ .cursor = if (self.focused) .enter else .none, .hovered = self.hovered });
    var style = if (control.tint == .hover) self.hover else self.style;
    if (control.underline) style.ul_style = .single;
    @memset(surface.buffer, .{ .style = style });
    _ = print(surface, ctx.withWidthMethod(self.method), 0, 0, self.label, style, size.width);
    return surface;
}

pub fn print(surface: vxfw.Surface, ctx: vxfw.DrawContext, column: u16, row: u16, text: []const u8, style: vaxis.Style, end: u16) u16 {
    const limit = @min(end, surface.size.width);
    if (row >= surface.size.height or column >= limit) return column;
    var screen: vaxis.Screen = undefined;
    const window = surface.window(ctx, &screen);
    const after = window.child(.{ .x_off = column, .y_off = row, .width = limit - column, .height = 1 }).printSegment(.{ .text = text, .style = style }, .{ .wrap = .none });
    return @min(column + after.col, limit);
}

test "a Chip runs its action on press and release over it, and not when the pointer leaves first" {
    const Count = struct {
        clicks: usize = 0,
        fn click(raw: *anyopaque, _: *vxfw.EventContext) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.clicks += 1;
        }
    };
    var count: Count = .{};
    var chip: Self = .{ .label = "ctrl+x stop", .style = .{ .fg = .{ .index = 8 } }, .userdata = &count, .on_click = Count.click };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    const press: vaxis.Mouse = .{ .col = 1, .row = 0, .button = .left, .mods = .{}, .type = .press };
    var release = press;
    release.type = .release;
    try chip.widget().handleEvent(&ctx, .{ .mouse = press });
    for ([_]vaxis.Mouse.Button{ .middle, .right }) |button| {
        release.button = button;
        try chip.widget().handleEvent(&ctx, .{ .mouse = release });
        try std.testing.expectEqual(@as(usize, 0), count.clicks);
    }
    release.button = .none;
    try chip.widget().handleEvent(&ctx, .{ .mouse = release });
    try std.testing.expectEqual(@as(usize, 1), count.clicks);
    try chip.widget().handleEvent(&ctx, .{ .mouse = press });
    try chip.widget().handleEvent(&ctx, .mouse_leave);
    try chip.widget().handleEvent(&ctx, .{ .mouse = release });
    try std.testing.expectEqual(@as(usize, 1), count.clicks);
    try chip.widget().handleEvent(&ctx, .{ .mouse = release });
    try std.testing.expectEqual(@as(usize, 1), count.clicks);
    var motion = press;
    motion.type = .motion;
    try chip.widget().handleEvent(&ctx, .{ .mouse = motion });
    try std.testing.expectEqual(@as(usize, 1), count.clicks);

    const drawn = try chip.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 3 }, .cell_size = .{} });
    try std.testing.expectEqual(vxfw.Size{ .width = 11, .height = 1 }, drawn.size);
    try std.testing.expectEqualStrings("c", drawn.readCell(0, 0).char.grapheme);
    try std.testing.expectEqualStrings("p", drawn.readCell(10, 0).char.grapheme);
    try std.testing.expect(drawn.readCell(0, 0).style.ul_style == .off);
    try chip.widget().handleEvent(&ctx, .mouse_enter);
    const hovered = try chip.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 4, .height = 1 }, .cell_size = .{} });
    try std.testing.expectEqual(@as(u16, 4), hovered.size.width);
    try std.testing.expect(hovered.readCell(0, 0).style.ul_style == .single);
    try std.testing.expectEqual(@as(usize, 1), count.clicks);
}

test "a Chip released after its action changed under the press runs neither action" {
    const Count = struct {
        first: usize = 0,
        second: usize = 0,
        fn one(raw: *anyopaque, _: *vxfw.EventContext) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.first += 1;
        }
        fn two(raw: *anyopaque, _: *vxfw.EventContext) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.second += 1;
        }
    };
    var count: Count = .{};
    var chip: Self = .{ .label = "retry", .userdata = &count, .on_click = Count.one };
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = std.testing.allocator, .cmds = .empty };
    const press: vaxis.Mouse = .{ .col = 1, .row = 0, .button = .left, .mods = .{}, .type = .press };
    var release = press;
    release.type = .release;
    try chip.widget().handleEvent(&ctx, .{ .mouse = press });
    chip.offer("/discard", Count.two);
    try chip.widget().handleEvent(&ctx, .{ .mouse = release });
    try std.testing.expectEqual(@as(usize, 0), count.first);
    try std.testing.expectEqual(@as(usize, 0), count.second);
    try chip.widget().handleEvent(&ctx, .{ .mouse = press });
    chip.offer("/discard", Count.two);
    try chip.widget().handleEvent(&ctx, .{ .mouse = release });
    try std.testing.expectEqual(@as(usize, 1), count.second);
}

test "SUI-247 a focused Chip is underlined and never reversed, and hover still tints it" {
    const Nothing = struct {
        fn click(_: *anyopaque, _: *vxfw.EventContext) !void {}
    };
    var chip: Self = .{ .label = "stop", .style = .{ .fg = .{ .index = 8 } }, .userdata = undefined, .on_click = Nothing.click };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const size: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 20, .height = 1 }, .cell_size = .{} };
    chip.focused = true;
    const focused = try chip.widget().draw(size);
    try std.testing.expect(!focused.readCell(0, 0).style.reverse);
    try std.testing.expectEqual(vaxis.Style.Underline.single, focused.readCell(0, 0).style.ul_style);
    try std.testing.expectEqual(chip.style.fg, focused.readCell(0, 0).style.fg);
    chip.focused = false;
    const plain = try chip.widget().draw(size);
    try std.testing.expect(!plain.readCell(0, 0).style.reverse);
    try std.testing.expectEqual(vaxis.Style.Underline.off, plain.readCell(0, 0).style.ul_style);
}
