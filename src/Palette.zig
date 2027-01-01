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
    self.hover.targets = &.{};
    if (frame.frame == .ranked) self.menu.drew(0, frame.frame);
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
    const surface = try self.paint(ctx, frame);
    self.menu.drew(surface.size.height, frame);
    return surface;
}

fn paint(self: *Self, ctx: vxfw.DrawContext, frame: slash_menu.Frame) std.mem.Allocator.Error!vxfw.Surface {
    const rows = switch (frame) {
        .ranked => |shown| shown.rows(),
        .waiting => |pending| pending.rows,
    };
    const width = ctx.max.width.?;
    const bounds = RowInset.bounds(width);
    const height: u16 = if (bounds.width() == 0) 0 else @intCast(@min(rows, self.max_height, ctx.max.height.?));
    if (height == 0) return .empty(self.widget());
    const surface = try vxfw.Surface.init(ctx.cell_arena, self.widget(), .{ .width = width, .height = height });
    @memset(surface.buffer, .{ .style = self.style });
    var screen: vaxis.Screen = undefined;
    const window = surface.window(ctx.withWidthMethod(self.caps.width), &screen);
    const content = window.child(.{ .x_off = bounds.start, .width = bounds.width() });
    const list, const highlight = switch (frame) {
        .ranked => |shown| .{ @as(*const commands.List, &shown.list), shown.highlight },
        .waiting => |pending| if (pending.preview) |preview| .{ &preview.list, preview.highlight } else {
            const text = glyphs.text(self.caps.unicode, "Loading skills…");
            _ = content.child(.{ .height = 1 }).printSegment(.{ .text = text, .style = self.quiet }, .{ .wrap = .none });
            return surface;
        },
    };
    const interactive = frame == .ranked and self.on_select != null;
    const count = commands.named(list.count, height);
    const first = list.firstShown(highlight, height);
    const targets = try ctx.arena.alloc(Hover.Rect, if (interactive) count else 0);
    const description_column = descriptionColumn(list, content.width, self.caps.width);
    const selected_style = widget_style.of(self.caps, .{ .background = .selection });
    const selected_matched = widget_style.of(self.caps, .{ .bold = true, .background = .selection });
    for (list.shown()[first..][0..count], 0..) |entry, row| {
        const rect: Hover.Rect = .{ .row = @intCast(row), .width = width };
        if (interactive) targets[row] = rect;
        const look = lit.row(.{ .live = .{ .cursor = if (first + row == highlight) .enter else .none, .hovered = interactive and self.hover.contains(rect) } });
        const ink = self.rowInk(look, .{ .style = selected_style, .matched = selected_matched });
        if (look == .cursor or look == .hover) @memset(surface.buffer[row * width ..][0..rect.width], .{ .style = ink.style });
        const line = content.child(.{ .y_off = rect.row, .height = 1 });
        const name_width = line.gwidth(entry.shown);
        const cut = text_cut.fit(entry.shown, line.width, .head, .of(self.caps.unicode), self.caps.width);
        try printMarks(ctx.arena, line, try cut.text(ctx.arena), cut.kept.len, entry.matches.name, ink.style, ink.matched);
        const column = @max(description_column, @as(usize, name_width) + description_gap);
        if (entry.description.len != 0 and column < line.width) {
            const source_span: ?overview.ByteSpan = if (entry.matches.description) |mark| .{ .start = mark.start, .len = mark.len } else null;
            const fitted = try overview.fittedMarked(ctx.arena, self.caps, entry.description, line.width - column, .head, source_span);
            const span: ?commands.Span = if (fitted.span) |mark| .{ .start = mark.start, .len = mark.len } else null;
            printMarked(line.child(.{ .x_off = @intCast(column) }), fitted.piece.bytes, span, ink.style, ink.matched);
        }
    }
    if (count < list.count and count < height) {
        const label = try std.fmt.allocPrint(ctx.arena, commands.more, .{list.count - count});
        _ = content.child(.{ .y_off = @intCast(count), .height = 1 }).printSegment(.{ .text = label, .style = self.quiet }, .{ .wrap = .none });
    }
    self.first = first;
    self.hover.targets = targets;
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

const Selection = struct {
    pick: ?slash_menu.Pick = null,

    fn select(raw: *anyopaque, _: *vxfw.EventContext, pick: slash_menu.Pick) !void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        try std.testing.expectEqual(null, self.pick);
        self.pick = pick;
    }

    fn press(self: *@This(), target: vxfw.Widget, ctx: *vxfw.EventContext, col: usize, row: usize) !?slash_menu.Pick {
        self.pick = null;
        ctx.consume_event = false;
        try target.handleEvent(ctx, .{ .mouse = .{ .row = @intCast(row), .col = @intCast(col), .button = .left, .type = .press, .mods = .{} } });
        try std.testing.expect(ctx.consume_event);
        return self.pick;
    }
};

