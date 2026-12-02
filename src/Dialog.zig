const std = @import("std");
const Caps = @import("terminal.zig").Caps;
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const view = @import("overview_view.zig");
const widget_style = @import("widget_style.zig");
const Rule = @import("widgets/Rule.zig");
const card_box = @import("card_box.zig");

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

/// Lays `content` centred on a cleared screen of page ground: while a dialog is open it is the only thing shown. When the
/// screen is large enough the content sits in the composer's closed box, lit, since the keyboard is in the dialog.
pub fn lay(ctx: vxfw.DrawContext, owner: vxfw.Widget, look: Look, content: vxfw.Surface, size: vxfw.Size) std.mem.Allocator.Error!vxfw.Surface {
    const at = origin(size, content.size);
    var cover = try vxfw.Surface.init(ctx.cell_arena, owner, size);
    @memset(cover.buffer, .{ .style = look.ground });
    const children = try ctx.arena.alloc(vxfw.SubSurface, if (framed(size)) 2 else 1);
    children[0] = .{ .origin = at, .surface = content, .z_index = 1 };
    if (framed(size)) children[1] = .{ .origin = .{ .row = at.row - inset.height, .col = at.col - inset.width }, .surface = try card(ctx, owner, look, content.size) };
    cover.children = children;
    return cover;
}

fn card(ctx: vxfw.DrawContext, owner: vxfw.Widget, look: Look, content: vxfw.Size) std.mem.Allocator.Error!vxfw.Surface {
    const size: vxfw.Size = .{ .width = content.width + 2 * inset.width, .height = content.height + 2 * inset.height };
    const surface = try vxfw.Surface.init(ctx.cell_arena, owner, size);
    @memset(surface.buffer, .{ .style = look.ground });
    card_box.box(surface, look.caps, true);
    return surface;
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
        const layer = try lay(.{ .arena = a, .cell_arena = a, .min = .{}, .max = .{ .width = width, .height = height }, .cell_size = .{} }, blank.widget(), look, content, size);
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
