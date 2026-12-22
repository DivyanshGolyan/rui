const std = @import("std");
const ToolPresentation = @import("tool_presentation.zig").ToolPresentation;
const text_cut = @import("text_cut.zig");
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
const min_name = 8;
const stop_width: u16 = "stopping".len;
const age_width: u16 = duration_text.max_one_bytes;

const Layout = struct {
    names: u16,
    ages: bool,
    footer: bool,

    fn init(width: u16, controls: bool) Layout {
        const inline_width: u16 = if (controls) stop_width + stop_gap else 0;
        const footer = controls and width < min_name + inline_width;
        const ages = width >= min_name + inline_width + age_width + stop_gap;
        const reserved: u16 = if (footer) 0 else inline_width;
        const age_space: u16 = if (ages) age_width + stop_gap else 0;
        return .{ .names = width - reserved - age_space, .ages = ages, .footer = footer };
    }
};

state: *background_list.State,
rows: *const background_list.Rows,
first: usize = 0,
caps: Caps = .{ .width = .unicode },
stopping: ToolsStopping = .{},
now_s: u64 = 0,
next_ms: ?u64 = null,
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
    self.clearTargets();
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

pub fn clearTargets(self: *Self) void {
    self.stop_count = 0;
    self.hover.targets = &.{};
}

pub fn offered(self: *const Self, actions: *[background_list.max_rows]u64) []const u64 {
    for (self.stops[0..self.stop_count], 0..) |target, index| actions[index] = target.action;
    return actions[0..self.stop_count];
}

const Name = struct {
    text: []const u8,
    enabled: bool,

    fn unique(self: *const Name, names: []const Name) bool {
        for (names) |*other| {
            if (other != self and std.mem.eql(u8, other.text, self.text)) return false;
        }
        return true;
    }
};

fn visibleName(kept: []const u8, caps: Caps) bool {
    return ToolPresentation.validDescription(kept) and text_cut.cells(kept, caps.width) > 0;
}

fn fitNames(self: *const Self, arena: std.mem.Allocator, names: []Name, width: u16) !void {
    const rows = self.rows.shown();
    const script = glyphs.Script.of(self.caps.drawsUnicode());
    for (rows, names) |*row, *name| {
        const words = std.mem.trim(u8, row.words.slice(), &std.ascii.whitespace);
        const cut = text_cut.fit(words, width, .head, script, self.caps.width);
        name.* = .{ .text = try cut.text(arena), .enabled = visibleName(cut.kept, self.caps) };
    }
    for (names) |*name| name.enabled = name.enabled and name.unique(names);
    for (rows, names) |*row, *name| {
        if (name.enabled) continue;
        const id = try std.fmt.allocPrint(arena, " #{d}", .{row.action});
        const words = std.mem.trim(u8, row.words.slice(), &std.ascii.whitespace);
        const cut = text_cut.fit(words, width -| id.len, .head, script, self.caps.width);
        if (!visibleName(cut.kept, self.caps)) continue;
        name.* = .{ .text = try std.mem.concat(arena, u8, &.{ try cut.text(arena), id }), .enabled = true };
    }
    for (names) |*name| name.enabled = name.enabled and name.unique(names);
}

fn drawStop(self: *Self, line: vaxis.Window, y: u16, action: u64, enabled: bool, style: vaxis.Style, footer: bool) void {
    const stopping = std.mem.indexOfScalar(u64, self.stopping.slice(), action) != null;
    const stop = stopWords(self.caps.unicode);
    const fits = enabled and line.width >= line.gwidth(stop);
    const label = if (stopping)
        if (line.width >= stop_width) "stopping" else glyphs.text(self.caps.drawsUnicode(), "stop…")
    else if (!fits)
        "widen"
    else if (footer and line.width >= "Enter stop".len)
        "Enter stop"
    else
        stop;
    const cells = line.gwidth(label);
    if (cells > line.width) return;
    const col = if (footer) 0 else line.width - cells;
    _ = line.child(.{ .x_off = @intCast(col) }).printSegment(.{ .text = label, .style = style }, .{ .wrap = .none });
    if (!fits or stopping) return;
    self.stops[self.stop_count] = .{ .rect = .{ .row = y, .col = @intCast(RowInset.left + col), .width = @intCast(cells), .height = 1 }, .action = action };
    self.stop_count += 1;
}

fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *Self = @ptrCast(@alignCast(raw));
    const shown = self.rows.shown();
    const width = ctx.max.width.?;
    const bounds = RowInset.bounds(width);
    const layout = Layout.init(bounds.width(), self.on_stop != null);
    const footer = layout.footer and shown.len != 0 and ctx.max.height.? > 1;
    const height: u16 = @intCast(@min(shown.len, ctx.max.height.? - @as(u16, @intFromBool(footer))));
    self.clearTargets();
    self.next_ms = null;
    const plain = widget_style.of(self.caps, .{});
    const quiet = widget_style.of(self.caps, .{ .colour = .quiet });
    const surface = try vxfw.Surface.init(ctx.cell_arena, self.widget(), .{ .width = width, .height = height + @as(u16, @intFromBool(footer)) });
    @memset(surface.buffer, .{ .style = plain });
    if (bounds.width() == 0 or height == 0) return surface;
    var storage: [background_list.max_rows]Name = undefined;
    const names = storage[0..shown.len];
    try self.fitNames(ctx.arena, names, layout.names);
    const at = self.state.frame(self.rows.listed());
    const range = List.fixedRange(self.first, at, shown.len, height);
    self.first = range.first;
    var screen: vaxis.Screen = undefined;
    const window = surface.window(ctx.withWidthMethod(self.caps.width), &screen);
    const selected = widget_style.of(self.caps, .{ .background = .selection });
    const selected_quiet = widget_style.of(self.caps, .{ .colour = .quiet, .background = .selection });
    for (shown[range.first..range.end], 0..) |*row, index| {
        const y: u16 = @intCast(index);
        const look = lit.row(.{ .live = .{ .cursor = if (self.state.highlight == row.action) .enter else .none } });
        const ink = if (look == .cursor) selected else plain;
        const faint = if (look == .cursor) selected_quiet else quiet;
        if (look == .cursor) @memset(surface.buffer[@as(usize, y) * width ..][0..width], .{ .style = ink });
        const line = window.child(.{ .x_off = @intCast(bounds.start), .y_off = y, .width = bounds.width(), .height = 1 });
        const name = names[self.first + index];
        if (self.on_stop != null and !layout.footer) self.drawStop(line, y, row.action, name.enabled, faint, false);
        if (layout.ages) {
            const age_end = layout.names + stop_gap + age_width;
            var age_buffer: [duration_text.max_one_bytes]u8 = undefined;
            const seconds = self.now_s -| row.since;
            const age = try ctx.arena.dupe(u8, duration_text.one(&age_buffer, seconds));
            if (duration_text.nextElapsedMs(row.since, seconds, .single)) |ms| self.next_ms = @min(self.next_ms orelse ms, ms);
            const right = line.child(.{ .x_off = @intCast(age_end - age.len) });
            _ = right.printSegment(.{ .text = age, .style = faint }, .{ .wrap = .none });
        }
        const left = line.child(.{ .width = layout.names });
        const said = left.printSegment(.{ .text = name.text, .style = ink }, .{ .wrap = .none });
        if (row.line.len != 0) {
            const after = said.col + 3;
            if (after < left.width) _ = left.child(.{ .x_off = said.col }).printSegment(.{ .text = try std.mem.concat(ctx.arena, u8, &.{ glyphs.of(self.caps.drawsUnicode()).separator, row.line.slice() }), .style = faint }, .{ .wrap = .none });
        }
    }
    if (footer and self.state.highlight == shown[at].action) {
        const line = window.child(.{ .x_off = @intCast(bounds.start), .y_off = height, .width = bounds.width(), .height = 1 });
        self.drawStop(line, height, shown[at].action, names[at].enabled, quiet, true);
    }
    return surface;
}