fn rowText(arena: std.mem.Allocator, surface: vxfw.Surface, row: usize) ![]const u8 {
    var text: std.Io.Writer.Allocating = .init(arena);
    for (0..surface.size.width) |col| try text.writer.writeAll(surface.readCell(col, row).char.grapheme);
    return std.mem.trimEnd(u8, text.written(), " ");
}

test "Palette offers a choice only with visible ink and restores it after regrowth" {
    const source: slash_menu.Source = .{ .requests = .{ .revision = 7, .source = 1, .list = commands.conversation.listedForTests() } };
    for ([_]bool{ true, false }) |unicode| {
        var menu: slash_menu.Menu = .{};
        var selected: Selection = .{};
        var palette: Self = .{ .menu = &menu, .userdata = &selected, .on_select = Selection.select };
        const shown = menu.frame(source).?.ranked;
        shown.highlight = 1;
        const pick = shown.pick(1);
        for ([_]u16{ 40, 5, 4, 3, 2, 1, 0, 3, 4, 5, 40 }) |width| {
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
            palette.present(.{ .caps = .{ .unicode = unicode, .depth = .none }, .frame = menu.frame(source).? });
            const surface = try palette.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 4 }, .cell_size = .{} });
            const expected: ?slash_menu.Pick = if (RowInset.contentWidth(width) == 0) null else pick;
            const clicked = try selected.press(palette.widget(), &events, 0, 1);
            const enter = menu.accepting(source, .enter);
            const tab = menu.accepting(source, .{ .pick = pick });
            try std.testing.expectEqual(expected, menu.drawnPick());
            try std.testing.expectEqual(expected, clicked);
            try std.testing.expectEqual(expected, if (enter) |taken| taken.pick else null);
            try std.testing.expectEqual(expected, if (tab) |taken| taken.pick else null);
            if (expected == null) {
                try std.testing.expectEqual(0, surface.size.height);
                continue;
            }
            try std.testing.expect(surface.readCell(0, 1).style.reverse);
            const text = std.mem.trimStart(u8, try rowText(arena.allocator(), surface, 1), " ");
            if (RowInset.contentWidth(width) == 1) {
                try std.testing.expectEqualStrings(if (unicode) "…" else ".", text);
            } else try std.testing.expectEqualStrings(source.requests.list.entries[1].shown, std.mem.sliceTo(text, ' '));
        }
    }
}

test "Palette clicks keep the drawn command option when an edit puts another choice in its row" {
    var menu: slash_menu.Menu = .{};
    var selected: Selection = .{};
    var palette: Self = .{ .menu = &menu, .userdata = &selected, .on_select = Selection.select };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 40, .height = 2 }, .cell_size = .{} };
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    const first: slash_menu.Source = .{ .draft = .{ .bytes = "/copy ", .caret = "/copy ".len, .revision = 7, .skills = &.{} } };
    palette.present(.{ .caps = .{}, .frame = menu.frame(first).? });
    const before = try palette.widget().draw(ctx);
    try std.testing.expectEqualStrings("code", std.mem.trimStart(u8, try rowText(arena.allocator(), before, 0), " "));
    const drawn = menu.drawnPick().?;
    try std.testing.expectEqual(drawn, menu.accepting(first, .{ .pick = drawn }).?.pick);

    const edited: slash_menu.Source = .{ .draft = .{ .bytes = "/copy f", .caret = "/copy f".len, .revision = 8, .skills = &.{} } };
    const current = menu.current(edited).?;
    try std.testing.expectEqualStrings("ile", current.completion());
    try std.testing.expectEqual(current.pick(0), menu.accepting(edited, .enter).?.pick);
    const stale = (try selected.press(palette.widget(), &events, RowInset.left, 0)).?;
    try std.testing.expectEqual(drawn, stale);
    try std.testing.expectEqual(null, menu.accepting(edited, .{ .pick = stale }));

    palette.present(.{ .caps = .{}, .frame = menu.frame(edited).? });
    try std.testing.expectEqual(null, try selected.press(palette.widget(), &events, RowInset.left, 0));
    const after = try palette.widget().draw(ctx);
    try std.testing.expectEqualStrings("file", std.mem.trimStart(u8, try rowText(arena.allocator(), after, 0), " "));
    try std.testing.expectEqual(null, menu.accepting(edited, .{ .pick = stale }));
    const fresh = (try selected.press(palette.widget(), &events, RowInset.left, 0)).?;
    const accepted = menu.accepting(edited, .{ .pick = fresh }).?;
    try std.testing.expectEqualStrings("ile", menu.accept(edited, accepted).completion());
}

