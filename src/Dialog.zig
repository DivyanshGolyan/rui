const std = @import("std");
const Caps = @import("terminal.zig").Caps;
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const view = @import("overview_view.zig");
const widget_style = @import("widget_style.zig");
const Rule = @import("widgets/Rule.zig");
const card_box = @import("card_box.zig");
const cell_line = @import("widgets/cell_line.zig");

pub const max_width: u16 = 72;
pub const min_framed: vxfw.Size = .{ .width = 40, .height = 10 };
pub const inset: vxfw.Size = .{ .width = 3, .height = 2 };

pub const Look = struct {
    ground: vaxis.Style,
    quiet: vaxis.Style,
    selection: vaxis.Style,
    hover: vaxis.Style,
    title: vaxis.Style,
    caps: Caps,

    pub fn of(caps: Caps) Look {
        const style = widget_style.of;
        return .{
            .ground = style(caps, .{}),
            .quiet = style(caps, .{ .colour = .quiet }),
            .selection = style(caps, .{ .background = .selection }),
            .hover = style(caps, .{ .background = .hover }),
            .title = style(caps, .{ .colour = .strong, .bold = true }),
            .caps = caps,
        };
    }

    pub fn rule(self: Look, which: widget_style.Line) vaxis.Cell {
        return Rule.cell(self.caps.unicode, which, widget_style.of(self.caps, .{ .colour = .rule }));
    }
};

pub fn framed(size: vxfw.Size) bool {
    return size.width >= min_framed.width and size.height >= min_framed.height;
}

pub fn bound(size: vxfw.Size) vxfw.Size {
    const frame: vxfw.Size = if (framed(size)) .{ .width = 2 * inset.width, .height = 2 * inset.height } else .{};
    return .{ .width = @min(size.width - frame.width, max_width), .height = size.height - frame.height };
}

pub fn origin(size: vxfw.Size, content: vxfw.Size) vxfw.RelativePoint {
    return .{ .row = @intCast((size.height - content.height) / 2), .col = @intCast((size.width - content.width) / 2) };
}

/// The labels a dialog's box carries on its edges, as the composer carries its name: what the dialog is on the top edge,
/// and the key that leaves it on the bottom edge.
pub const Edges = struct {
    title: []const u8 = "",
    leave: []const u8 = "",
};

/// Lays `content` centred on a cleared screen of page ground: while a dialog is open it is the only thing shown. When the
/// screen is large enough the content sits in the composer's closed box, lit, since the keyboard is in the dialog, with
/// `edges` on its top and bottom edges.
pub fn lay(ctx: vxfw.DrawContext, owner: vxfw.Widget, look: Look, content: vxfw.Surface, size: vxfw.Size, edges: Edges) std.mem.Allocator.Error!vxfw.Surface {
    const at = origin(size, content.size);
    var cover = try vxfw.Surface.init(ctx.cell_arena, owner, size);
    @memset(cover.buffer, .{ .style = look.ground });
    const children = try ctx.arena.alloc(vxfw.SubSurface, if (framed(size)) 2 else 1);
    children[0] = .{ .origin = at, .surface = content, .z_index = 1 };
    if (framed(size)) children[1] = .{ .origin = .{ .row = at.row - inset.height, .col = at.col - inset.width }, .surface = try card(ctx, owner, look, content.size, edges) };
    cover.children = children;
    return cover;
}

fn card(ctx: vxfw.DrawContext, owner: vxfw.Widget, look: Look, content: vxfw.Size, edges: Edges) std.mem.Allocator.Error!vxfw.Surface {
    const size: vxfw.Size = .{ .width = content.width + 2 * inset.width, .height = content.height + 2 * inset.height };
    const surface = try vxfw.Surface.init(ctx.cell_arena, owner, size);
    @memset(surface.buffer, .{ .style = look.ground });
    card_box.box(surface, look.caps, true);
    // The title starts where the content starts; the key ends where the content ends, and is left off when it does not
    // fit whole, since half a key name tells the user nothing.
    try label(ctx, surface, 0, look, edges.title, inset.width, look.title);
    const leave = cell_line.fit(ctx, edges.leave, content.width);
    if (leave.text.len == edges.leave.len) try label(ctx, surface, size.height - 1, look, leave.text, size.width - inset.width - leave.width, look.quiet);
    return surface;
}