test "background tools list draws each tool's words, newest line, age and stop, and lights the highlighted row" {
    var state: background_list.State = .{};
    var rows: background_list.Rows = .{};
    rows.add(.{ .action = 7, .words = try .from("Watch the release"), .line = try .from("3 of 10 built"), .since = 1000 });
    rows.add(.{ .action = 9, .words = try .from("Read the docs page"), .line = .{}, .since = 1700 });
    _ = background_list.update(&state, rows.listed(), &.{}, .open);
    _ = background_list.update(&state, rows.listed(), &.{}, .down);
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
    try std.testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, &text[0], " "), "12m    # stop"));
    try std.testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, &text[1], " "), "20s  stopping"));
    const lit_style = widget_style.of(list.caps, .{ .background = .selection });
    try std.testing.expect(surface.buffer[60].style.eql(lit_style));
    try std.testing.expect(!surface.buffer[0].style.eql(lit_style));
    var actions: [background_list.max_rows]u64 = undefined;
    try std.testing.expectEqualSlices(u64, &.{7}, list.offered(&actions));
    try std.testing.expectEqualDeep(@as(?background_list.Effect, .none), background_list.press(&state, rows.listed(), list.offered(&actions), .enter));
    list.clearTargets();
    try std.testing.expectEqualDeep(background_list.Effect.none, background_list.update(&state, rows.listed(), list.offered(&actions), .{ .stop_row = 7 }));
    for ([_]struct { count: usize, width: u16, next: ?u64 }{ .{ .count = 2, .width = 60, .next = 1_721_000 }, .{ .count = 1, .width = 60, .next = 1_780_000 }, .{ .count = 2, .width = 20, .next = null } }) |case| {
        rows.len = case.count;
        var sized = ctx;
        sized.max.width = case.width;
        _ = try list.widget().draw(sized);
        try std.testing.expectEqual(case.next, list.next_ms);
    }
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
        _ = background_list.update(&state, rows.listed(), &.{}, step.event);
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

test "background tools identify clipped names even when the matching row is offscreen" {
    var state: background_list.State = .{};
    var rows: background_list.Rows = .{};
    rows.add(.{ .action = 7, .words = try .from("Monitor alpha"), .line = .{}, .since = 0 });
    rows.add(.{ .action = 8, .words = try .from("Monitor beta"), .line = .{}, .since = 0 });
    rows.add(.{ .action = 9, .words = try .from("\u{a0}\u{a0}\u{a0}\u{a0}\u{a0}\u{a0}\u{a0}\u{a0}Build"), .line = .{}, .since = 0 });
    _ = background_list.update(&state, rows.listed(), &.{}, .open);
    const Ignore = struct {
        fn stop(_: *anyopaque, _: *vxfw.EventContext, _: u64) !void {}
    };
    var list: Self = .{ .state = &state, .rows = &rows, .userdata = &state, .on_stop = Ignore.stop };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 12, .height = 2 }, .cell_size = .{} };
    for ([_]u64{ 7, 8 }) |action| {
        const surface = try list.widget().draw(ctx);
        try std.testing.expectEqualStrings("#", surface.buffer[8].char.grapheme);
        try std.testing.expectEqualStrings(if (action == 7) "7" else "8", surface.buffer[9].char.grapheme);
        var actions: [background_list.max_rows]u64 = undefined;
        try std.testing.expectEqualSlices(u64, &.{action}, list.offered(&actions));
        try std.testing.expectEqual(@as(usize, 1), list.stop_count);
        try std.testing.expect(list.stops[0].rect.row == 1);
        _ = background_list.update(&state, rows.listed(), &.{}, .down);
    }
    const blank = try list.widget().draw(ctx);
    try std.testing.expectEqualStrings("w", blank.buffer[14].char.grapheme);
    try std.testing.expectEqual(@as(usize, 0), list.stop_count);
}
