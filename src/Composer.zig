const std = @import("std");
const Caps = @import("terminal.zig").Caps;
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const Editor = @import("DraftEditor.zig");
const layout = @import("draft_layout.zig");
const Self = @This();
const view = @import("overview_view.zig");
const widget_style = @import("widget_style.zig");
const commands = @import("slash_commands.zig");
const Rule = @import("widgets/Rule.zig");
const session_line = @import("session_line.zig");

editor: *Editor,
method: vaxis.gwidth.Method = .unicode,
style: vaxis.Style = .{},
quiet: vaxis.Style = .{ .dim = true },
caps: Caps = .{},
command_style: vaxis.Style = .{},
known_word: ?commands.Span = null,
placeholder: []const u8 = "",
image_attached: bool = false,
ascii: bool = false,
caret: bool = true,
/// The chat name on the top edge (empty when it is not shown); the legend style draws it on the ground.
title: []const u8 = "",
legend: vaxis.Style = .{},
panel: ?vxfw.Widget = null,
max_rows: u16 = std.math.maxInt(u16),

/// What a frame presents: the caps derive the styles, and the rest are the frame's facts.
pub const Props = struct {
    caps: Caps,
    image_attached: bool = false,
    caret: bool = true,
    placeholder: []const u8 = "",
    editor: *Editor,
    known_word: ?commands.Span = null,
    title: []const u8 = "",
};

/// Takes this frame's presentation; the composer draws from it until the next call.
pub fn present(self: *Self, props: Props) void {
    const caps = props.caps;
    self.editor = props.editor;
    self.image_attached = props.image_attached;
    self.caret = props.caret;
    self.placeholder = props.placeholder;
    self.known_word = props.known_word;
    self.title = props.title;
    self.style = widget_style.of(caps, .{ .background = .raised });
    self.quiet = widget_style.of(caps, .{ .colour = .quiet, .background = .raised });
    self.legend = widget_style.of(caps, .{ .colour = .quiet });
    self.caps = caps;
    self.command_style = widget_style.of(caps, .{ .colour = .ink, .background = .raised });
    self.method = caps.width;
    self.ascii = !caps.unicode;
}

/// Lays the composer out in an input area `area_height` rows tall with `panel` above the text; the text takes at most a third (draft_layout.cap).
pub fn frame(self: *Self, panel: ?vxfw.Widget, area_height: u16) vxfw.Widget {
    self.panel = panel;
    self.max_rows = layout.cap(area_height);
    return self.widget();
}

pub fn widget(self: *Self) vxfw.Widget {
    return .{ .userdata = self, .eventHandler = event, .drawFn = draw };
}

fn event(_: *anyopaque, _: *vxfw.EventContext, _: vxfw.Event) !void {}

fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *Self = @ptrCast(@alignCast(raw));
    const width = ctx.max.width.?;
    const height = ctx.max.height.?;
    if (width == 0 or height == 0) return vxfw.Surface.init(ctx.cell_arena, self.widget(), .{});
    // The box is closed by edge rows and columns when it is tall and wide enough; `side` is the column inset and `rule` the row inset.
    const edged = height >= layout.min_rule_height and width >= 4;
    const side: u16 = @intFromBool(edged);
    const rule: u16 = side;
    const inner: u16 = width - 2 * side;
    const prefix: u16 = if (inner >= 4) 3 else 0;
    const image_rows: u16 = @intFromBool(self.image_attached and height > 2 * rule + 1);
    const text_drawn = try self.editor.draw(ctx.withConstraints(.{}, .{ .width = inner - prefix, .height = @min(height - 2 * rule - image_rows, self.max_rows) }), self.style, self.method);
    const text = text_drawn.surface;
    const shown = text_drawn.shown;
    const panel = if (self.panel) |child| try child.draw(ctx.withConstraints(.{}, .{ .width = inner, .height = height - text.size.height - 2 * rule - image_rows })) else null;
    const panel_rows: u16 = if (panel) |drawn_panel| drawn_panel.size.height else 0;
    const text_row = rule + panel_rows + image_rows;
    var surface = try vxfw.Surface.init(ctx.cell_arena, self.widget(), .{ .width = width, .height = text.size.height + 2 * rule + panel_rows + image_rows });
    const last = surface.size.height - 1;
    @memset(surface.buffer, .{ .style = widget_style.of(self.caps, .{}) });
    for (rule..surface.size.height - rule) |row| for (side..width - side) |col| {
        surface.writeCell(@intCast(col), @intCast(row), .{ .style = self.style });
    };
    const command = if (self.known_word) |span| self.editor.text()[span.start..][0..span.len] else null;
    for (0..text.size.height) |row| for (0..text.size.width) |col| {
        var cell = text.readCell(col, row);
        if (command) |word| {
            const glyph = cell.char.grapheme;
            const start = @intFromPtr(word.ptr);
            const at = @intFromPtr(glyph.ptr);
            if (glyph.len != 0 and at >= start and at - start < word.len and glyph.len <= word.len - (at - start)) cell.style = self.command_style;
        }
        surface.writeCell(@intCast(col + side + prefix), @intCast(row + text_row), cell);
    };
    if (edged) {
        for (1..width - 1) |col| {
            surface.writeCell(@intCast(col), 0, widget_style.edge(self.caps, .top, self.caret));
            surface.writeCell(@intCast(col), last, widget_style.edge(self.caps, .bottom, self.caret));
        }
        for (rule..last) |row| {
            surface.writeCell(0, @intCast(row), widget_style.edge(self.caps, .left, self.caret));
            surface.writeCell(width - 1, @intCast(row), widget_style.edge(self.caps, .right, self.caret));
        }
    }
    var screen: vaxis.Screen = .{
        .width = surface.size.width,
        .height = surface.size.height,
        .width_method = self.method,
        .buf = surface.buffer,
    };
    const window: vaxis.Window = .{
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
        .width = screen.width,
        .height = screen.height,
        .screen = &screen,
    };
    // The top edge carries the hidden-lines label, centred, and the chat name right-aligned after it; both are on the ground.
    const label_storage = try ctx.arena.create([64]u8);
    const label = layout.label(label_storage, shown.hidden_above, shown.hidden_below, if (self.ascii) .{ .up = "^", .down = "v", .dot = "-" } else .{ .up = "↑", .down = "↓", .dot = "·" });
    const label_cells = vaxis.gwidth.gwidth(label, self.method);
    const label_column: ?usize = if (edged) layout.labelColumn(label_cells, inner) else null;
    if (label_column) |column| {
        _ = window.child(.{ .x_off = @intCast(side + column), .height = 1 }).printSegment(.{ .text = label, .style = self.legend }, .{ .wrap = .none });
    }
    if (edged and self.title.len != 0) {
        const first_free: usize = if (label_column) |column| side + column + label_cells + 1 else side;
        const right_end: usize = width - 1;
        const room = right_end -| first_free;
        if (room >= 4) {
            const title_text = try titleText(ctx.arena, self.title, room, self.method);
            const title_cells = vaxis.gwidth.gwidth(title_text, self.method);
            _ = window.child(.{ .x_off = @intCast(right_end - title_cells), .height = 1 }).printSegment(.{ .text = title_text, .style = self.legend }, .{ .wrap = .none });
        }
    }
    for (0..shown.visible) |index| {
        const row: u16 = @intCast(index + text_row);
        if (prefix != 0) _ = window.child(.{ .x_off = side, .y_off = row, .height = 1, .width = prefix }).printSegment(.{
            .text = if (shown.first + index != 0) "   " else if (self.ascii) " > " else " › ",
            .style = if (self.caret) self.style else self.quiet,
        }, .{ .wrap = .none });
    }
    if (image_rows != 0) _ = window.child(.{ .x_off = side + prefix, .y_off = text_row - 1, .height = 1 }).printSegment(.{ .text = @import("part_text.zig").first_image, .style = self.quiet }, .{ .wrap = .none });
    if (!self.image_attached and self.editor.text().len == 0) _ = window.child(.{ .x_off = side + prefix, .y_off = text_row, .height = 1 }).printSegment(.{ .text = self.placeholder, .style = self.quiet }, .{ .wrap = .none });
    if (self.caret) surface.cursor = .{ .row = text.cursor.?.row + text_row, .col = text.cursor.?.col + side + prefix, .shape = .block_blink };
    if (panel) |drawn| surface.children = try ctx.arena.dupe(vxfw.SubSurface, &.{.{ .origin = .{ .row = rule, .col = side }, .surface = drawn }});
    return surface;
}

