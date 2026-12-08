//! The chat's running background tools, drawn in the composer box in the draft's place while their list is open.
//! Each row reads what the tool is doing, its newest value's first line, how long it has run, and `▪ stop`.
//! background_list.zig owns what the keys and clicks do; this widget draws its state and reports clicks.
const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const Caps = @import("terminal.zig").Caps;
const background_list = @import("background_list.zig");
const lit = @import("widgets/lit.zig");
const Hover = @import("widgets/Hover.zig");
const RowInset = @import("widgets/RowInset.zig");
const tool_fold = @import("tool_fold.zig");
const widget_style = @import("widget_style.zig");
const ToolsStopping = @import("overview_view.zig").ToolsStopping;
const Self = @This();

const stop_gap = 2;

state: *const background_list.State,
rows: *const background_list.Rows,
caps: Caps = .{ .width = .unicode },
/// Tools whose stop is out, as the overview holds them.
stopping: ToolsStopping = .{},
/// Unix seconds now, for each row's age.
now_s: u64 = 0,
userdata: ?*anyopaque = null,
/// A click on a row's `▪ stop`.
on_stop: ?*const fn (*anyopaque, *vxfw.EventContext, u64) anyerror!void = null,
hover: Hover = .{},
stops: [background_list.max_rows]struct { rect: Hover.Rect, action: u64 } = undefined,
stop_count: usize = 0,

pub fn stopWords(unicode: bool) []const u8 {
    return if (unicode) "▪ stop" else "# stop";
}

/// The list as this frame draws it: the terminal's caps, the time each row's age counts to, and the tools whose stop is out.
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
    if (bounds.width() == 0) return surface;
    var screen: vaxis.Screen = .{ .width = width, .height = height, .width_method = self.caps.width, .buf = surface.buffer };
    const window: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = width, .height = height, .screen = &screen };
    const selected = widget_style.of(self.caps, .{ .background = .selection });
    const selected_quiet = widget_style.of(self.caps, .{ .colour = .quiet, .background = .selection });
    for (shown[0..height], 0..) |*row, index| {
        const y: u16 = @intCast(index);
        // The highlight is the row Enter stops; the list has the keyboard while it is open.
        const look = lit.row(.{ .live = .{ .cursor = if (self.state.highlight == row.action) .enter else .none } });
        const ink = if (look == .cursor) selected else plain;
        const faint = if (look == .cursor) selected_quiet else quiet;
        if (look == .cursor) @memset(surface.buffer[@as(usize, y) * width ..][0..width], .{ .style = ink });
        const line = window.child(.{ .x_off = @intCast(bounds.start), .y_off = y, .width = bounds.width(), .height = 1 });
        // The right side, `4m  ▪ stop`, keeps its place; what the tool is doing takes the rest and is cut first.
        var age_buffer: [8]u8 = undefined;
        // Cells keep slices of what they print, so the age lives as long as the frame.
        const age = try ctx.arena.dupe(u8, tool_fold.span(self.now_s -| row.since, &age_buffer));
        // A row offers its stop only once a click can send it.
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
            if (after < left.width) _ = left.child(.{ .x_off = said.col }).printSegment(.{ .text = try std.fmt.allocPrint(ctx.arena, " · {s}", .{row.line.slice()}), .style = faint }, .{ .wrap = .none });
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
    // The highlighted row is lit across its width; the other row is not.
    const lit_style = widget_style.of(list.caps, .{ .background = .selection });
    try std.testing.expect(surface.buffer[60].style.eql(lit_style));
    try std.testing.expect(!surface.buffer[0].style.eql(lit_style));
    // Only a row not already stopping offers a click target.
    try std.testing.expectEqual(@as(usize, 1), list.stop_count);
}
