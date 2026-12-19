const std = @import("std");
const glyphs = @import("widgets/glyphs.zig");
const text_cut = @import("text_cut.zig");
const Caps = @import("terminal.zig").Caps;
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const commands = @import("slash_commands.zig");
const slash_menu = @import("slash_menu.zig");
const overview = @import("overview_view.zig");
const fuzzy = @import("fuzzy_match.zig");
const Self = @This();
const Hover = @import("widgets/Hover.zig");
const lit = @import("widgets/lit.zig");
const widget_style = @import("widget_style.zig");
const RowInset = @import("widgets/RowInset.zig");
const description_gap = 2;

menu: *slash_menu.Menu,
caps: Caps = .{ .width = .unicode },
style: vaxis.Style = .{},
quiet: vaxis.Style = .{ .dim = true },
matched: vaxis.Style = .{ .bold = true },
max_height: u16 = std.math.maxInt(u16),
frame: ?slash_menu.Frame = null,
hover_style: vaxis.Style = .{ .ul_style = .single },
userdata: ?*anyopaque = null,
on_select: ?*const fn (*anyopaque, *vxfw.EventContext, commands.Shown.Pick) anyerror!void = null,
hover: Hover = .{},
first: usize = 0,

pub const Presentation = struct {
    caps: Caps,
    max_height: u16 = std.math.maxInt(u16),
    frame: slash_menu.Frame,
};

pub fn present(self: *Self, frame: Presentation) void {
    const caps = frame.caps;
    self.caps = caps;
    self.max_height = frame.max_height;
    self.frame = frame.frame;
    self.style = widget_style.of(caps, .{ .background = .ground });
    self.quiet = widget_style.of(caps, .{ .colour = .quiet, .background = .ground });
    self.matched = widget_style.of(caps, .{ .bold = true, .background = .ground });
    self.hover_style = widget_style.of(caps, .{ .background = .hover });
}

pub fn widget(self: *Self) vxfw.Widget {
    return .{ .userdata = self, .eventHandler = event, .drawFn = draw };
}

fn event(raw: *anyopaque, ctx: *vxfw.EventContext, input: vxfw.Event) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    try self.hover.handleEvent(ctx, input);
    if (input != .mouse) return;
    ctx.consumeEvent();
    const shown = if (self.menu.shown) |*shown| shown else return;
    if (shown.seen != .drawn) return;
    switch (input.mouse.button) {
        .left => if (input.mouse.type == .press) {
            const callback = self.on_select orelse return;
            for (self.hover.targets, 0..) |rect, index| {
                if (rect.contains(input.mouse.col, input.mouse.row)) {
                    var pressed = self.menu.drawnPick() orelse return;
                    pressed.index = self.first + index;
                    return callback(self.userdata.?, ctx, pressed);
                }
            }
        },
        else => if (@import("widgets/pointer.zig").wheelDown(input.mouse.button)) |down| {
            shown.move(down);
            ctx.redraw = true;
        },
    }
}

const Ink = struct { style: vaxis.Style, matched: vaxis.Style };

const Layout = struct {
    panel: Hover.Rect,
    content: Hover.Rect,

    fn of(width: u16, height: u16, rows: usize) ?Layout {
        if (width <= 2 or height == 0 or rows == 0) return null;
        const body: u16 = @intCast(@min(rows, height));
        return .{
            .panel = .{ .row = 0, .width = width, .height = body },
            .content = .{ .row = 0, .col = 0, .width = width, .height = body },
        };
    }

    fn row(self: Layout, index: usize) Hover.Rect {
        return .{ .row = self.content.row + @as(i17, @intCast(index)), .col = self.content.col, .width = self.content.width };
    }
};

fn rowInk(self: *const Self, look: lit.Look, selected: Ink) Ink {
    return switch (look) {
        .cursor => selected,
        .hover => .{ .style = Hover.look(self.style, self.hover_style), .matched = Hover.look(self.matched, self.hover_style) },
        .plain, .kept => .{ .style = self.style, .matched = self.matched },
    };
}

fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *Self = @ptrCast(@alignCast(raw));
    self.hover.targets = &.{};
    const frame = self.frame.?;
    const rows = switch (frame) {
        .ranked => |shown| shown.rows(),
        .waiting => |pending| pending.rows,
    };
    const layout = Layout.of(ctx.max.width.?, @min(self.max_height, ctx.max.height.?), rows);
    self.menu.drew(if (layout) |placed| placed.panel.height else 0, frame);
    const placed = layout orelse return .empty(self.widget());
    const width = placed.panel.width;
    const height = placed.panel.height;
    const surface = try vxfw.Surface.init(ctx.cell_arena, self.widget(), .{ .width = width, .height = height });
    @memset(surface.buffer, .{ .style = self.style });
    var screen: vaxis.Screen = undefined;
    const window = surface.window(ctx.withWidthMethod(self.caps.width), &screen);
    const body = window.child(.{ .x_off = @intCast(placed.content.col), .y_off = @intCast(placed.content.row), .width = placed.content.width, .height = placed.content.height });
    const bounds = RowInset.bounds(placed.content.width);
    const list, const highlight = switch (frame) {
        .ranked => |shown| .{ @as(*const commands.List, &shown.list), shown.highlight },
        .waiting => |pending| if (pending.preview) |preview| .{ &preview.list, preview.highlight } else {
            const text = glyphs.text(self.caps.unicode, "Loading skills…");
            _ = body.child(.{ .x_off = @intCast(bounds.start), .width = bounds.width(), .height = 1 }).printSegment(.{ .text = text, .style = self.quiet }, .{ .wrap = .none });
            return surface;
        },
    };
    const interactive = frame == .ranked and self.on_select != null;
    const count = commands.named(list.count, placed.content.height);
    const first = list.firstShown(highlight, placed.content.height);
    self.first = first;
    const targets = try ctx.arena.alloc(Hover.Rect, if (interactive) count else 0);
    for (targets, 0..) |*rect, index| rect.* = placed.row(index);
    self.hover.targets = targets;
    const description_column = descriptionColumn(list, bounds.width(), self.caps.width);
    const selected_style = widget_style.of(self.caps, .{ .background = .selection });
    const selected_matched = widget_style.of(self.caps, .{ .bold = true, .background = .selection });
    for (list.shown()[first..][0..count], first..) |entry, index| {
        const rect = placed.row(index - first);
        const look = lit.row(.{ .live = .{ .cursor = if (index == highlight) .enter else .none, .hovered = interactive and self.hover.contains(rect) } });
        const ink = self.rowInk(look, .{ .style = selected_style, .matched = selected_matched });
        const start = @as(usize, @intCast(rect.row)) * width + @as(usize, @intCast(rect.col));
        if (look == .cursor or look == .hover) @memset(surface.buffer[start..][0..rect.width], .{ .style = ink.style });
        const line = body.child(.{ .x_off = @intCast(bounds.start), .y_off = @intCast(index - first), .width = bounds.width(), .height = 1 });
        const name_width = line.gwidth(entry.shown);
        const cut = text_cut.fit(entry.shown, bounds.width(), .head, .of(self.caps.unicode), self.caps.width);
        try printMarks(ctx.arena, line, try cut.text(ctx.arena), cut.kept.len, entry.matches.name, ink.style, ink.matched);
        const column = @max(description_column, @as(usize, name_width) + description_gap);
        if (entry.description.len != 0 and column < bounds.width()) {
            const source_span: ?overview.ByteSpan = if (entry.matches.description) |mark| .{ .start = mark.start, .len = mark.len } else null;
            const fitted = try overview.fittedMarked(ctx.arena, self.caps, entry.description, bounds.width() - column, .head, source_span);
            const span: ?commands.Span = if (fitted.span) |mark| .{ .start = mark.start, .len = mark.len } else null;
            printMarked(line.child(.{ .x_off = @intCast(column) }), fitted.piece.bytes, span, ink.style, ink.matched);
        }
    }
    if (count < list.count and count < placed.content.height) {
        const label = try std.fmt.allocPrint(ctx.arena, commands.more, .{list.count - count});
        _ = body.child(.{ .x_off = @intCast(bounds.start), .y_off = @intCast(count), .width = bounds.width(), .height = 1 }).printSegment(.{ .text = label, .style = self.quiet }, .{ .wrap = .none });
    }
    return surface;
}

fn descriptionColumn(list: *const commands.List, width: u16, method: vaxis.gwidth.Method) usize {
    const ordinary_limit = commands.conversation.description_column;
    var shortest: usize = ordinary_limit;
    var widest: usize = 0;
    for (list.shown()) |entry| {
        if (entry.description.len == 0) continue;
        const after_name = @as(usize, vaxis.gwidth.gwidth(entry.shown, method)) + description_gap;
        if (after_name > ordinary_limit) continue;
        shortest = @min(shortest, after_name);
        widest = @max(widest, after_name);
    }
    if (widest == 0) return 0;
    const preferred = list.column orelse widest;
    return @max(shortest, @min(preferred, width -| preferred));
}

