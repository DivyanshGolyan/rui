//! The closed rounded box the composer and the list card share: `box` draws its corners and sides, and `edge` turns a
//! drawn label row into its top or bottom edge. Its line is indigo while the keyboard is inside the box.

const std = @import("std");
const vaxis = @import("vaxis");
const Caps = @import("terminal.zig").Caps;
const widget_style = @import("widget_style.zig");

/// Draws a closed box with rounded corners on the outermost cells of `surface`, over whatever is there: the one box the
/// composer and the sidebar card share. The line is indigo while `lit` (the keyboard is inside the box).
pub fn box(surface: vaxis.vxfw.Surface, caps: Caps, lit: bool) void {
    const width = surface.size.width;
    const height = surface.size.height;
    if (width < 2 or height < 2) return;
    const last = height - 1;
    for (1..width - 1) |col| {
        surface.writeCell(@intCast(col), 0, widget_style.frame(caps, .horizontal, lit));
        surface.writeCell(@intCast(col), last, widget_style.frame(caps, .horizontal, lit));
    }
    for (1..last) |row| {
        surface.writeCell(0, @intCast(row), widget_style.frame(caps, .vertical, lit));
        surface.writeCell(width - 1, @intCast(row), widget_style.frame(caps, .vertical, lit));
    }
    surface.writeCell(0, 0, widget_style.frame(caps, .top_left, lit));
    surface.writeCell(width - 1, 0, widget_style.frame(caps, .top_right, lit));
    surface.writeCell(0, last, widget_style.frame(caps, .bottom_left, lit));
    surface.writeCell(width - 1, last, widget_style.frame(caps, .bottom_right, lit));
}

/// Turns row `row` of `surface` into a box edge that carries its labels: every blank ground cell more than one cell from
/// a label becomes the box's line, so each label keeps one cell of ground on either side, as the composer's name does.
pub fn edge(surface: vaxis.vxfw.Surface, row: u16, caps: Caps, lit: bool) void {
    const width = surface.size.width;
    if (row >= surface.size.height) return;
    const ground = widget_style.of(caps, .{});
    const cells = surface.buffer[@as(usize, row) * width ..][0..width];
    const blank = struct {
        fn at(row_cells: []const vaxis.Cell, index: usize, plain: vaxis.Style) bool {
            const cell = row_cells[index];
            return std.mem.eql(u8, cell.char.grapheme, " ") and std.meta.eql(cell.style.bg, plain.bg) and cell.style.ul_style == .off;
        }
    }.at;
    const keep = struct {
        fn near(row_cells: []const vaxis.Cell, index: usize, plain: vaxis.Style) bool {
            const before = index > 0 and !blank(row_cells, index - 1, plain);
            const after = index + 1 < row_cells.len and !blank(row_cells, index + 1, plain);
            return before or after;
        }
    }.near;
    var lined: [512]bool = undefined;
    const count = @min(width, lined.len);
    for (0..count) |index| lined[index] = blank(cells, index, ground) and !keep(cells, index, ground);
    for (0..count) |index| if (lined[index]) {
        cells[index] = widget_style.frame(caps, .horizontal, lit);
    };
}

test "box draws rounded corners, solid sides and indigo while lit, at every size" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]bool{ false, true }) |unicode| for ([_]bool{ false, true }) |lit| for (0..6) |w| for (0..5) |h| {
        const caps: Caps = .{ .unicode = unicode };
        const surface = try vaxis.vxfw.Surface.init(arena.allocator(), undefined, .{ .width = @intCast(w), .height = @intCast(h) });
        @memset(surface.buffer, .{ .style = widget_style.of(caps, .{}) });
        box(surface, caps, lit);
        if (w < 2 or h < 2) {
            for (surface.buffer) |cell| try std.testing.expectEqualStrings(" ", cell.char.grapheme);
            continue;
        }
        for (0..h) |row| for (0..w) |col| {
            const top = row == 0;
            const bottom = row == h - 1;
            const left = col == 0;
            const right = col == w - 1;
            const which: ?widget_style.Line = if (top and left) .top_left else if (top and right) .top_right else if (bottom and left) .bottom_left else if (bottom and right) .bottom_right else if (top or bottom) .horizontal else if (left or right) .vertical else null;
            const cell = surface.readCell(@intCast(col), @intCast(row));
            if (which) |line_kind| {
                try std.testing.expectEqualDeep(widget_style.frame(caps, line_kind, lit), cell);
            } else try std.testing.expectEqualStrings(" ", cell.char.grapheme);
        };
    };
}

test "edge keeps one ground cell around each label and draws the line everywhere else" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const caps: Caps = .{ .unicode = true };
    const Case = struct { text: []const u8, edged: []const u8 };
    const cases = [_]Case{
        .{ .text = "    Chats  Archived      +  ", .edged = "─── Chats  Archived ──── + ─" },
        .{ .text = "    Settings        14 MB  ", .edged = "─── Settings ────── 14 MB ─" },
        .{ .text = "      ", .edged = "──────" },
        .{ .text = "a", .edged = "a" },
        .{ .text = "", .edged = "" },
    };
    for (cases) |case| for ([_]bool{ false, true }) |lit| {
        const surface = try vaxis.vxfw.Surface.init(arena.allocator(), undefined, .{ .width = @intCast(case.text.len), .height = 1 });
        for (0..case.text.len) |col| surface.writeCell(@intCast(col), 0, .{ .char = .{ .grapheme = case.text[col..][0..1], .width = 1 }, .style = widget_style.of(caps, .{}) });
        edge(surface, 0, caps, lit);
        var shown: std.ArrayList(u8) = .empty;
        for (0..case.text.len) |col| try shown.appendSlice(arena.allocator(), surface.readCell(@intCast(col), 0).char.grapheme);
        try std.testing.expectEqualStrings(case.edged, shown.items);
        for (0..case.text.len) |col| {
            const cell = surface.readCell(@intCast(col), 0);
            if (std.mem.eql(u8, cell.char.grapheme, "─")) try std.testing.expectEqualDeep(widget_style.frame(caps, .horizontal, lit), cell);
        }
    };
    // A tinted or underlined blank is part of a label (a hovered or selected control), so it stays as it is.
    const surface = try vaxis.vxfw.Surface.init(arena.allocator(), undefined, .{ .width = 5, .height = 1 });
    @memset(surface.buffer, .{ .style = widget_style.of(caps, .{}) });
    surface.buffer[2].style = widget_style.of(caps, .{ .background = .hover });
    edge(surface, 0, caps, false);
    try std.testing.expectEqualStrings("─", surface.readCell(0, 0).char.grapheme);
    try std.testing.expectEqualStrings(" ", surface.readCell(1, 0).char.grapheme);
    try std.testing.expectEqualStrings(" ", surface.readCell(2, 0).char.grapheme);
    try std.testing.expectEqualStrings(" ", surface.readCell(3, 0).char.grapheme);
    try std.testing.expectEqualStrings("─", surface.readCell(4, 0).char.grapheme);
}
