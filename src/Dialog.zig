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

pub const Edges = struct {
    title: []const u8 = "",
    leave: []const u8 = "",
};

pub const Spot = struct {
    row: u16,
    col: u16,
    width: u16,

    pub fn contains(self: Spot, row: i16, col: i16) bool {
        return row == self.row and col >= self.col and col < @as(i32, self.col) + self.width;
    }
};

pub const leave_key = "esc";

pub const Hold = struct {
    page: ?u32 = null,
    screen: vxfw.Size = .{},
    box: vxfw.Size = .{},
    top: u16 = 0,
    leave: ?Spot = null,

    pub fn lay(self: *Hold, ctx: vxfw.DrawContext, owner: vxfw.Widget, look: Look, content: vxfw.Surface, size: vxfw.Size, edges: Edges, page: u32) std.mem.Allocator.Error!vxfw.Surface {
        if (self.page != page or !std.meta.eql(self.screen, size)) self.* = .{ .page = page, .screen = size, .top = @intCast(origin(size, content.size).row) };
        self.box = .{ .width = @max(self.box.width, content.size.width), .height = @max(self.box.height, content.size.height) };
        const room_bottom = size.height - if (framed(size)) inset.height else 0;
        self.top = @min(self.top, room_bottom -| self.box.height);
        const at: vxfw.RelativePoint = .{ .row = self.top, .col = origin(size, self.box).col };
        self.leave = leaveSpot(ctx, self.box, size, edges, at);
        if (std.meta.eql(content.size, self.box)) return layAt(ctx, owner, look, content, size, edges, at);
        var held = try vxfw.Surface.init(ctx.cell_arena, owner, self.box);
        @memset(held.buffer, .{ .style = look.ground });
        const inside = try ctx.arena.alloc(vxfw.SubSurface, 1);
        inside[0] = .{ .origin = .{ .row = 0, .col = 0 }, .surface = content };
        held.children = inside;
        held.cursor = content.cursor;
        return layAt(ctx, owner, look, held, size, edges, at);
    }
};

fn leaveSpot(ctx: vxfw.DrawContext, box: vxfw.Size, size: vxfw.Size, edges: Edges, at: vxfw.RelativePoint) ?Spot {
    if (!framed(size) or !std.mem.endsWith(u8, edges.leave, leave_key)) return null;
    const leave = cell_line.fit(ctx, edges.leave, box.width);
    if (leave.text.len != edges.leave.len) return null;
    const key: u16 = @intCast(ctx.stringWidth(leave_key));
    return .{ .row = @intCast(at.row + box.height + inset.height - 1), .col = @intCast(at.col + box.width - key), .width = key };
}

fn layAt(ctx: vxfw.DrawContext, owner: vxfw.Widget, look: Look, content: vxfw.Surface, size: vxfw.Size, edges: Edges, at: vxfw.RelativePoint) std.mem.Allocator.Error!vxfw.Surface {
    var cover = try vxfw.Surface.init(ctx.cell_arena, owner, size);
    @memset(cover.buffer, .{ .style = look.ground });
    const children = try ctx.arena.alloc(vxfw.SubSurface, if (framed(size)) 2 else 1);
    children[0] = .{ .origin = at, .surface = content, .z_index = 1 };
    if (framed(size)) children[1] = .{ .origin = .{ .row = at.row - inset.height, .col = at.col - inset.width }, .surface = try card(ctx, owner, look, content.size, edges) };
    cover.children = children;
    return cover;
}

fn lay(ctx: vxfw.DrawContext, owner: vxfw.Widget, look: Look, content: vxfw.Surface, size: vxfw.Size, edges: Edges) std.mem.Allocator.Error!vxfw.Surface {
    return layAt(ctx, owner, look, content, size, edges, origin(size, content.size));
}

fn card(ctx: vxfw.DrawContext, owner: vxfw.Widget, look: Look, content: vxfw.Size, edges: Edges) std.mem.Allocator.Error!vxfw.Surface {
    const size: vxfw.Size = .{ .width = content.width + 2 * inset.width, .height = content.height + 2 * inset.height };
    const surface = try vxfw.Surface.init(ctx.cell_arena, owner, size);
    @memset(surface.buffer, .{ .style = look.ground });
    card_box.box(surface, look.caps, true);
    try label(ctx, surface, 0, look, edges.title, inset.width, look.title);
    const leave = cell_line.fit(ctx, edges.leave, content.width);
    if (leave.text.len == edges.leave.len) try label(ctx, surface, size.height - 1, look, leave.text, size.width - inset.width - leave.width, look.quiet);
    return surface;
}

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
            const end = box.size.width - inset.width;
            try std.testing.expectEqualStrings("c", box.readCell(end - 1, box.size.height - 1).char.grapheme);
            try std.testing.expect(box.readCell(end - 1, box.size.height - 1).style.eql(look.quiet));
            try std.testing.expectEqualStrings(" ", box.readCell(end, box.size.height - 1).char.grapheme);
        }
    }
}