fn printMarks(arena: std.mem.Allocator, line: vaxis.Window, text: []const u8, marked_len: usize, marked: fuzzy.Marked, plain: vaxis.Style, strong: vaxis.Style) !void {
    var segments: std.ArrayList(vaxis.Segment) = .empty;
    var run_start: usize = 0;
    var run_bold = false;
    var clusters = vaxis.unicode.graphemeIterator(text);
    while (clusters.next()) |cluster| {
        const end = @min(cluster.start + cluster.len, marked_len);
        var bold = false;
        for (@min(cluster.start, end)..end) |at| bold = bold or marked.isSet(at);
        if (bold == run_bold) continue;
        if (cluster.start > run_start) try segments.append(arena, .{ .text = text[run_start..cluster.start], .style = if (run_bold) strong else plain });
        run_start = cluster.start;
        run_bold = bold;
    }
    try segments.append(arena, .{ .text = text[run_start..], .style = if (run_bold) strong else plain });
    _ = line.print(segments.items, .{ .wrap = .none });
}

fn printMarked(line: vaxis.Window, text: []const u8, span: ?commands.Span, plain: vaxis.Style, strong: vaxis.Style) void {
    const mark = span orelse {
        _ = line.printSegment(.{ .text = text, .style = plain }, .{ .wrap = .none });
        return;
    };
    var start = @min(mark.start, text.len);
    var end = @min(mark.start + mark.len, text.len);
    if (start == end) {
        _ = line.printSegment(.{ .text = text, .style = plain }, .{ .wrap = .none });
        return;
    }
    var clusters = vaxis.unicode.graphemeIterator(text);
    while (clusters.next()) |cluster| {
        if (cluster.start >= end) break;
        if (cluster.start + cluster.len <= start) continue;
        start = @min(start, cluster.start);
        end = @max(end, cluster.start + cluster.len);
    }
    _ = line.print(&.{
        .{ .text = text[0..start], .style = plain },
        .{ .text = text[start..end], .style = strong },
        .{ .text = text[end..], .style = plain },
    }, .{ .wrap = .none });
}

test "Palette keeps the selected command visible at one row and hides closed or clipped choices" {
    var menu: slash_menu.Menu = .{ .shown = commands.Shown.next(null, 7, commands.conversation.listedForTests()) };
    const shown = &menu.shown.?;
    shown.highlight = shown.list.count - 1;
    var palette: Self = .{ .menu = &menu, .frame = .{ .ranked = shown } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 1 }, .cell_size = .{} };
    const surface = try palette.widget().draw(ctx);
    try std.testing.expectEqual(.drawn, shown.seen);
    try std.testing.expectEqual(shown.pick(shown.highlight), menu.drawnPick().?);
    try std.testing.expectEqual(@as(u16, 1), surface.size.height);
    try std.testing.expectEqual(widget_style.of(palette.caps, .{ .background = .selection }), surface.readCell(0, 0).style);
    var text: [80]u8 = undefined;
    var used: usize = 0;
    for (surface.buffer) |cell| {
        if (cell.char.grapheme.len == 0) continue;
        @memcpy(text[used..][0..cell.char.grapheme.len], cell.char.grapheme);
        used += cell.char.grapheme.len;
    }
    try std.testing.expect(std.mem.startsWith(u8, text[0..used], "  ") and std.mem.startsWith(u8, text[2..used], shown.list.entries[shown.highlight].shown));
    const clipped = try palette.widget().draw(ctx.withConstraints(.{}, .{ .width = 2, .height = 1 }));
    try std.testing.expectEqual(@as(usize, 0), clipped.buffer.len);
    try std.testing.expectEqual(.hidden, shown.seen);
    try std.testing.expectEqual(null, menu.drawnPick());
    shown.close();
    const closed = try palette.widget().draw(ctx);
    try std.testing.expectEqual(@as(usize, 0), closed.buffer.len);
    try std.testing.expectEqual(.closed, shown.seen);
    try std.testing.expectEqual(null, menu.drawnPick());
}