/// The chat name padded by a space each side; cut with an ellipsis when it cannot fit in `room` cells.
fn titleText(arena: std.mem.Allocator, title: []const u8, room: usize, method: vaxis.gwidth.Method) std.mem.Allocator.Error![]const u8 {
    const padded = try std.fmt.allocPrint(arena, " {s} ", .{title});
    if (session_line.cells(padded, method) <= room) return padded;
    const cut = session_line.fit(padded, room - session_line.cells(session_line.ellipsis, method), method);
    return std.fmt.allocPrint(arena, "{s}{s}", .{ padded[0..cut.len], session_line.ellipsis });
}

fn caretViewport() !void {
    var bytes = "one\ntwo\nthree\nfour\nfive\nsix".*;
    var editor: Editor = .initText(&bytes, &bytes, bytes.len);
    var composer: Self = .{ .editor = &editor };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 5 }, .cell_size = .{} };
    const tail = try composer.widget().draw(ctx);
    try std.testing.expectEqual(@as(u16, 5), tail.size.height);
    try std.testing.expectEqualStrings("f", tail.readCell(4, 1).char.grapheme);
    try std.testing.expectEqualStrings("s", tail.readCell(4, 3).char.grapheme);
    try std.testing.expectEqual(@as(u16, 3), tail.cursor.?.row);
    try std.testing.expectEqual(@as(u16, 7), tail.cursor.?.col);
    try std.testing.expectEqualStrings(" ", tail.readCell(0, 0).char.grapheme);
    try std.testing.expectEqualStrings("▁", tail.readCell(1, 0).char.grapheme);
    try std.testing.expectEqualStrings(" ", tail.readCell(0, 4).char.grapheme);
    try std.testing.expectEqualStrings("▔", tail.readCell(1, 4).char.grapheme);
    editor.setCursor(0);
    const head = try composer.widget().draw(ctx.withConstraints(.{}, .{ .width = 8, .height = 5 }));
    try std.testing.expectEqualStrings("›", head.readCell(2, 1).char.grapheme);
    try std.testing.expectEqualStrings("▕", head.readCell(0, 1).char.grapheme);
    try std.testing.expectEqualStrings("o", head.readCell(4, 1).char.grapheme);
    try std.testing.expectEqual(@as(u16, 1), head.cursor.?.row);
    try std.testing.expectEqualStrings("one\ntwo\nthree\nfour\nfive\nsix", &bytes);
}

fn caretWidthMethods() !void {
    const draft = "a👩‍💻b";
    const methods = [_]vaxis.gwidth.Method{ .wcwidth, .unicode, .no_zwj };
    defer vxfw.DrawContext.init(.unicode);
    for (methods) |method| for (methods) |other| {
        if (other == method) continue;
        vxfw.DrawContext.init(other);
        var bytes: [32]u8 = undefined;
        var editor: Editor = .initText(&bytes, draft, draft.len);
        var composer: Self = .{ .editor = &editor };
        composer.present(.{ .caps = .{ .width = method }, .editor = &editor });
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const emoji: u16 = @intCast(vaxis.gwidth.gwidth("👩‍💻", method));
        const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 40, .height = 6 }, .cell_size = .{} };
        errdefer std.debug.print("method={t} frame={t}\n", .{ method, other });
        const wide = try composer.widget().draw(ctx);
        try std.testing.expectEqual(@as(u16, 3), wide.size.height);
        try std.testing.expectEqual(emoji, wide.readCell(5, 1).char.width);
        try std.testing.expectEqualStrings("b", wide.readCell(5 + emoji, 1).char.grapheme);
        try std.testing.expectEqual(@as(u16, 1), wide.cursor.?.row);
        try std.testing.expectEqual(5 + emoji + 1, wide.cursor.?.col);
        // The box adds two columns, so the same four-column text prefix and emoji-wide text wrap as before.
        const narrow = try composer.widget().draw(ctx.withConstraints(.{}, .{ .width = 6 + emoji, .height = 6 }));
        try std.testing.expectEqual(@as(u16, 4), narrow.size.height);
        try std.testing.expectEqualStrings("b", narrow.readCell(4, 2).char.grapheme);
        try std.testing.expectEqual(@as(u16, 2), narrow.cursor.?.row);
        try std.testing.expectEqual(@as(u16, 5), narrow.cursor.?.col);
    };
}