test "Palette retires the previous choice when the composer skips a draw" {
    const source: slash_menu.Source = .{ .requests = .{ .revision = 7, .source = 1, .list = commands.conversation.listedForTests() } };
    var menu: slash_menu.Menu = .{};
    var selected: Selection = .{};
    var palette: Self = .{ .menu = &menu, .userdata = &selected, .on_select = Selection.select };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 40, .height = 4 }, .cell_size = .{} };
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    const first = menu.frame(source).?;
    first.ranked.highlight = 1;
    const pick = first.ranked.pick(1);
    palette.present(.{ .caps = .{}, .frame = first });
    _ = try palette.widget().draw(ctx);
    try std.testing.expectEqual(pick, (try selected.press(palette.widget(), &events, 0, 1)).?);
    try std.testing.expectEqual(vaxis.Mouse.Shape.pointer, events.cmds.items[0].set_mouse_shape);

    palette.present(.{ .caps = .{}, .frame = menu.frame(source).? });
    try std.testing.expectEqual(null, try selected.press(palette.widget(), &events, 0, 1));
    try std.testing.expectEqual(vaxis.Mouse.Shape.default, events.cmds.items[1].set_mouse_shape);
    try std.testing.expectEqual(null, menu.drawnPick());
    try std.testing.expectEqual(null, menu.accepting(source, .enter));
    try std.testing.expectEqual(null, menu.accepting(source, .{ .pick = pick }));

    palette.present(.{ .caps = .{}, .frame = menu.frame(source).? });
    const restored = try palette.widget().draw(ctx);
    const name = std.mem.trimStart(u8, try rowText(arena.allocator(), restored, 1), " ");
    try std.testing.expectEqualStrings(source.requests.list.entries[1].shown, std.mem.sliceTo(name, ' '));
    try std.testing.expectEqual(pick, menu.drawnPick().?);
    try std.testing.expectEqual(pick, (try selected.press(palette.widget(), &events, 0, 1)).?);
}