test "Palette hover is transient and clicks activate only visible command rows" {
    const Selected = struct {
        index: ?usize = null,
        revision: ?u64 = null,
        fn select(raw: *anyopaque, _: *vxfw.EventContext, pressed: commands.Shown.Pick) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.index = pressed.index;
            self.revision = pressed.revision;
        }
    };
    var selected: Selected = .{};
    var menu: slash_menu.Menu = .{ .shown = commands.Shown.next(null, 7, commands.conversation.listedForTests()) };
    const shown = &menu.shown.?;
    var palette: Self = .{ .menu = &menu, .frame = .{ .ranked = shown }, .userdata = &selected, .on_select = Selected.select, .style = .{ .fg = .{ .index = 3 } } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const draw_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 5 }, .cell_size = .{} };
    const initial = try palette.widget().draw(draw_ctx);
    try std.testing.expect(!initial.readCell(2, 1).style.reverse);
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    try palette.widget().handleEvent(&ctx, .mouse_enter);
    const motion: vaxis.Mouse = .{ .row = 1, .col = 2, .button = .none, .mods = .{}, .type = .motion };
    try palette.widget().handleEvent(&ctx, .{ .mouse = motion });
    const hovered = try palette.widget().draw(draw_ctx);
    try std.testing.expect(!hovered.readCell(2, 1).style.reverse);
    try std.testing.expectEqual(vaxis.Style.Underline.single, hovered.readCell(2, 1).style.ul_style);
    try std.testing.expectEqual(widget_style.of(palette.caps, .{ .background = .selection }), hovered.readCell(2, 0).style);
    try std.testing.expectEqual(palette.style.fg, hovered.readCell(2, 1).style.fg);
    palette.hover_style = .{ .bg = .{ .index = 5 } };
    const coloured = try palette.widget().draw(draw_ctx);
    for (0..80) |col| try std.testing.expectEqual(vaxis.Color{ .index = 5 }, coloured.readCell(@intCast(col), 1).style.bg);
    try std.testing.expectEqual(widget_style.of(palette.caps, .{ .background = .selection }), coloured.readCell(2, 0).style);
    try std.testing.expectEqual(@as(usize, 0), shown.highlight);
    try std.testing.expect(selected.index == null);
    try std.testing.expectEqual(vaxis.Mouse.Shape.pointer, ctx.cmds.items[ctx.cmds.items.len - 1].set_mouse_shape);
    var press = motion;
    press.button = .left;
    press.type = .press;
    try palette.widget().handleEvent(&ctx, .{ .mouse = press });
    try std.testing.expectEqual(@as(?usize, 1), selected.index);
    shown.revision = 8;
    try palette.widget().handleEvent(&ctx, .{ .mouse = press });
    try std.testing.expectEqual(@as(?u64, 7), selected.revision);
    shown.revision = 7;
    try palette.widget().handleEvent(&ctx, .mouse_leave);
    const left = try palette.widget().draw(draw_ctx);
    try std.testing.expectEqual(initial.readCell(2, 1).style, left.readCell(2, 1).style);
    try std.testing.expectEqual(vaxis.Mouse.Shape.default, ctx.cmds.items[ctx.cmds.items.len - 1].set_mouse_shape);
    shown.highlight = shown.list.count - 1;
    _ = try palette.widget().draw(draw_ctx.withConstraints(.{}, .{ .width = 80, .height = 1 }));
    press.row = 0;
    try palette.widget().handleEvent(&ctx, .{ .mouse = press });
    try std.testing.expectEqual(@as(?usize, shown.highlight), selected.index);
    selected.index = null;
    _ = try palette.widget().draw(draw_ctx.withConstraints(.{}, .{ .width = 2, .height = 1 }));
    try palette.widget().handleEvent(&ctx, .{ .mouse = press });
    try std.testing.expect(selected.index == null);
    palette.on_select = null;
    _ = try palette.widget().draw(draw_ctx);
    try std.testing.expectEqual(@as(usize, 0), palette.hover.targets.len);
    shown.close();
    _ = try palette.widget().draw(draw_ctx);
    try palette.widget().handleEvent(&ctx, .{ .mouse = press });
    try std.testing.expect(selected.index == null);
}

test "SUI-246 the command list lights rows by lit.row" {
    const Select = struct {
        fn select(_: *anyopaque, _: *vxfw.EventContext, _: commands.Shown.Pick) !void {}
    };
    var menu: slash_menu.Menu = .{ .shown = commands.Shown.next(null, 7, commands.conversation.listedForTests()) };
    const shown = &menu.shown.?;
    var palette: Self = .{ .menu = &menu, .frame = .{ .ranked = shown }, .on_select = Select.select, .style = .{ .fg = .{ .index = 3 } } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 4 }, .cell_size = .{} };
    const selection = widget_style.of(palette.caps, .{ .background = .selection });
    const tinted = Hover.look(palette.style, palette.hover_style);
    for (0..3) |highlight| {
        shown.highlight = highlight;
        for ([_]?usize{ null, 0, 1, 2 }) |pointed| {
            var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
            try palette.hover.handleEvent(&events, if (pointed) |row| .{ .mouse = .{ .col = 2, .row = @intCast(row), .button = .none, .mods = .{}, .type = .motion } } else .mouse_leave);
            const surface = try palette.widget().draw(ctx);
            for (0..3) |row| {
                const want = if (row == highlight) selection else if (pointed == row) tinted else palette.style;
                try std.testing.expectEqual(want, surface.readCell(2, @intCast(row)).style);
            }
        }
    }
}