test "Composer draws between paste fragments that join the original suffix" {
    const keys: @import("keymap.zig").Keymap(void) = comptime .{ .meanings = .initFill(null) };
    for ([_]struct { initial: []const u8, first: []const u8, second: []const u8, expected: []const u8 }{
        .{ .initial = "L👩TAIL", .first = "👨‍", .second = "👧", .expected = "L👨‍👧👩TAIL" },
        .{ .initial = "L🇧TAIL", .first = "🇦", .second = "🇨", .expected = "L🇦🇨🇧TAIL" },
    }) |case| {
        var bytes: [64]u8 = undefined;
        var editor: Editor = .initText(&bytes, case.initial, 1);
        var composer: Self = .{ .editor = &editor };
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 40, .height = 8 }, .cell_size = .{} };
        _ = editor.appEvent(keys, .paste_start, true);
        _ = editor.appEvent(keys, .{ .key_press = .{ .codepoint = 0, .text = case.first } }, true);
        const joined = try composer.widget().draw(ctx);
        try std.testing.expectEqual(@as(u16, 7), joined.cursor.?.col);
        _ = editor.appEvent(keys, .{ .key_press = .{ .codepoint = 0, .text = case.second } }, true);
        const continued = try composer.widget().draw(ctx);
        try std.testing.expectEqualStrings(case.expected, editor.text());
        try std.testing.expectEqual(@as(u16, 7), continued.cursor.?.col);
        _ = editor.appEvent(keys, .paste_end, false);
        const ended = try composer.widget().draw(ctx);
        try std.testing.expectEqualDeep(continued.cursor, ended.cursor);
        try std.testing.expectEqualStrings(case.expected, editor.text());
    }
}

fn emptyDraftPlaceholder() !void {
    var bytes: [32]u8 = undefined;
    var editor: Editor = .init(&bytes);
    var composer: Self = .{ .editor = &editor, .placeholder = "What shall we work on?", .style = .{ .bg = .{ .index = 19 } }, .quiet = .{ .dim = true, .bg = .{ .index = 19 } } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const surface = try composer.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 10 }, .cell_size = .{} });
    try std.testing.expectEqual(@as(u16, 3), surface.size.height);
    try std.testing.expectEqualStrings("W", surface.readCell(4, 1).char.grapheme);
    try std.testing.expect(surface.readCell(4, 1).style.dim);
    try std.testing.expectEqual(@as(u16, 4), surface.cursor.?.col);
    try std.testing.expectEqual(@as(usize, 0), editor.text().len);
    // The fill runs between the edge columns; the edges keep the ground.
    for (1..surface.size.width - 1) |col| try std.testing.expectEqual(vaxis.Color{ .index = 19 }, surface.readCell(col, 1).style.bg);
}