test "Palette hover leaves the selection alone and only interactive rows point and click" {
    var selected: Selection = .{};
    var menu: slash_menu.Menu = .{ .shown = commands.Shown.next(null, 7, commands.conversation.listedForTests()) };
    const shown = &menu.shown.?;
    const plain: vaxis.Style = .{ .fg = .{ .index = 3 } };
    var palette: Self = .{ .menu = &menu, .frame = .{ .ranked = shown }, .userdata = &selected, .on_select = Selection.select, .style = plain };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const draw_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 5 }, .cell_size = .{} };
    const initial = try palette.widget().draw(draw_ctx);
    try std.testing.expectEqual(plain, initial.readCell(2, 1).style);
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    try palette.widget().handleEvent(&ctx, .mouse_enter);
    const motion: vxfw.Event = .{ .mouse = .{ .row = 1, .col = 0, .button = .none, .mods = .{}, .type = .motion } };
    try palette.widget().handleEvent(&ctx, motion);
    const hovered = try palette.widget().draw(draw_ctx);
    try std.testing.expectEqual(Hover.underlined(plain), hovered.readCell(2, 1).style);
    try std.testing.expectEqual(initial.readCell(2, 0).style, hovered.readCell(2, 0).style);
    palette.hover_style = .{ .bg = .{ .index = 5 } };
    const coloured = try palette.widget().draw(draw_ctx);
    for (0..80) |col| try std.testing.expectEqual(vaxis.Color{ .index = 5 }, coloured.readCell(col, 1).style.bg);
    try std.testing.expectEqual(initial.readCell(2, 0).style, coloured.readCell(2, 0).style);
    try std.testing.expectEqual(shown.pick(0), menu.drawnPick().?);
    try std.testing.expectEqual(null, selected.pick);
    try std.testing.expectEqual(vaxis.Mouse.Shape.pointer, ctx.cmds.items[ctx.cmds.items.len - 1].set_mouse_shape);
    const pick = shown.pick(1);
    try std.testing.expectEqual(pick, (try selected.press(palette.widget(), &ctx, 0, 1)).?);
    shown.revision += 1;
    try std.testing.expectEqual(pick, (try selected.press(palette.widget(), &ctx, 0, 1)).?);
    try palette.widget().handleEvent(&ctx, .mouse_leave);
    const left = try palette.widget().draw(draw_ctx);
    try std.testing.expectEqual(plain, left.readCell(2, 1).style);
    try std.testing.expectEqual(vaxis.Mouse.Shape.default, ctx.cmds.items[ctx.cmds.items.len - 1].set_mouse_shape);
    palette.on_select = null;
    _ = try palette.widget().draw(draw_ctx);
    ctx.cmds.clearRetainingCapacity();
    try palette.widget().handleEvent(&ctx, motion);
    try std.testing.expectEqual(0, ctx.cmds.items.len);
    try std.testing.expectEqual(null, try selected.press(palette.widget(), &ctx, 0, 1));
    try std.testing.expectEqual(plain, (try palette.widget().draw(draw_ctx)).readCell(2, 1).style);
    palette.on_select = Selection.select;
    shown.close();
    const closed = try palette.widget().draw(draw_ctx);
    try std.testing.expectEqual(0, closed.buffer.len);
    try std.testing.expectEqual(.closed, shown.seen);
    try std.testing.expectEqual(null, menu.drawnPick());
    try std.testing.expectEqual(null, try selected.press(palette.widget(), &ctx, 0, 1));
}

test "SUI-246 the command list lights rows by lit.row" {
    var selected: Selection = .{};
    var menu: slash_menu.Menu = .{ .shown = commands.Shown.next(null, 7, commands.conversation.listedForTests()) };
    const shown = &menu.shown.?;
    const plain: vaxis.Style = .{ .fg = .{ .index = 3 } };
    var palette: Self = .{ .menu = &menu, .frame = .{ .ranked = shown }, .userdata = &selected, .on_select = Selection.select, .style = plain };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 4 }, .cell_size = .{} };
    _ = try palette.widget().draw(ctx);
    const selection = widget_style.of(.{}, .{ .background = .selection });
    for (0..3) |highlight| {
        shown.highlight = highlight;
        for ([_]?usize{ null, 0, 1, 2 }) |pointed| {
            var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
            try palette.widget().handleEvent(&events, if (pointed) |row| .{ .mouse = .{ .col = 2, .row = @intCast(row), .button = .none, .mods = .{}, .type = .motion } } else .mouse_leave);
            const surface = try palette.widget().draw(ctx);
            for (0..3) |row| {
                const want = if (row == highlight) selection else if (pointed == row) Hover.underlined(plain) else plain;
                try std.testing.expectEqual(want, surface.readCell(2, row).style);
            }
        }
    }
}