test "Palette selection uses the shared ink wash for plain and matching cells in every skin and depth" {
    const Select = struct {
        fn select(_: *anyopaque, _: *vxfw.EventContext, _: commands.Shown.Pick) !void {}
    };
    for ([_]?overview.Rgb{ .{ 255, 255, 255 }, null }) |terminal| {
        for ([_]Caps.Depth{ .direct, .indexed, .none }) |depth| for ([_]bool{ true, false }) |unicode| {
            const caps: Caps = .{ .background = terminal, .depth = depth, .unicode = unicode };
            var menu: slash_menu.Menu = .{ .shown = commands.Shown.next(null, 1, commands.conversation.listedForTests()) };
            const shown = &menu.shown.?;
            shown.list.count = 2;
            shown.list.entries[0].description = "retained description";
            shown.list.entries[0].matches = .{ .description = .{ .start = 0, .len = 2 } };
            shown.list.entries[0].matches.name.setRangeValue(.{ .start = 1, .end = 4 }, true);
            var palette: Self = .{ .menu = &menu, .frame = .{ .ranked = shown }, .on_select = Select.select };
            palette.present(.{ .caps = caps, .frame = .{ .ranked = shown } });
            try std.testing.expectEqual(widget_style.of(caps, .{}), palette.style);
            try std.testing.expectEqual(widget_style.of(caps, .{ .colour = .quiet }), palette.quiet);
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 4 }, .cell_size = .{} };
            const plain = widget_style.of(caps, .{ .background = .selection });
            const strong = widget_style.of(caps, .{ .bold = true, .background = .selection });
            const column = commands.conversation.description_column;
            for ([_]i17{ 0, 1 }) |pointed| {
                var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
                try palette.hover.handleEvent(&events, .{ .mouse = .{ .col = 2, .row = @intCast(pointed), .button = .none, .mods = .{}, .type = .motion } });
                const surface = try palette.widget().draw(ctx);
                for (0..80) |col| {
                    const marked = (col >= 3 and col < 6) or (col >= column + 2 and col < column + 4);
                    try std.testing.expectEqual(if (marked) strong else plain, surface.readCell(@intCast(col), 0).style);
                }
                try std.testing.expectEqual(depth == .none, surface.readCell(2, 0).style.reverse);
                const other = if (pointed == 1) Hover.look(palette.style, palette.hover_style) else palette.style;
                try std.testing.expectEqual(other, surface.readCell(2, 1).style);
            }
        };
    }
}

test "Palette renders every chat command and description in the same normal style" {
    const cases = .{
        .{ commands.conversation, &[_][]const u8{ "/archive", "/clear", "/copy", "/effort", "/mcp", "/model", "/new", "/pin", "/reload-skills", "/reload-tools", "/rename", "/requests", "/result", "/setup", "/unarchive", "/unpin" } },
    };
    const descriptions = [_][]const u8{ "", "start a new chat", "copy the last answer", "", "manage MCP servers", "", "start a new chat", "", "", "", "", "recover a lost request", "show a saved answer", "defaults for new chats", "restore this chat", "" };
    inline for (cases) |case| {
        var menu: slash_menu.Menu = .{ .shown = commands.Shown.next(null, 1, case[0].listedForTests()) };
        const shown = &menu.shown.?;
        var palette: Self = .{ .menu = &menu, .frame = .{ .ranked = shown } };
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 24 }, .cell_size = .{} };
        const surface = try palette.widget().draw(ctx);
        try std.testing.expectEqual(case[1].len, surface.size.height);
        for (case[1], 0..) |expected, row| {
            var text: [256]u8 = undefined;
            var used: usize = 0;
            for (surface.buffer[row * 80 + 2 ..][0..76]) |cell| {
                @memcpy(text[used..][0..cell.char.grapheme.len], cell.char.grapheme);
                used += cell.char.grapheme.len;
            }
            const line = std.mem.trimEnd(u8, text[0..used], " ");
            try std.testing.expect(std.mem.startsWith(u8, line, expected));
            try std.testing.expectEqualStrings(descriptions[row], shown.list.entries[row].description);
            if (descriptions[row].len == 0) try std.testing.expectEqualStrings(expected, line);
            if (descriptions[row].len != 0) {
                const column = commands.conversation.description_column;
                try std.testing.expectEqualStrings(descriptions[row], line[column..]);
                for (line[expected.len..column]) |byte| try std.testing.expectEqual(@as(u8, ' '), byte);
            }
            if (shown.list.entries[row].description.len != 0) {
                try std.testing.expect(!surface.readCell(0, @intCast(row)).style.dim);
                try std.testing.expectEqual(surface.readCell(0, @intCast(row)).style, surface.readCell(@intCast(commands.conversation.description_column + 2), @intCast(row)).style);
            }
        }
    }
}

