const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const cell_line = @import("cell_line.zig");
const Self = @This();

left: []const u8,
right: []const u8,
notice: ?[]const u8 = null,
style: vaxis.Style = .{},
right_style: ?vaxis.Style = null,
left_inset: u16 = 0,
/// The cell the gaps show; null is the plain style. The bottom edge of the composer box uses its edge glyph here.
fill: ?vaxis.Cell = null,

pub fn widget(self: *const Self) vxfw.Widget {
    return .{ .userdata = @constCast(self), .drawFn = draw };
}

pub fn rightText(self: *const Self) []const u8 {
    return self.notice orelse self.right;
}

/// The column the right text starts on in a footer `width` wide, after fitting it beside the inset; controls laid over the right text start here.
pub fn rightColumn(self: *const Self, ctx: vxfw.DrawContext, width: u16) u16 {
    const start = @min(self.left_inset, width);
    return width - cell_line.fit(ctx, self.rightText(), width - start).width;
}

fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *const Self = @ptrCast(@alignCast(raw));
    const max = ctx.max.size();
    const size: vxfw.Size = .{ .width = max.width, .height = @min(1, max.height) };
    const surface = try vxfw.Surface.init(ctx.cell_arena, self.widget(), size);
    @memset(surface.buffer, self.fill orelse .{ .style = self.style });
    if (size.width == 0 or size.height == 0) return surface;
    const start = @min(self.left_inset, size.width);
    const right = cell_line.fit(ctx, self.rightText(), size.width - start);
    const right_col = self.rightColumn(ctx, size.width);
    _ = cell_line.paint(ctx, surface, self.left, start, 0, self.style, right_col);
    _ = cell_line.paint(ctx, surface, right.text, right_col, 0, self.right_style orelse self.style, size.width);
    return surface;
}

test "Footer aligns keys and cuts the label first in terminal cells" {
    var footer: Self = .{ .left = "abcdef", .right = "xy", .style = .{ .bold = true } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 10, .height = 3 }, .cell_size = .{} };
    const drawn = try footer.widget().draw(ctx);
    try std.testing.expectEqual(@as(u16, 1), drawn.size.height);
    try std.testing.expectEqualStrings("a", drawn.readCell(0, 0).char.grapheme);
    try std.testing.expectEqualStrings("x", drawn.readCell(8, 0).char.grapheme);
    try std.testing.expectEqualStrings("y", drawn.readCell(9, 0).char.grapheme);
    for (drawn.buffer) |cell| try std.testing.expect(cell.style.bold);
    const clipped = try footer.widget().draw(ctx.withConstraints(.{}, .{ .width = 4, .height = 1 }));
    for ([_][]const u8{ "a", "b", "x", "y" }, 0..) |expected, col| try std.testing.expectEqualStrings(expected, clipped.readCell(col, 0).char.grapheme);
    const keys_only = try footer.widget().draw(ctx.withConstraints(.{}, .{ .width = 1, .height = 1 }));
    try std.testing.expectEqualStrings("x", keys_only.readCell(0, 0).char.grapheme);
    footer.left = "界e\u{301}q";
    footer.right = "界!";
    const unicode = try footer.widget().draw(ctx.withConstraints(.{}, .{ .width = 6, .height = 1 }));
    try std.testing.expectEqualStrings("界", unicode.readCell(0, 0).char.grapheme);
    try std.testing.expectEqual(@as(u8, 2), unicode.readCell(0, 0).char.width);
    try std.testing.expectEqualStrings("e\u{301}", unicode.readCell(2, 0).char.grapheme);
    try std.testing.expectEqualStrings("界", unicode.readCell(3, 0).char.grapheme);
    try std.testing.expectEqualStrings("!", unicode.readCell(5, 0).char.grapheme);
    for (0..8) |width| for (0..2) |height| {
        const tiny = try footer.widget().draw(ctx.withConstraints(.{}, .{ .width = @intCast(width), .height = @intCast(height) }));
        try std.testing.expect(tiny.size.width <= width and tiny.size.height <= height);
        for (tiny.buffer, 0..) |cell, col| try std.testing.expect(col + cell.char.width <= width);
    };
    footer.left = "";
    footer.right = "";
    const empty = try footer.widget().draw(ctx);
    for (empty.buffer) |cell| try std.testing.expectEqualStrings(" ", cell.char.grapheme);
}