fn caretClipping() !void {
    var bytes = "中e\u{0301}\n👩‍💻end".*;
    var editor: Editor = .initText(&bytes, &bytes, 0);
    var composer: Self = .{ .editor = &editor };
    for ([_]usize{ 0, "中".len, "中e\u{0301}\n".len, bytes.len }) |cursor| {
        editor.setCursor(cursor);
        for (0..6) |width| for (0..6) |height| {
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const surface = try composer.widget().draw(.{
                .arena = arena.allocator(),
                .cell_arena = arena.allocator(),
                .min = .{},
                .max = .{ .width = @intCast(width), .height = @intCast(height) },
                .cell_size = .{},
            });
            try std.testing.expect(surface.size.width <= width and surface.size.height <= height);
            if (width == 0 or height == 0) {
                try std.testing.expectEqual(@as(usize, 0), surface.buffer.len);
                try std.testing.expectEqual(null, surface.cursor);
            } else {
                try std.testing.expect(surface.cursor.?.col < width and surface.cursor.?.row < height);
            }
            try std.testing.expectEqual(cursor, editor.cursor());
            try std.testing.expectEqualStrings("中e\u{0301}\n👩‍💻end", editor.text());
        };
    }
}

fn emptyChatPrompt() !void {
    var bytes: [16]u8 = undefined;
    var editor: Editor = .init(&bytes);
    var composer: Self = .{ .editor = &editor };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]u16{ 140, 46 }) |width| {
        const shown = try composer.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 3 }, .cell_size = .{} });
        try std.testing.expectEqual(@as(u16, 3), shown.size.height);
        try std.testing.expectEqualStrings("›", shown.readCell(2, 1).char.grapheme);
        for (4..width - 1) |col| try std.testing.expectEqualStrings(" ", shown.readCell(col, 1).char.grapheme);
        try std.testing.expectEqual(@as(u16, 4), shown.cursor.?.col);
    }
}

pub fn sui4InactivePrompt() !void {
    var bytes: [5]u8 = undefined;
    var editor: Editor = .initText(&bytes, "draft", 0);
    var composer: Self = .{ .editor = &editor, .style = .{}, .quiet = .{ .dim = true } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 46, .height = 5 }, .cell_size = .{} };
    const focused = try composer.widget().draw(ctx);
    try std.testing.expect(focused.cursor != null);
    try std.testing.expect(!focused.readCell(2, 1).style.dim);
    composer.caret = false;
    const inactive = try composer.widget().draw(ctx);
    try std.testing.expect(inactive.cursor == null);
    try std.testing.expect(inactive.readCell(2, 1).style.dim);
    try std.testing.expect(!inactive.readCell(4, 1).style.dim);
}

fn composerTheme() !void {
    const draft = "first\nsecond\nthird";
    var bytes: [draft.len]u8 = undefined;
    var editor: Editor = .init(&bytes);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]?view.Rgb{ null, .{ 255, 255, 255 } }) |background| {
        for ([_]Caps.Depth{ .direct, .indexed, .none }) |depth| {
            const caps: Caps = .{ .background = background, .depth = depth };
            const input = widget_style.of(caps, .{ .background = .raised });
            const ground = widget_style.of(caps, .{});
            for ([_]u16{ 140, 46 }) |width| for ([_][]const u8{ "What shall we work on?", "" }) |placeholder| {
                for ([_]bool{ false, true }) |has_draft| for ([_]bool{ false, true }) |caret| {
                    const text = if (has_draft) draft else "";
                    std.debug.assert(editor.set(text, text.len) == null);
                    var composer: Self = .{ .editor = &editor };
                    composer.present(.{ .caps = caps, .editor = &editor, .placeholder = placeholder, .caret = caret });
                    const surface = try composer.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 10 }, .cell_size = .{} });
                    try std.testing.expectEqual(@as(u16, if (has_draft) 5 else 3), surface.size.height);
                    for (0..width) |col| {
                        for (1..surface.size.height - 1) |row| {
                            const edge_col = col == 0 or col == width - 1;
                            try std.testing.expectEqual(if (edge_col) ground.bg else input.bg, surface.readCell(col, row).style.bg);
                        }
                        try std.testing.expectEqual(ground.bg, surface.readCell(col, 0).style.bg);
                        try std.testing.expectEqual(ground.bg, surface.readCell(col, surface.size.height - 1).style.bg);
                    }
                    try std.testing.expectEqual(caret, surface.cursor != null);
                    if (surface.cursor) |cursor| try std.testing.expectEqual(vaxis.Cell.CursorShape.block_blink, cursor.shape);
                };
            };
        }
    }
}