test "Palette selection uses the shared ink wash for plain and matching cells in every skin and depth" {
    const column = 12;
    var list = sampleList(&.{ "/orchard", "/river", "/bay", "/shore" });
    list.column = column;
    list.entries[0].description = "retained description";
    list.entries[0].matches = .{ .description = .{ .start = 0, .len = 2 } };
    list.entries[0].matches.name.setRangeValue(.{ .start = 1, .end = 4 }, true);
    for ([_]?overview.Rgb{ .{ 255, 255, 255 }, null }) |terminal| {
        for ([_]Caps.Depth{ .direct, .indexed, .none }) |depth| for ([_]bool{ true, false }) |unicode| {
            const caps: Caps = .{ .background = terminal, .depth = depth, .unicode = unicode };
            var menu: slash_menu.Menu = .{ .shown = commands.Shown.next(null, 1, list) };
            var selected: Selection = .{};
            var palette: Self = .{ .menu = &menu, .userdata = &selected, .on_select = Selection.select };
            palette.present(.{ .caps = caps, .frame = .{ .ranked = &menu.shown.? } });
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 3 }, .cell_size = .{} };
            const initial = try palette.widget().draw(ctx);
            const normal = widget_style.of(caps, .{});
            try std.testing.expectEqual(normal, initial.readCell(RowInset.left, 1).style);
            try std.testing.expectEqual(widget_style.of(caps, .{ .colour = .quiet }), initial.readCell(RowInset.left, 2).style);
            const plain = widget_style.of(caps, .{ .background = .selection });
            const strong = widget_style.of(caps, .{ .bold = true, .background = .selection });
            for ([_]i16{ 0, 1 }) |pointed| {
                var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
                try palette.widget().handleEvent(&events, .{ .mouse = .{ .col = 79, .row = pointed, .button = .none, .mods = .{}, .type = .motion } });
                const surface = try palette.widget().draw(ctx);
                for (0..80) |col| {
                    const marked = (col >= RowInset.left + 1 and col < RowInset.left + 4) or (col >= column + RowInset.left and col < column + RowInset.left + 2);
                    try std.testing.expectEqual(if (marked) strong else plain, surface.readCell(col, 0).style);
                }
                try std.testing.expectEqual(depth == .none, surface.readCell(RowInset.left, 0).style.reverse);
                const other = if (pointed == 1) Hover.look(normal, widget_style.of(caps, .{ .background = .hover })) else normal;
                try std.testing.expectEqual(other, surface.readCell(RowInset.left, 1).style);
            }
        };
    }
}

test "Palette renders every listed command with its description aligned in the same style" {
    const list = commands.conversation.listedForTests();
    const column = commands.conversation.description_column;
    var room: usize = 2 * column;
    for (list.shown()) |entry| room = @max(room, column + entry.description.len);
    var menu: slash_menu.Menu = .{ .shown = commands.Shown.next(null, 1, list) };
    var palette: Self = .{ .menu = &menu, .frame = .{ .ranked = &menu.shown.? } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = @intCast(RowInset.left + room + RowInset.right), .height = @intCast(list.count) }, .cell_size = .{} };
    const surface = try palette.widget().draw(ctx);
    try std.testing.expectEqual(list.count, surface.size.height);
    for (list.shown(), 0..) |entry, row| {
        const line = try rowText(arena.allocator(), surface, row);
        const text = std.mem.trimStart(u8, line, " ");
        try std.testing.expectEqual(RowInset.left, line.len - text.len);
        try std.testing.expectEqualStrings(entry.shown, std.mem.sliceTo(text, ' '));
        if (entry.description.len == 0) {
            try std.testing.expectEqualStrings(entry.shown, text);
            continue;
        }
        try std.testing.expect(text.len >= column);
        for (text[entry.shown.len..column]) |byte| try std.testing.expectEqual(@as(u8, ' '), byte);
        try std.testing.expectEqualStrings(entry.description, text[column..]);
        const style = surface.readCell(RowInset.left, row).style;
        try std.testing.expect(!style.dim);
        try std.testing.expectEqual(style, surface.readCell(RowInset.left + column, row).style);
    }
}

fn sampleList(names: []const []const u8) commands.List {
    var list: commands.List = .{ .typed = "", .count = names.len };
    for (names, 0..) |name, i| list.entries[i] = .{ .word = name[1..], .shown = name };
    return list;
}