test "Footer notice fits right, truncates in terminal cells, and the next notice replaces it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 32, .height = 4 }, .cell_size = .{} };
    var footer: Self = .{ .left = "Chat", .right = "ctrl+x stop", .notice = "Copied 12 lines" };
    const fitted = try footer.widget().draw(ctx);
    try std.testing.expectEqual(@as(u16, 1), fitted.size.height);
    for ("Copied 12 lines", 17..) |byte, col| try std.testing.expectEqual(byte, fitted.readCell(col, 0).char.grapheme[0]);
    const clipped = try footer.widget().draw(ctx.withConstraints(.{}, .{ .width = 12, .height = 4 }));
    try std.testing.expectEqual(@as(u16, 1), clipped.size.height);
    for ("Copied 12 li", 0..) |byte, col| try std.testing.expectEqual(byte, clipped.readCell(col, 0).char.grapheme[0]);
    footer.notice = "Copied 3 lines";
    const next = try footer.widget().draw(ctx);
    for ("Copied 3 lines", 18..) |byte, col| try std.testing.expectEqual(byte, next.readCell(col, 0).char.grapheme[0]);
    footer.notice = "界e\u{301}x";
    const unicode = try footer.widget().draw(ctx.withConstraints(.{}, .{ .width = 3, .height = 1 }));
    try std.testing.expectEqualStrings("界", unicode.readCell(0, 0).char.grapheme);
    try std.testing.expectEqualStrings("e\u{301}", unicode.readCell(2, 0).char.grapheme);
    footer.notice = null;
    try std.testing.expectEqualStrings("ctrl+x stop", footer.rightText());
}

test "Footer panel inset bounds both fields at wide narrow and tiny widths" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const footer: Self = .{ .left = "Settings", .right = "esc", .left_inset = 1 };
    for ([_]u16{ 0, 1, 2, 3, 4, 5, 6, 46, 140 }) |width| {
        const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 1 }, .cell_size = .{} };
        const surface = try footer.widget().draw(ctx);
        if (width > 0) try std.testing.expectEqualStrings(" ", surface.readCell(0, 0).char.grapheme);
        if (width >= 46) {
            try std.testing.expectEqualStrings("S", surface.readCell(1, 0).char.grapheme);
            try std.testing.expectEqualStrings("e", surface.readCell(width - 3, 0).char.grapheme);
            try std.testing.expectEqualStrings("c", surface.readCell(width - 1, 0).char.grapheme);
        }
    }
}

test "Footer gaps show its fill cell, and text keeps its own style" {
    const edge_cell: vaxis.Cell = .{ .char = .{ .grapheme = "▔", .width = 1 }, .style = .{ .fg = .{ .index = 4 } } };
    var footer: Self = .{ .left = "ab", .right = "y", .style = .{ .bold = true }, .fill = edge_cell };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 8, .height = 1 }, .cell_size = .{} };
    const drawn = try footer.widget().draw(ctx);
    for (2..7) |col| {
        try std.testing.expectEqualStrings("▔", drawn.readCell(@intCast(col), 0).char.grapheme);
        try std.testing.expectEqual(edge_cell.style.fg, drawn.readCell(@intCast(col), 0).style.fg);
    }
    try std.testing.expectEqualStrings("a", drawn.readCell(0, 0).char.grapheme);
    try std.testing.expect(drawn.readCell(0, 0).style.bold);
    try std.testing.expectEqualStrings("y", drawn.readCell(7, 0).char.grapheme);
}