test "Composer colours the list owner's exact word without taking TextArea's layout" {
    for ([_]?view.Rgb{ .{ 255, 255, 255 }, null }) |terminal| for ([_]@TypeOf(@as(Caps, .{}).depth){ .direct, .none }) |depth| {
        const caps: Caps = .{ .background = terminal, .depth = depth };
        const ink = widget_style.of(caps, .{ .colour = .ink, .background = .raised });
        const body = widget_style.of(caps, .{ .background = .raised });
        const Case = struct { typed: []const u8, word: ?commands.Span = null };
        for ([_]Case{
            .{ .typed = "/new", .word = .{ .start = 0, .len = 4 } },
            .{ .typed = "/help", .word = .{ .start = 0, .len = 5 } },
            .{ .typed = "/hel" },
            .{ .typed = "/unknown" },
            .{ .typed = "/discard" },
            .{ .typed = "/help /help on more long lines", .word = .{ .start = 0, .len = 5 } },
            .{ .typed = "/help 界 e\u{301} /help", .word = .{ .start = 0, .len = 5 } },
            .{ .typed = "/help first\t界 e\u{301} last", .word = .{ .start = 0, .len = 5 } },
        }) |case| {
            const typed = case.typed;
            for ([_]u16{ 4, 8, 40 }) |width| for ([_]usize{ 0, typed.len }) |caret| {
                var bytes: [128]u8 = undefined;
                var editor: Editor = .initText(&bytes, typed, caret);
                var composer: Self = .{ .editor = &editor };
                composer.present(.{ .caps = caps, .editor = &editor, .known_word = case.word });
                var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
                defer arena.deinit();
                const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 5 }, .cell_size = .{} };
                const surface = try composer.widget().draw(ctx);
                // The text starts after the box's edge and the prompt when the width has room for one.
                const text_start: usize = if (width - 2 >= 4) 4 else 1;
                for (1..surface.size.height - 1) |row| for (text_start..width - 1) |col| {
                    const cell = surface.readCell(@intCast(col), @intCast(row));
                    const at = @intFromPtr(cell.char.grapheme.ptr);
                    const start = @intFromPtr(editor.text().ptr);
                    const borrowed = cell.char.grapheme.len != 0 and at >= start and at - start < typed.len;
                    const inside = if (case.word) |word| borrowed and at - start >= word.start and at - start < word.start + word.len else false;
                    try std.testing.expectEqual(if (inside) ink else body, cell.style);
                };
                try std.testing.expectEqualStrings(typed, editor.text());
                try std.testing.expectEqual(caret, editor.cursor());
            };
        }
    };
}

test "Composer measures panels once between its rules without changing draft or caret" {
    const Panel = struct {
        rows: u16,
        draws: usize = 0,
        fn widget(self: *@This()) vxfw.Widget {
            return .{ .userdata = self, .drawFn = drawPanel };
        }
        fn drawPanel(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.draws += 1;
            return vxfw.Surface.init(ctx.cell_arena, self.widget(), .{ .width = ctx.max.width.?, .height = @min(self.rows, ctx.max.height.?) });
        }
    };
    for ([_]u16{ 1, 2, 46, 140 }) |width| for ([_]u16{ 1, 2, 3, 7, 30, 40 }) |height| for ([_]u16{ 1, 4, 50 }) |rows| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var bytes = "kept\ndraft".*;
        var editor: Editor = .initText(&bytes, &bytes, 4);
        var panel: Panel = .{ .rows = rows };
        var composer: Self = .{ .editor = &editor };
        const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = height }, .cell_size = .{} };
        const before = try composer.frame(null, 6).draw(ctx);
        const after = try composer.frame(panel.widget(), 6).draw(ctx);
        const child = after.children[0];
        const edged = height >= 3 and width >= 4;
        const rule: u16 = @intFromBool(edged);
        try std.testing.expectEqual(@as(usize, 1), panel.draws);
        try std.testing.expectEqual(@as(i17, rule), child.origin.row);
        try std.testing.expectEqual(@as(i17, rule), child.origin.col);
        try std.testing.expectEqual(@min(rows, height - before.size.height), child.surface.size.height);
        try std.testing.expectEqual(before.size.height + child.surface.size.height, after.size.height);
        try std.testing.expectEqual(before.cursor.?.row + child.surface.size.height, after.cursor.?.row);
        try std.testing.expectEqual(before.cursor.?.col, after.cursor.?.col);
        if (rule != 0) {
            try std.testing.expectEqualStrings("▁", after.readCell(1, 0).char.grapheme);
            try std.testing.expectEqualStrings("▔", after.readCell(1, after.size.height - 1).char.grapheme);
        }
        for (rule..before.size.height - rule) |row| for (0..width) |col| {
            try std.testing.expectEqualDeep(before.readCell(col, row), after.readCell(col, row + child.surface.size.height));
        };
        try std.testing.expectEqualStrings("kept\ndraft", editor.text());
        try std.testing.expectEqual(@as(usize, 4), editor.cursor());
    };
}