/// Draws `text` on edge row `row` of the box at column `start`, then turns the rest of the row between the corners
/// into the box's line through `card_box.edge`, the one rule for labels on a box edge.
fn label(ctx: vxfw.DrawContext, surface: vxfw.Surface, row: u16, look: Look, text: []const u8, start: u16, style: vaxis.Style) std.mem.Allocator.Error!void {
    if (text.len == 0) return;
    const width = surface.size.width - 2;
    const inner = try vxfw.Surface.init(ctx.arena, surface.widget, .{ .width = width, .height = 1 });
    @memset(inner.buffer, .{ .style = look.ground });
    _ = cell_line.paint(ctx, inner, text, start - 1, 0, style, width - (inset.width - 1));
    card_box.edge(inner, 0, look.caps, true);
    @memcpy(surface.buffer[@as(usize, row) * surface.size.width + 1 ..][0..width], inner.buffer);
}

test "A dialog clears the screen to page ground and lays its content centred in the lit composer box when framed" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const blank: vxfw.Text = .{ .text = "" };
    for ([_]bool{ false, true }) |unicode| for ([_]u16{ 1, 20, 39, 40, 80, 200 }) |width| for ([_]u16{ 1, 9, 10, 24 }) |height| {
        const size: vxfw.Size = .{ .width = width, .height = height };
        const caps: Caps = .{ .unicode = unicode };
        const look: Look = .of(caps);
        const fit = bound(size);
        try std.testing.expect(fit.width <= max_width and fit.width <= width and fit.height <= height);
        const content = try vxfw.Surface.init(a, blank.widget(), .{ .width = fit.width, .height = @min(fit.height, 5) });
        const layer = try lay(.{ .arena = a, .cell_arena = a, .min = .{}, .max = .{ .width = width, .height = height }, .cell_size = .{} }, blank.widget(), look, content, size, .{});
        try std.testing.expectEqual(size, layer.size);
        try std.testing.expectEqual(origin(size, content.size), layer.children[0].origin);
        // Nothing of the screen behind shows: every cell outside the dialog is page ground.
        for (layer.buffer) |cell| try std.testing.expect(cell.style.eql(widget_style.of(caps, .{})) and std.mem.eql(u8, cell.char.grapheme, " "));
        try std.testing.expectEqual(@as(usize, if (framed(size)) 2 else 1), layer.children.len);
        if (!framed(size)) continue;
        const edge = layer.children[1];
        try std.testing.expect(edge.z_index < layer.children[0].z_index);
        try std.testing.expect(edge.origin.row >= 0 and edge.origin.col >= 0);
        try std.testing.expect(edge.origin.row + edge.surface.size.height <= height and edge.origin.col + edge.surface.size.width <= width);
        const surface = edge.surface;
        const w: u16 = surface.size.width;
        const h: u16 = surface.size.height;
        const lit = widget_style.frame(caps, .horizontal, true);
        for ([_][2]u16{ .{ 0, 0 }, .{ 1, 0 }, .{ w - 1, 0 }, .{ 0, 2 }, .{ w - 1, 2 }, .{ 0, h - 1 }, .{ 1, h - 1 }, .{ w - 1, h - 1 } }, [_]widget_style.Line{ .top_left, .horizontal, .top_right, .vertical, .vertical, .bottom_left, .horizontal, .bottom_right }) |at, which| {
            const cell = surface.readCell(at[0], at[1]);
            try std.testing.expectEqualStrings(widget_style.frame(caps, which, true).char.grapheme, cell.char.grapheme);
            try std.testing.expect(cell.style.eql(lit.style));
        }
        for (1..h - 1) |row| for (1..w - 1) |col| try std.testing.expect(surface.readCell(@intCast(col), @intCast(row)).style.eql(look.ground));
    };
}