test "a held dialog box only grows while its page stays open, keeps its top edge, and measures afresh on a new page or screen" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const blank: vxfw.Text = .{ .text = "" };
    const look: Look = .of(.{ .unicode = true });
    const ctx: vxfw.DrawContext = .{ .arena = a, .cell_arena = a, .min = .{}, .max = .{ .width = 100, .height = 40 }, .cell_size = .{} };
    var hold: Hold = .{};
    const Step = struct { content: vxfw.Size, page: u32 = 1, screen: vxfw.Size = .{ .width = 100, .height = 40 }, box: vxfw.Size, top: u16 };
    for ([_]Step{
        .{ .content = .{ .width = 30, .height = 10 }, .box = .{ .width = 30, .height = 10 }, .top = 15 },
        .{ .content = .{ .width = 40, .height = 10 }, .box = .{ .width = 40, .height = 10 }, .top = 15 },
        .{ .content = .{ .width = 30, .height = 8 }, .box = .{ .width = 40, .height = 10 }, .top = 15 },
        .{ .content = .{ .width = 30, .height = 20 }, .box = .{ .width = 40, .height = 20 }, .top = 15 },
        .{ .content = .{ .width = 30, .height = 30 }, .box = .{ .width = 40, .height = 30 }, .top = 8 },
        .{ .content = .{ .width = 20, .height = 6 }, .page = 2, .box = .{ .width = 20, .height = 6 }, .top = 17 },
        .{ .content = .{ .width = 20, .height = 6 }, .page = 2, .screen = .{ .width = 80, .height = 24 }, .box = .{ .width = 20, .height = 6 }, .top = 9 },
    }) |step| {
        const content = try vxfw.Surface.init(a, blank.widget(), step.content);
        const layer = try hold.lay(ctx, blank.widget(), look, content, step.screen, .{}, step.page);
        const held = layer.children[0];
        try std.testing.expectEqual(step.box, held.surface.size);
        try std.testing.expectEqual(@as(i17, step.top), held.origin.row);
        try std.testing.expectEqual(@as(i17, @intCast((step.screen.width - step.box.width) / 2)), held.origin.col);
        try std.testing.expect(held.origin.row >= inset.height and held.origin.row + step.box.height + inset.height <= step.screen.height);
        if (!std.meta.eql(content.size, step.box)) try std.testing.expectEqual(content.size, held.surface.children[0].surface.size);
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

test "A held dialog's leave spot covers the esc on its bottom edge, and there is none without a frame or an esc" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const blank: vxfw.Text = .{ .text = "" };
    for ([_]Edges{ .{ .title = "Settings", .leave = "esc" }, .{ .title = "Settings", .leave = "tab · esc" }, .{ .title = "Settings" } }) |edges| for ([_]vxfw.Size{ .{ .width = 30, .height = 9 }, .{ .width = 46, .height = 30 }, .{ .width = 140, .height = 40 } }) |size| {
        const ctx: vxfw.DrawContext = .{ .arena = a, .cell_arena = a, .min = .{}, .max = .{ .width = size.width, .height = size.height }, .cell_size = .{} };
        const content = try vxfw.Surface.init(a, blank.widget(), .{ .width = bound(size).width, .height = 4 });
        var hold: Hold = .{};
        const layer = try hold.lay(ctx, blank.widget(), .of(.{ .unicode = true }), content, size, edges, 0);
        const spot = hold.leave orelse {
            try std.testing.expect(!framed(size) or edges.leave.len == 0);
            continue;
        };
        try std.testing.expect(framed(size) and edges.leave.len > 0);
        const card_at = layer.children[1].origin;
        for (leave_key, 0..) |byte, i| {
            const cell = layer.children[1].surface.readCell(@intCast(spot.col + i - @as(usize, @intCast(card_at.col))), @intCast(spot.row - @as(usize, @intCast(card_at.row))));
            try std.testing.expectEqualStrings(&.{byte}, cell.char.grapheme);
        }
        try std.testing.expect(spot.contains(@intCast(spot.row), @intCast(spot.col)) and !spot.contains(@intCast(spot.row), @intCast(spot.col + spot.width)));
    };
}