test "Palette description clipping ends with the list row ellipsis at every width and selection" {
    const description = "Verify the project and review the implementation";
    const preferred = 12;
    var list = sampleList(&.{ "/orchard", "/river" });
    list.column = preferred;
    for (list.entries[0..list.count]) |*entry| entry.description = description;
    for ([_]bool{ true, false }) |unicode| {
        const caps: Caps = .{ .unicode = unicode, .width = .unicode };
        for (0..list.count) |selected| {
            for (0..81) |width| {
                var menu: slash_menu.Menu = .{ .shown = commands.Shown.next(null, 1, list) };
                menu.shown.?.highlight = selected;
                var palette: Self = .{ .menu = &menu };
                palette.present(.{ .caps = caps, .frame = .{ .ranked = &menu.shown.? } });
                var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
                defer arena.deinit();
                const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = @intCast(width), .height = @intCast(list.count) }, .cell_size = .{} };
                const surface = try palette.widget().draw(ctx);
                try std.testing.expect(surface.size.width <= width);
                const available = RowInset.contentWidth(@intCast(width));
                for (list.shown(), 0..) |entry, row| {
                    const column = @max(entry.shown.len + 2, @min(preferred, available -| preferred));
                    const room = available -| column;
                    if (room == 0) continue;
                    const mark = if (description.len > room) glyphs.of(unicode).ellipsis else "";
                    const mark_cells = @min(room, vaxis.gwidth.gwidth(mark, caps.width));
                    const kept = @min(description.len, room - mark_cells);
                    const style = widget_style.of(caps, .{ .background = if (row == selected) .selection else .ground });
                    for (0..kept + mark_cells) |at| {
                        const cell = surface.readCell(RowInset.left + column + at, row);
                        const expected = if (at < kept) description[at..][0..1] else if (unicode) "…" else ".";
                        try std.testing.expectEqualStrings(expected, cell.char.grapheme);
                        try std.testing.expectEqual(style, cell.style);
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
            var list = sampleList(&.{"/orchard"});
            const entry = &list.entries[0];
            entry.description = case.text;
            if (case.query) |query| entry.matches = commands.match(query, entry.word, case.text).?.spans;
            const column = RowInset.left + entry.shown.len + 2;
            const width: u16 = @intCast(column + case.room + RowInset.right);
            var menu: slash_menu.Menu = .{ .shown = commands.Shown.next(null, 1, list) };
            var palette: Self = .{ .menu = &menu, .frame = .{ .ranked = &menu.shown.? }, .caps = .{ .unicode = case.unicode, .width = method } };
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 1 }, .cell_size = .{} };
            const surface = try palette.widget().draw(ctx);
            var text: std.Io.Writer.Allocating = .init(arena.allocator());
            var col = column;
            while (col < width - RowInset.right) {
                const cell = surface.readCell(@intCast(col), 0);
                try std.testing.expect(col + cell.char.width <= width - RowInset.right);
                try text.writer.writeAll(cell.char.grapheme);
                col += @max(1, cell.char.width);
            }
            try std.testing.expectEqualStrings(case.expected, std.mem.trimEnd(u8, text.written(), " "));
            if (case.query != null) try std.testing.expectEqual(case.bold, surface.readCell(column, 0).style.bold);
        }
    }
}

test "Palette panel keeps the selected command visible and clickable within both height limits" {
    const list = commands.conversation.listedForTests();
    for ([_]bool{ false, true }) |unicode| {
        const caps: Caps = .{ .unicode = unicode, .depth = .none, .width = .unicode };
        for ([_]u16{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 80 }) |width| {
            for (0..13) |height| for (0..13) |budget| {
                var selected: Selection = .{};
                var menu: slash_menu.Menu = .{ .shown = commands.Shown.next(null, 7, list) };
                const shown = &menu.shown.?;
                var palette: Self = .{ .menu = &menu, .userdata = &selected, .on_select = Selection.select };
                palette.present(.{ .caps = caps, .max_height = @intCast(budget), .frame = .{ .ranked = shown } });
                for (list.shown(), 0..) |entry, index| {
                    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
                    defer arena.deinit();
                    shown.highlight = index;
                    const surface = try palette.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = @intCast(height) }, .cell_size = .{} });
                    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
                    const rows = @min(list.count, height, budget);
                    if (RowInset.contentWidth(width) == 0 or rows == 0) {
                        try std.testing.expectEqual(.hidden, shown.seen);
                        try std.testing.expectEqual(0, surface.buffer.len);
                        try std.testing.expectEqual(null, menu.drawnPick());
                        try std.testing.expectEqual(null, try selected.press(palette.widget(), &events, 0, 0));
                        continue;
                    }
                    try std.testing.expectEqual(width, surface.size.width);
                    try std.testing.expectEqual(rows, surface.size.height);
                    try std.testing.expectEqual(shown.pick(index), menu.drawnPick().?);
                    const first = list.firstShown(index, rows);
                    const row = index - first;
                    const name = std.mem.sliceTo(std.mem.trimStart(u8, try rowText(arena.allocator(), surface, row), " "), ' ');
                    const cut = text_cut.fit(entry.shown, RowInset.contentWidth(width), .head, .of(unicode), caps.width);
                    try std.testing.expectEqualStrings(try cut.text(arena.allocator()), name);
                    try std.testing.expect(name.len != 0);
                    for (0..rows) |y| {
                        const expected: ?slash_menu.Pick = if (y < commands.named(list.count, rows)) shown.pick(first + y) else null;
                        for ([_]u16{ 0, width - 1 }) |col| try std.testing.expectEqual(expected, try selected.press(palette.widget(), &events, col, y));
                        for (0..width) |col| {
                            const cell = surface.readCell(col, y);
                            try std.testing.expectEqual(y == row, cell.style.reverse);
                            try std.testing.expectEqual(vaxis.Color.default, cell.style.bg);
                            if (y == row) {
                                try std.testing.expect(!cell.style.dim and !cell.style.bold);
                                try std.testing.expectEqual(vaxis.Color.default, cell.style.fg);
                            }
                            for ([_][]const u8{ "┌", "┐", "└", "┘", "│" }) |border|
                                try std.testing.expect(!std.mem.eql(u8, border, cell.char.grapheme));
                        }
                    }
                }
            };
        }
    }
}