test "A dialog's box carries its title on the top edge and its leave key on the bottom edge, inside the content's columns" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const blank: vxfw.Text = .{ .text = "" };
    const Case = struct { width: u16, edges: Edges, top: []const u8, bottom: []const u8 };
    const cases = [_]Case{
        .{ .width = 14, .edges = .{ .title = "Settings", .leave = "esc" }, .top = "╭─ Settings ─────╮", .bottom = "╰─────────── esc ─╯" },
        .{ .width = 6, .edges = .{ .title = "Settings", .leave = "esc" }, .top = "╭─ Settin ─╮", .bottom = "╰───── esc ─╯" },
        .{ .width = 2, .edges = .{ .title = "", .leave = "esc" }, .top = "╭──────╮", .bottom = "╰────────╯" },
        .{ .width = 8, .edges = .{}, .top = "╭────────────╮", .bottom = "╰────────────╯" },
    };
    for (cases) |case| {
        const caps: Caps = .{ .unicode = true };
        const look: Look = .of(caps);
        const content = try vxfw.Surface.init(a, blank.widget(), .{ .width = case.width, .height = 2 });
        const ctx: vxfw.DrawContext = .{ .arena = a, .cell_arena = a, .min = .{}, .max = .{ .width = 80, .height = 24 }, .cell_size = .{} };
        const box = (try lay(ctx, blank.widget(), look, content, .{ .width = 80, .height = 24 }, case.edges)).children[1].surface;
        for ([_]u16{ 0, box.size.height - 1 }, [_][]const u8{ case.top, case.bottom }) |row, expected| {
            var shown: std.ArrayList(u8) = .empty;
            for (0..box.size.width) |col| try shown.appendSlice(a, box.readCell(@intCast(col), row).char.grapheme);
            const words = std.mem.trim(u8, std.mem.trim(u8, expected, "╭╮╰╯"), "─ ");
            if (words.len == 0) {
                // No label: the edge is the box's line from corner to corner.
                try std.testing.expect(std.mem.indexOf(u8, shown.items, " ") == null);
            } else {
                const at = std.mem.indexOf(u8, shown.items, words).?;
                try std.testing.expectEqualStrings(" ", shown.items[at - 1 ..][0..1]);
                try std.testing.expectEqualStrings(" ", shown.items[at + words.len ..][0..1]);
            }
        }
        const top = box.readCell(inset.width, 0);
        if (case.edges.title.len > 0) {
            try std.testing.expect(top.style.eql(look.title));
            try std.testing.expectEqualStrings(case.edges.title[0..1], top.char.grapheme);
        }
        if (case.edges.leave.len > 0 and case.edges.leave.len <= case.width) {
            // The key ends where the content ends: the box's inset is the ground cell and one cell of line before the corner.
            const end = box.size.width - inset.width;
            try std.testing.expectEqualStrings("c", box.readCell(end - 1, box.size.height - 1).char.grapheme);
            try std.testing.expect(box.readCell(end - 1, box.size.height - 1).style.eql(look.quiet));
            try std.testing.expectEqualStrings(" ", box.readCell(end, box.size.height - 1).char.grapheme);
        }
    }
}

test "A dialog's content sits centred on the screen, and its box reaches three columns and two rows past it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const blank: vxfw.Text = .{ .text = "" };
    const Row = struct { screen: vxfw.Size, content: vxfw.Size, at: vxfw.RelativePoint };
    for ([_]Row{
        .{ .screen = .{ .width = 80, .height = 24 }, .content = .{ .width = 72, .height = 6 }, .at = .{ .row = 9, .col = 4 } },
        .{ .screen = .{ .width = 81, .height = 25 }, .content = .{ .width = 72, .height = 6 }, .at = .{ .row = 9, .col = 4 } },
        .{ .screen = .{ .width = 40, .height = 10 }, .content = .{ .width = 34, .height = 6 }, .at = .{ .row = 2, .col = 3 } },
        .{ .screen = .{ .width = 39, .height = 9 }, .content = .{ .width = 39, .height = 9 }, .at = .{ .row = 0, .col = 0 } },
        .{ .screen = .{ .width = 7, .height = 3 }, .content = .{ .width = 4, .height = 2 }, .at = .{ .row = 0, .col = 1 } },
    }) |row| {
        const content = try vxfw.Surface.init(a, blank.widget(), row.content);
        const layer = try lay(.{ .arena = a, .cell_arena = a, .min = .{}, .max = .{ .width = row.screen.width, .height = row.screen.height }, .cell_size = .{} }, blank.widget(), .of(.{}), content, row.screen, .{});
        try std.testing.expectEqual(row.at, layer.children[0].origin);
        if (!framed(row.screen)) continue;
        const box = layer.children[1];
        try std.testing.expectEqual(vxfw.RelativePoint{ .row = row.at.row - 2, .col = row.at.col - 3 }, box.origin);
        try std.testing.expectEqual(vxfw.Size{ .width = row.content.width + 6, .height = row.content.height + 4 }, box.surface.size);
    }
}
