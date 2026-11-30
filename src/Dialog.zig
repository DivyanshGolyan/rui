const std = @import("std");
const Caps = @import("terminal.zig").Caps;
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const view = @import("overview_view.zig");
const widget_style = @import("widget_style.zig");
const Rule = @import("widgets/Rule.zig");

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
            .ground = style(caps, .{ .background = .raised }),
            .quiet = style(caps, .{ .colour = .quiet, .background = .raised }),
            .selection = style(caps, .{ .background = .selection }),
            .hover = style(caps, .{ .background = .hover }),
            .title = style(caps, .{ .colour = .strong, .background = .raised, .bold = true }),
            .caps = caps,
        };
    }

    pub fn stitch(self: Look, which: widget_style.Line) vaxis.Cell {
        return Rule.cell(self.caps.unicode, which, widget_style.of(self.caps, .{ .colour = .rule, .background = .raised }));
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

pub fn lay(ctx: vxfw.DrawContext, owner: vxfw.Widget, look: Look, content: vxfw.Surface, size: vxfw.Size) std.mem.Allocator.Error!vxfw.Surface {
    const at = origin(size, content.size);
    const children = try ctx.arena.alloc(vxfw.SubSurface, if (framed(size)) 2 else 1);
    children[0] = .{ .origin = at, .surface = content, .z_index = 1 };
    if (framed(size)) {
        children[1] = .{ .origin = .{ .row = at.row - inset.height, .col = at.col - inset.width }, .surface = try card(ctx, owner, look, content.size) };
        return .{ .size = size, .widget = owner, .buffer = &.{}, .children = children };
    }
    var cover = try vxfw.Surface.init(ctx.cell_arena, owner, size);
    @memset(cover.buffer, .{ .style = look.ground });
    cover.children = children;
    return cover;
}

fn card(ctx: vxfw.DrawContext, owner: vxfw.Widget, look: Look, content: vxfw.Size) std.mem.Allocator.Error!vxfw.Surface {
    const size: vxfw.Size = .{ .width = content.width + 2 * inset.width, .height = content.height + 2 * inset.height };
    var surface = try vxfw.Surface.init(ctx.cell_arena, owner, size);
    @memset(surface.buffer, .{ .style = look.ground });
    // The outermost ring is the edge: the same scrim as the backdrop, with an eighth
    // block on each side hugging the raised fill inside it. Corners stay plain scrim.
    const scrim = widget_style.backdrop(look.caps);
    const last_row = size.height - 1;
    const last_col = size.width - 1;
    for (0..size.height) |row| for (0..size.width) |col| {
        const on_row_edge = row == 0 or row == last_row;
        const on_col_edge = col == 0 or col == last_col;
        if (!on_row_edge and !on_col_edge) continue;
        const cell: vaxis.Cell = if (on_row_edge and on_col_edge) .{ .style = scrim } else if (row == 0)
            Rule.edge(look.caps.unicode, .top, scrim)
        else if (row == last_row)
            Rule.edge(look.caps.unicode, .bottom, scrim)
        else if (col == 0)
            Rule.edge(look.caps.unicode, .left, scrim)
        else
            Rule.edge(look.caps.unicode, .right, scrim);
        surface.writeCell(@intCast(col), @intCast(row), cell);
    };
    return surface;
}

test "A dialog lays its content centred above a ruled card when framed, and on a raised cover otherwise" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const blank: vxfw.Text = .{ .text = "" };
    for ([_]bool{ false, true }) |unicode| for ([_]u16{ 1, 20, 39, 40, 80, 200 }) |width| for ([_]u16{ 1, 9, 10, 24 }) |height| {
        const size: vxfw.Size = .{ .width = width, .height = height };
        const look: Look = .of(.{ .unicode = unicode });
        const fit = bound(size);
        try std.testing.expect(fit.width <= max_width and fit.width <= width and fit.height <= height);
        const content = try vxfw.Surface.init(a, blank.widget(), .{ .width = fit.width, .height = @min(fit.height, 5) });
        const layer = try lay(.{ .arena = a, .cell_arena = a, .min = .{}, .max = .{ .width = width, .height = height }, .cell_size = .{} }, blank.widget(), look, content, size);
        try std.testing.expectEqual(size, layer.size);
        try std.testing.expectEqual(origin(size, content.size), layer.children[0].origin);
        if (!framed(size)) {
            try std.testing.expectEqual(@as(usize, 1), layer.children.len);
            for (layer.buffer) |cell| try std.testing.expect(cell.style.eql(look.ground));
            continue;
        }
        try std.testing.expectEqual(@as(usize, 0), layer.buffer.len);
        const edge = layer.children[1];
        try std.testing.expect(edge.z_index < layer.children[0].z_index);
        try std.testing.expect(edge.origin.row >= 0 and edge.origin.col >= 0);
        try std.testing.expect(edge.origin.row + edge.surface.size.height <= height and edge.origin.col + edge.surface.size.width <= width);
        const surface = edge.surface;
        const w: usize = surface.size.width;
        const h: usize = surface.size.height;
        try std.testing.expectEqualStrings(if (unicode) "▁" else "-", surface.readCell(1, 0).char.grapheme);
        try std.testing.expectEqualStrings(if (unicode) "▔" else "-", surface.readCell(1, @intCast(h - 1)).char.grapheme);
        try std.testing.expectEqualStrings(if (unicode) "▕" else "|", surface.readCell(0, 2).char.grapheme);
        try std.testing.expectEqualStrings(if (unicode) "▏" else "|", surface.readCell(@intCast(w - 1), 2).char.grapheme);
        for (0..h) |row| for (0..w) |col| {
            const ring = row == 0 or row == h - 1 or col == 0 or col == w - 1;
            const expected = if (ring) widget_style.backdrop(look.caps).bg else look.ground.bg;
            try std.testing.expect(surface.readCell(@intCast(col), @intCast(row)).style.bg.eql(expected));
        };
    };
}