test "Palette description clipping ends with the list row ellipsis at every width and selection" {
    const description = "Verify the project and review the implementation";
    for ([_]bool{ true, false }) |unicode| {
        for (0..2) |selected| {
            for (0..81) |width| {
                var menu: slash_menu.Menu = .{ .shown = commands.Shown.next(null, 1, commands.conversation.listedForTests()) };
                const shown = &menu.shown.?;
                shown.list.count = 2;
                shown.highlight = selected;
                for (shown.list.entries[0..2]) |*entry| entry.description = description;
                var palette: Self = .{ .menu = &menu, .frame = .{ .ranked = shown }, .caps = .{ .unicode = unicode, .width = .unicode } };
                var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
                defer arena.deinit();
                const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = @intCast(width), .height = 2 }, .cell_size = .{} };
                const surface = try palette.widget().draw(ctx);
                try std.testing.expect(surface.size.width <= width);
                for (0..2) |row| {
                    const after_name: usize = if (row == 0) 10 else 8;
                    const column = @max(after_name, @min(16, width -| 20));
                    const room = width -| 4 -| column;
                    if (room == 0) continue;
                    const clipped = description.len > room;
                    const mark_cells: usize = if (!clipped) 0 else if (unicode) 1 else @min(3, room);
                    const kept = @min(description.len, room - mark_cells);
                    for (description[0..kept], 0..) |byte, index| {
                        const cell = surface.readCell(@intCast(column + 2 + index), @intCast(row));
                        try std.testing.expectEqualStrings(&.{byte}, cell.char.grapheme);
                        try std.testing.expect(!cell.style.dim);
                        try std.testing.expectEqual(if (row == selected) widget_style.of(palette.caps, .{ .background = .selection }) else palette.style, cell.style);
                    }
                    for (0..mark_cells) |at| {
                        const cell = surface.readCell(@intCast(column + 2 + kept + at), @intCast(row));
                        try std.testing.expectEqualStrings(if (unicode) "…" else ".", cell.char.grapheme);
                        try std.testing.expect(!cell.style.dim);
                        try std.testing.expectEqual(if (row == selected) widget_style.of(palette.caps, .{ .background = .selection }) else palette.style, cell.style);
                    }
                }
            }
        }
    }
}

test "Palette description fitting keeps whole wide and combining clusters" {
    const cases = [_]struct { text: []const u8, room: u16, expected: []const u8, unicode: bool = true, query: ?[]const u8 = null, bold: bool = false }{
        .{ .text = "archive this chat", .room = 8, .expected = "archive…" },
        .{ .text = "archive this chat", .room = 1, .expected = "…" },
        .{ .text = "archive this chat", .room = 17, .expected = "archive this chat" },
        .{ .text = "界ab界c", .room = 6, .expected = "界ab…" },
        .{ .text = "e\u{301}clair", .room = 5, .expected = "e\u{301}cla…", .query = "e", .bold = true },
        .{ .text = "e\u{301}clair", .room = 1, .expected = "…", .query = "e" },
        .{ .text = "abcd e", .room = 4, .expected = "abc…", .query = "e" },
        .{ .text = "archive this chat", .room = 8, .expected = "archi...", .unicode = false },
        .{ .text = "界abcd", .room = 3, .expected = "...", .unicode = false },
        .{ .text = "", .room = 1, .expected = "" },
    };
    for (std.enums.values(vaxis.gwidth.Method)) |method| {
        for (cases) |case| {
            var menu: slash_menu.Menu = .{ .shown = commands.Shown.next(null, 1, commands.conversation.listedForTests()) };
            const shown = &menu.shown.?;
            shown.list.count = 1;
            shown.list.column = null;
            shown.list.entries[0].description = case.text;
            if (case.query) |query| shown.list.entries[0].matches = @import("skill_completion.zig").match(query, "archive", case.text).?.spans;
            const column: usize = 10;
            const width: u16 = @intCast(column + case.room + 4);
            var palette: Self = .{ .menu = &menu, .frame = .{ .ranked = shown }, .caps = .{ .unicode = case.unicode, .width = method } };
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 1 }, .cell_size = .{} };
            const surface = try palette.widget().draw(ctx);
            var text: std.Io.Writer.Allocating = .init(arena.allocator());
            var col: usize = column + 2;
            while (col < width - 2) {
                const cell = surface.readCell(@intCast(col), 0);
                try std.testing.expect(col + cell.char.width <= width);
                try text.writer.writeAll(cell.char.grapheme);
                col += @max(1, cell.char.width);
            }
            try std.testing.expectEqualStrings(case.expected, std.mem.trimEnd(u8, text.written(), " "));
            if (case.query != null) try std.testing.expectEqual(case.bold, surface.readCell(@intCast(column + 2), 0).style.bold);
        }
    }
}