test "Composer frame caps the text at a third of the input area" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var bytes = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12".*;
    var editor: Editor = .initText(&bytes, &bytes, 0);
    var composer: Self = .{ .editor = &editor };
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 20 }, .cell_size = .{} };
    // The text takes min(draft rows, draft_layout.cap(area)) rows between two rules: a 12-row area caps it at 4, a 30-row area at 10.
    try std.testing.expectEqual(@as(u16, 4 + 2), (try composer.frame(null, 12).draw(ctx)).size.height);
    try std.testing.expectEqual(@as(u16, 10 + 2), (try composer.frame(null, 30).draw(ctx)).size.height);
}

pub fn testMessageLayout() !void {
    try caretViewport();
    try caretWidthMethods();
    try caretClipping();
    try composerTheme();
    try composerHiddenCounts();
    try emptyDraftPlaceholder();
    try emptyChatPrompt();
}

fn composerHiddenCounts() !void {
    const draft = "one\ntwo\nthree\nfour\nfive\nsix";
    var bytes: [draft.len]u8 = undefined;
    var editor: Editor = .initText(&bytes, draft, draft.len);
    var composer: Self = .{ .editor = &editor };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 5 }, .cell_size = .{} };
    const cases = [_]struct { cursor: usize, label: []const u8 }{
        .{ .cursor = draft.len, .label = "↑ 3 more lines" },
        .{ .cursor = 0, .label = "↓ 3 more lines" },
    };
    for (cases) |case| {
        editor.setCursor(case.cursor);
        const surface = try composer.widget().draw(ctx);
        var row: [512]u8 = undefined;
        var used: usize = 0;
        for (0..surface.size.width) |column| {
            const glyph = surface.readCell(@intCast(column), 0).char.grapheme;
            @memcpy(row[used..][0..glyph.len], glyph);
            used += glyph.len;
        }
        try std.testing.expect(std.mem.indexOf(u8, row[0..used], case.label) != null);
        try std.testing.expectEqual(case.cursor, editor.cursor());
        try std.testing.expectEqualStrings(draft, editor.text());
    }
}

fn rowCells(surface: vxfw.Surface, row: u16, from: u16, to: u16, out: []u8) []const u8 {
    var used: usize = 0;
    for (from..to) |col| {
        const glyph = surface.readCell(col, row).char.grapheme;
        @memcpy(out[used..][0..glyph.len], glyph);
        used += glyph.len;
    }
    return out[0..used];
}

