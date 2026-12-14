const std = @import("std");
const glyphs = @import("widgets/glyphs.zig");
const duration_text = @import("duration_text.zig");
const marks = @import("marks.zig").marks;
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const Caps = @import("terminal.zig").Caps;
const background_list = @import("background_list.zig");
const lit = @import("widgets/lit.zig");
const List = @import("widgets/List.zig");
const Hover = @import("widgets/Hover.zig");
const RowInset = @import("widgets/RowInset.zig");
const widget_style = @import("widget_style.zig");
const ToolsStopping = @import("overview_view.zig").ToolsStopping;
const Self = @This();

const stop_gap = 2;

state: *const background_list.State,
rows: *const background_list.Rows,
first: usize = 0,
caps: Caps = .{ .width = .unicode },
stopping: ToolsStopping = .{},
now_s: u64 = 0,
userdata: ?*anyopaque = null,
on_stop: ?*const fn (*anyopaque, *vxfw.EventContext, u64) anyerror!void = null,
hover: Hover = .{},
stops: [background_list.max_rows]struct { rect: Hover.Rect, action: u64 } = undefined,
stop_count: usize = 0,

pub fn stopWords(unicode: bool) []const u8 {
    const stopped = comptime marks.get(.stopped);
    return if (unicode) stopped.unicode ++ " stop" else stopped.ascii ++ " stop";
}

pub fn frame(self: *Self, caps: Caps, now_s: u64, stopping: ToolsStopping) vxfw.Widget {
    self.caps = caps;
    self.now_s = now_s;
    self.stopping = stopping;
    return self.widget();
}

pub fn widget(self: *Self) vxfw.Widget {
    return .{ .userdata = self, .eventHandler = event, .drawFn = draw };
}

fn event(raw: *anyopaque, ctx: *vxfw.EventContext, input: vxfw.Event) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    try self.hover.handleEvent(ctx, input);
    if (input != .mouse) return;
    const mouse = input.mouse;
    if (mouse.button != .left or mouse.type != .press) return;
    ctx.consumeEvent();
    const callback = self.on_stop orelse return;
    for (self.stops[0..self.stop_count]) |stop| {
        if (stop.rect.contains(mouse.col, mouse.row)) return callback(self.userdata.?, ctx, stop.action);
    }
}

fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *Self = @ptrCast(@alignCast(raw));
    const shown = self.rows.shown();
    const width = ctx.max.width.?;
    const height: u16 = @intCast(@min(shown.len, ctx.max.height.?));
    self.stop_count = 0;
    self.hover.targets = &.{};
    const plain = widget_style.of(self.caps, .{});
    const quiet = widget_style.of(self.caps, .{ .colour = .quiet });
    const surface = try vxfw.Surface.init(ctx.cell_arena, self.widget(), .{ .width = width, .height = height });
    @memset(surface.buffer, .{ .style = plain });
    const bounds = RowInset.bounds(width);
    if (bounds.width() == 0 or height == 0) return surface;
    const at = @min(self.state.at, shown.len - 1);
    self.first = @min(List.firstForSelection(self.first, at, height), shown.len - height);
    var screen: vaxis.Screen = undefined;
    const window = surface.window(ctx.withWidthMethod(self.caps.width), &screen);
    const selected = widget_style.of(self.caps, .{ .background = .selection });
    const selected_quiet = widget_style.of(self.caps, .{ .colour = .quiet, .background = .selection });
    for (shown[self.first..][0..height], 0..) |*row, index| {
        const y: u16 = @intCast(index);
        const look = lit.row(.{ .live = .{ .cursor = if (self.state.highlight == row.action) .enter else .none } });
        const ink = if (look == .cursor) selected else plain;
        const faint = if (look == .cursor) selected_quiet else quiet;
        if (look == .cursor) @memset(surface.buffer[@as(usize, y) * width ..][0..width], .{ .style = ink });
        const line = window.child(.{ .x_off = @intCast(bounds.start), .y_off = y, .width = bounds.width(), .height = 1 });
        var age_buffer: [duration_text.max_one_bytes]u8 = undefined;
        const age = try ctx.arena.dupe(u8, duration_text.one(&age_buffer, self.now_s -| row.since));
        const is_stopping = std.mem.indexOfScalar(u64, self.stopping.slice(), row.action) != null;
        const stop = if (self.on_stop == null) "" else if (is_stopping) "stopping" else stopWords(self.caps.unicode);
        const right_width = line.gwidth(age) + (if (stop.len == 0) 0 else stop_gap + line.gwidth(stop));
        const right_col = bounds.width() -| right_width;
        if (right_col > 0) {
            const right = line.child(.{ .x_off = @intCast(right_col) });
            _ = right.printSegment(.{ .text = age, .style = faint }, .{ .wrap = .none });
            const stop_col: u16 = @intCast(right_col + line.gwidth(age) + stop_gap);
            _ = line.child(.{ .x_off = stop_col }).printSegment(.{ .text = stop, .style = faint }, .{ .wrap = .none });
            if (stop.len != 0 and !is_stopping) {
                self.stops[self.stop_count] = .{ .rect = .{ .row = y, .col = @intCast(bounds.start + stop_col), .width = @intCast(line.gwidth(stop)), .height = 1 }, .action = row.action };
                self.stop_count += 1;
            }
        }
        const left = line.child(.{ .width = right_col -| stop_gap });
        const said = left.printSegment(.{ .text = row.words.slice(), .style = ink }, .{ .wrap = .none });
        if (row.line.len != 0) {
            const after = said.col + 3;
            if (after < left.width) _ = left.child(.{ .x_off = said.col }).printSegment(.{ .text = try std.mem.concat(ctx.arena, u8, &.{ glyphs.of(self.caps.drawsUnicode()).separator, row.line.slice() }), .style = faint }, .{ .wrap = .none });
        }
    }
    return surface;
}