test "Palette panel keeps every selected row visible across tiny bounds budgets and terminal capabilities" {
    const Select = struct {
        fn select(_: *anyopaque, _: *vxfw.EventContext, _: commands.Shown.Pick) !void {}
    };
    for ([_]bool{ false, true }) |unicode| {
        for (0..14) |width_index| {
            const width: u16 = if (width_index == 13) 80 else @intCast(width_index);
            for (0..13) |height| for (0..13) |budget| {
                var menu: slash_menu.Menu = .{ .shown = commands.Shown.next(null, 7, commands.conversation.listedForTests()) };
                const shown = &menu.shown.?;
                for (0..shown.list.count) |selected| {
                    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
                    defer arena.deinit();
                    shown.highlight = selected;
                    const caps: Caps = .{ .unicode = unicode, .depth = .none, .width = .unicode };
                    var palette: Self = .{ .menu = &menu, .frame = .{ .ranked = shown }, .on_select = Select.select };
                    palette.present(.{ .caps = caps, .max_height = @intCast(budget), .frame = .{ .ranked = shown } });
                    const surface = try palette.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = @intCast(height) }, .cell_size = .{} });
                    const available = @min(height, budget);
                    if (width <= 2 or available == 0) {
                        try std.testing.expectEqual(.hidden, shown.seen);
                        try std.testing.expectEqual(@as(usize, 0), surface.buffer.len);
                        try std.testing.expectEqual(@as(usize, 0), palette.hover.targets.len);
                        continue;
                    }
                    const inset: u16 = 0;
                    const top: u16 = 0;
                    const body = @min(shown.list.count, available - 2 * top);
                    const count = if (shown.list.count <= body) body else if (body >= 2) body - 1 else body;
                    try std.testing.expectEqual(.drawn, shown.seen);
                    try std.testing.expectEqual(width, surface.size.width);
                    try std.testing.expectEqual(body + 2 * top, surface.size.height);
                    try std.testing.expectEqual(count, palette.hover.targets.len);
                    try std.testing.expect(palette.first <= selected and selected < palette.first + count);
                    const row = top + selected - palette.first;
                    for (inset..width - inset) |col| {
                        const cell = surface.readCell(@intCast(col), @intCast(row));
                        try std.testing.expect(cell.style.reverse);
                        try std.testing.expect(!cell.style.dim and !cell.style.bold);
                        try std.testing.expectEqual(vaxis.Color.default, cell.style.fg);
                        try std.testing.expectEqual(vaxis.Color.default, cell.style.bg);
                    }
                    if (width - 2 * inset >= 5) {
                        const first = surface.readCell(inset + 2, @intCast(row)).char.grapheme;
                        try std.testing.expect(std.mem.eql(u8, "/", first) or std.mem.eql(u8, if (unicode) "…" else ".", first));
                    }
                    for (0..surface.size.height) |panel_row| for (0..width) |col| {
                        const cell = surface.readCell(@intCast(col), @intCast(panel_row));
                        const expected_style = if (panel_row == row) widget_style.of(caps, .{ .background = .selection }) else palette.style;
                        try std.testing.expectEqual(expected_style.bg, cell.style.bg);
                        try std.testing.expectEqual(expected_style.reverse, cell.style.reverse);
                        for ([_][]const u8{ "┌", "┐", "└", "┘", "│" }) |border|
                            try std.testing.expect(!std.mem.eql(u8, border, cell.char.grapheme));
                    };
                    for (palette.hover.targets, 0..) |rect, index| {
                        try std.testing.expectEqual(@as(i17, @intCast(top + index)), rect.row);
                        try std.testing.expectEqual(inset, rect.col);
                        try std.testing.expectEqual(width - 2 * inset, rect.width);
                        try std.testing.expectEqual(@as(u16, 1), rect.height);
                    }
                }
            };
        }
    }
}