test "the composer is a closed exact-edge box, indigo with the keyboard and thread-coloured without it" {
    const draft_lines = "one\ntwo\nthree\nfour\nfive\nsix";
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]Caps.Depth{ .direct, .none }) |depth| {
        for ([_]bool{ true, false }) |unicode| {
            for ([_]bool{ false, true }) |keyboard| {
                for ([_]u16{ 20, 40, 84, 160 }) |width| {
                    for ([_][]const u8{ "", "Session", "Refactor the composer box across every session pane" }) |title| {
                        for ([_][]const u8{ "", draft_lines }) |draft| {
                            const caps: Caps = .{ .depth = depth, .unicode = unicode };
                            var bytes: [draft_lines.len]u8 = undefined;
                            var editor: Editor = .init(&bytes);
                            std.debug.assert(editor.set(draft, draft.len) == null);
                            var composer: Self = .{ .editor = &editor };
                            composer.present(.{ .caps = caps, .editor = &editor, .caret = keyboard, .title = title });
                            const surface = try composer.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 10 }, .cell_size = .{} });
                            const last = surface.size.height - 1;
                            try std.testing.expectEqual(@as(u16, if (draft.len == 0) 3 else 8), surface.size.height);
                            try std.testing.expectEqualStrings(draft, editor.text());
                            try std.testing.expectEqual(keyboard, surface.cursor != null);

                            const ground = widget_style.of(caps, .{});
                            const raised = widget_style.of(caps, .{ .background = .raised });
                            const lit = widget_style.of(caps, .{ .colour = if (keyboard) .ink else .rule });
                            const top = Rule.edge(unicode, .top, .{}).char.grapheme;
                            const bottom = Rule.edge(unicode, .bottom, .{}).char.grapheme;
                            const left = Rule.edge(unicode, .left, .{}).char.grapheme;
                            const right = Rule.edge(unicode, .right, .{}).char.grapheme;

                            for ([_][2]u16{ .{ 0, 0 }, .{ width - 1, 0 }, .{ 0, last }, .{ width - 1, last } }) |corner| {
                                const cell = surface.readCell(corner[0], corner[1]);
                                try std.testing.expectEqualStrings(" ", cell.char.grapheme);
                                try std.testing.expectEqual(ground.bg, cell.style.bg);
                            }

                            // The title is right-aligned on the top edge and ends at the column before the corner.
                            var full_storage: [128]u8 = undefined;
                            const full = if (title.len == 0) "" else try std.fmt.bufPrint(&full_storage, " {s} ", .{title});
                            const title_cells: u16 = if (title.len == 0) 0 else if (full.len <= width - 2) @intCast(full.len) else width - 2;
                            const top_end = width - 1 - title_cells;
                            for (1..width - 1) |col| {
                                const cell = surface.readCell(col, 0);
                                if (col < top_end) {
                                    try std.testing.expectEqualStrings(top, cell.char.grapheme);
                                    try std.testing.expectEqual(lit.fg, cell.style.fg);
                                }
                                try std.testing.expectEqual(ground.bg, cell.style.bg);
                            }
                            for (1..width - 1) |col| {
                                const cell = surface.readCell(col, last);
                                try std.testing.expectEqualStrings(bottom, cell.char.grapheme);
                                try std.testing.expectEqual(lit.fg, cell.style.fg);
                                try std.testing.expectEqual(ground.bg, cell.style.bg);
                            }
                            if (title.len != 0) {
                                var row_storage: [1024]u8 = undefined;
                                const inner = rowCells(surface, 0, 1, width - 1, &row_storage);
                                const ellipsis = session_line.ellipsis;
                                if (full.len <= width - 2) {
                                    try std.testing.expect(std.mem.endsWith(u8, inner, full));
                                } else {
                                    try std.testing.expect(std.mem.endsWith(u8, inner, ellipsis));
                                    try std.testing.expect(std.mem.indexOf(u8, inner, full[0..2]) != null);
                                }
                            }

                            for (1..last) |row| {
                                const row_index: u16 = @intCast(row);
                                const left_cell = surface.readCell(0, row_index);
                                try std.testing.expectEqualStrings(left, left_cell.char.grapheme);
                                try std.testing.expectEqual(lit.fg, left_cell.style.fg);
                                try std.testing.expectEqual(ground.bg, left_cell.style.bg);
                                const right_cell = surface.readCell(width - 1, row_index);
                                try std.testing.expectEqualStrings(right, right_cell.char.grapheme);
                                try std.testing.expectEqual(lit.fg, right_cell.style.fg);
                                try std.testing.expectEqual(ground.bg, right_cell.style.bg);
                                for (1..width - 1) |col| try std.testing.expectEqual(raised.bg, surface.readCell(col, row_index).style.bg);
                            }
                        }
                    }
                }
            }
        }
    }
}