test "background tools list draws each tool's words, newest line, age and stop, and lights the highlighted row" {
    var state: background_list.State = .{};
    var rows: background_list.Rows = .{};
    rows.add(.{ .action = 7, .words = try .from("Watch the release"), .line = try .from("3 of 10 built"), .since = 1000 });
    rows.add(.{ .action = 9, .words = try .from("Read the docs page"), .line = .{}, .since = 1700 });
    _ = background_list.update(&state, rows.listed(), .open);
    _ = background_list.update(&state, rows.listed(), .down);
    const Ignore = struct {
        fn stop(_: *anyopaque, _: *vxfw.EventContext, _: u64) !void {}
    };
    var stopping: ToolsStopping = .{ .len = 1 };
    stopping.actions[0] = 9;
    var list: Self = .{ .state = &state, .rows = &rows, .stopping = stopping, .now_s = 1720, .userdata = &state, .on_stop = Ignore.stop };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 60, .height = 5 }, .cell_size = .{} };
    const surface = try list.widget().draw(ctx);
    try std.testing.expectEqual(@as(u16, 2), surface.size.height);
    var text: [2][60]u8 = undefined;
    for (0..2) |y| for (0..60) |x| {
        const grapheme = surface.buffer[y * 60 + x].char.grapheme;
        text[y][x] = if (grapheme.len == 1) grapheme[0] else '#';
    };
    try std.testing.expect(std.mem.startsWith(u8, &text[0], "  Watch the release # 3 of 10 built"));
    try std.testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, &text[0], " "), "12m  # stop"));
    try std.testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, &text[1], " "), "20s  stopping"));
    const lit_style = widget_style.of(list.caps, .{ .background = .selection });
    try std.testing.expect(surface.buffer[60].style.eql(lit_style));
    try std.testing.expect(!surface.buffer[0].style.eql(lit_style));
    try std.testing.expectEqual(@as(usize, 1), list.stop_count);
}

test "background tools list scrolls at either edge and keeps the selection visible on resize" {
    var state: background_list.State = .{};
    var rows: background_list.Rows = .{};
    rows.add(.{ .action = 7, .words = try .from("Alpha"), .line = .{}, .since = 0 });
    rows.add(.{ .action = 8, .words = try .from("Beta"), .line = .{}, .since = 0 });
    rows.add(.{ .action = 9, .words = try .from("Charlie"), .line = .{}, .since = 0 });
    const Ignore = struct {
        fn stop(_: *anyopaque, _: *vxfw.EventContext, _: u64) !void {}
    };
    var list: Self = .{ .state = &state, .rows = &rows, .userdata = &state, .on_stop = Ignore.stop };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const selected = widget_style.of(list.caps, .{ .background = .selection });
    const Step = struct { event: background_list.Event, height: u16, visible: []const u8, lit_row: usize, count: usize = 3 };
    for ([_]Step{
        .{ .event = .open, .height = 2, .visible = "AB", .lit_row = 0 },
        .{ .event = .down, .height = 2, .visible = "AB", .lit_row = 1 },
        .{ .event = .down, .height = 2, .visible = "BC", .lit_row = 1 },
        .{ .event = .up, .height = 2, .visible = "BC", .lit_row = 0 },
        .{ .event = .up, .height = 2, .visible = "AB", .lit_row = 0 },
        .{ .event = .down, .height = 1, .visible = "B", .lit_row = 0 },
        .{ .event = .rows, .height = 3, .visible = "ABC", .lit_row = 1 },
        .{ .event = .down, .height = 2, .visible = "BC", .lit_row = 1 },
        .{ .event = .rows, .height = 2, .visible = "AB", .lit_row = 1, .count = 2 },
        .{ .event = .rows, .height = 2, .visible = "", .lit_row = 0, .count = 0 },
    }) |step| {
        rows.len = step.count;
        _ = background_list.update(&state, rows.listed(), step.event);
        const surface = try list.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 60, .height = step.height }, .cell_size = .{} });
        try std.testing.expectEqual(step.visible.len, list.stop_count);
        for (step.visible, 0..) |initial, y| {
            try std.testing.expectEqual(@as(u64, 7) + (initial - 'A'), list.stops[y].action);
            try std.testing.expectEqual(@as(i17, @intCast(y)), list.stops[y].rect.row);
            try std.testing.expectEqualStrings(&.{initial}, surface.buffer[y * 60 + 2].char.grapheme);
            try std.testing.expectEqual(y == step.lit_row, surface.buffer[y * 60].style.eql(selected));
        }
    }
}