test "Palette full-width rows activate and overflow consumes clicks" {
    const Selected = struct {
        pick: ?commands.Shown.Pick = null,
        fn select(raw: *anyopaque, _: *vxfw.EventContext, pick: commands.Shown.Pick) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.pick = pick;
        }
    };
    for ([_]bool{ false, true }) |unicode| for ([_]u16{ 140, 46 }) |width| {
        var selected: Selected = .{};
        var menu: slash_menu.Menu = .{ .shown = commands.Shown.next(null, 7, commands.conversation.listedForTests()) };
        const shown = &menu.shown.?;
        shown.highlight = shown.list.count - 1;
        var palette: Self = .{ .menu = &menu, .frame = .{ .ranked = shown }, .caps = .{ .unicode = unicode }, .userdata = &selected, .on_select = Selected.select };
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const surface = try palette.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 5 }, .cell_size = .{} });
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        shown.move(false);
        for (0..surface.size.height) |row| for (0..surface.size.width) |col| {
            selected.pick = null;
            ctx.consume_event = false;
            try palette.widget().handleEvent(&ctx, .{ .mouse = .{ .row = @intCast(row), .col = @intCast(col), .button = .left, .type = .press, .mods = .{} } });
            try std.testing.expect(ctx.consume_event);
            const named_row = row < 4;
            try std.testing.expectEqual(named_row, palette.hover.pointing);
            if (named_row) {
                try std.testing.expectEqual(palette.first + row, selected.pick.?.index);
                try std.testing.expectEqual(@as(u64, 7), selected.pick.?.revision);
            } else try std.testing.expectEqual(null, selected.pick);
        };
        const label = "12 more";
        for (label, 0..) |byte, col| {
            const cell = surface.readCell(@intCast(col + 2), 4);
            try std.testing.expectEqualStrings(&.{byte}, cell.char.grapheme);
            try std.testing.expectEqual(palette.quiet, cell.style);
        }
        for (2 + label.len..width) |col| try std.testing.expectEqualStrings(" ", surface.readCell(@intCast(col), 4).char.grapheme);
        try std.testing.expectEqual(palette.quiet, surface.readCell(2, 4).style);
    };
}

test "Palette publishes menu picks and keeps the drawn identity across wheel movement" {
    const Selected = struct {
        pick: ?commands.Shown.Pick = null,
        fn select(raw: *anyopaque, _: *vxfw.EventContext, pick: commands.Shown.Pick) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.pick = pick;
        }
    };
    var selected: Selected = .{};
    var menu: slash_menu.Menu = .{ .shown = commands.Shown.nextOf(null, 7, 23, commands.conversation.listedForTests()) };
    const shown = &menu.shown.?;
    var palette: Self = .{ .menu = &menu, .frame = .{ .ranked = shown }, .userdata = &selected, .on_select = Selected.select };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const draw_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 5 }, .cell_size = .{} };
    _ = try palette.widget().draw(draw_ctx);
    const drawn = menu.drawnPick().?;
    try std.testing.expectEqual(commands.Shown.Pick{ .index = 0, .revision = 7, .source = 23 }, drawn);
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    try palette.widget().handleEvent(&ctx, .{ .mouse = .{ .button = .wheel_down, .type = .press, .mods = .{}, .row = 0, .col = 2 } });
    try std.testing.expectEqual(@as(usize, 1), shown.highlight);
    try std.testing.expectEqual(drawn, menu.drawnPick().?);
    try palette.widget().handleEvent(&ctx, .{ .mouse = .{ .button = .left, .type = .press, .mods = .{}, .row = 0, .col = 2 } });
    try std.testing.expectEqual(drawn, selected.pick.?);
    _ = try palette.widget().draw(draw_ctx);
    try std.testing.expectEqual(shown.pick(1), menu.drawnPick().?);
    _ = try palette.widget().draw(draw_ctx.withConstraints(.{}, .{ .width = 2, .height = 5 }));
    try std.testing.expectEqual(null, menu.drawnPick());
    menu = .{};
    selected.pick = null;
    try palette.widget().handleEvent(&ctx, .{ .mouse = .{ .button = .left, .type = .press, .mods = .{}, .row = 0, .col = 2 } });
    try std.testing.expectEqual(null, selected.pick);
}