test "Palette full-width clicks and Tab keep the drawn commands while Enter follows pending navigation" {
    const source: slash_menu.Source = .{ .requests = .{ .revision = 7, .source = 23, .list = commands.conversation.listedForTests() } };
    const list = &source.requests.list;
    for ([_]bool{ false, true }) |unicode| for ([_]u16{ 140, 46 }) |width| {
        const caps: Caps = .{ .unicode = unicode };
        for ([_]u16{ 1, 2, 5 }) |height| for ([_]usize{ 0, list.count / 2, list.count - 1 }) |index| {
            var selected: Selection = .{};
            var menu: slash_menu.Menu = .{};
            const frame = menu.frame(source).?;
            frame.ranked.highlight = index;
            var palette: Self = .{ .menu = &menu, .userdata = &selected, .on_select = Selection.select };
            palette.present(.{ .caps = caps, .frame = frame });
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = height }, .cell_size = .{} };
            const surface = try palette.widget().draw(ctx);
            var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
            try palette.widget().handleEvent(&events, .{ .mouse = .{ .button = if (index == 0) .wheel_down else .wheel_up, .type = .press, .mods = .{}, .row = 0, .col = 0 } });
            const next = if (index == 0) index + 1 else index - 1;
            const drawn = menu.drawnPick().?;
            try std.testing.expectEqual(frame.ranked.pick(index), drawn);
            try std.testing.expectEqual(drawn, menu.accepting(source, .{ .pick = drawn }).?.pick);
            try std.testing.expectEqual(frame.ranked.pick(next), menu.accepting(source, .enter).?.pick);
            const first = list.firstShown(index, height);
            const count = commands.named(list.count, height);
            for (0..height) |row| {
                const line = std.mem.trimStart(u8, try rowText(arena.allocator(), surface, row), " ");
                const named = row < count;
                if (named) {
                    try std.testing.expectEqualStrings(list.entries[first + row].shown, std.mem.sliceTo(line, ' '));
                } else {
                    const label = try std.fmt.allocPrint(arena.allocator(), commands.more, .{list.count - count});
                    try std.testing.expectEqualStrings(label, line);
                    for (0..label.len) |col| try std.testing.expectEqual(widget_style.of(caps, .{ .colour = .quiet }), surface.readCell(RowInset.left + col, row).style);
                }
                for (0..width) |col| {
                    const pressed = try selected.press(palette.widget(), &events, col, row);
                    const shape = events.cmds.items[events.cmds.items.len - 1].set_mouse_shape;
                    try std.testing.expectEqual(if (named) vaxis.Mouse.Shape.pointer else .default, shape);
                    if (named) try std.testing.expectEqual(frame.ranked.pick(first + row), pressed.?) else try std.testing.expectEqual(null, pressed);
                }
            }
            _ = try palette.widget().draw(ctx);
            try std.testing.expectEqual(frame.ranked.pick(next), menu.drawnPick().?);
            menu = .{};
            try std.testing.expectEqual(null, try selected.press(palette.widget(), &events, 0, 0));
        };
    };
}
