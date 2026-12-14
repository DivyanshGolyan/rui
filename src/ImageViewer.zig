const std = @import("std");
const glyphs = @import("widgets/glyphs.zig");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const Caps = @import("terminal.zig").Caps;
const Dialog = @import("Dialog.zig");
const tile_layout = @import("tile_layout.zig");
const Self = @This();

pub const Keys = enum { draft, history };

pub const Props = struct {
    image: ?vaxis.Image,
    at: usize,
    count: usize,
    caps: Caps,
    keys: Keys = .draft,
};

props: Props = .{ .image = null, .at = 0, .count = 1, .caps = .{} },
hold: Dialog.Hold = .{},

pub fn present(self: *Self, props: Props) void {
    std.debug.assert(props.at < props.count);
    const same = props.at == self.props.at and (if (props.image) |shown| if (self.props.image) |had| shown.id == had.id else false else self.props.image == null);
    if (!same) self.hold = .{};
    self.props = props;
}

pub fn widget(self: *Self) vxfw.Widget {
    return .{ .userdata = self, .drawFn = draw };
}

fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *Self = @ptrCast(@alignCast(raw));
    const size = ctx.max.size();
    const look: Dialog.Look = .of(self.props.caps);
    const frame: vxfw.Size = if (Dialog.framed(size)) .{ .width = 2 * Dialog.inset.width, .height = 2 * Dialog.inset.height } else .{};
    const room: vxfw.Size = .{ .width = size.width -| frame.width, .height = size.height -| frame.height };
    const title = try std.fmt.allocPrint(ctx.arena, "Image {d} of {d}", .{ self.props.at + 1, self.props.count });
    const arrows = if (self.props.caps.unicode) "← →" else "< >";
    const remove = if (self.props.caps.unicode) "⌫ remove" else "backspace remove";
    const dot = try std.fmt.allocPrint(ctx.arena, " {s} ", .{glyphs.of(self.props.caps.unicode).dot});
    const leave = switch (self.props.keys) {
        .history => "esc",
        .draft => if (self.props.count > 1)
            try std.fmt.allocPrint(ctx.arena, "{s}{s}{s}{s}esc", .{ arrows, dot, remove, dot })
        else
            try std.fmt.allocPrint(ctx.arena, "{s}{s}esc", .{ remove, dot }),
    };
    const label = try std.fmt.allocPrint(ctx.arena, "[Image {d}]", .{self.props.at + 1});
    const fit = if (self.props.image) |image| fit: {
        if (ctx.cell_size.width == 0 or ctx.cell_size.height == 0 or room.width == 0 or room.height == 0) break :fit null;
        break :fit tile_layout.fitted(image.width, image.height, ctx.cell_size, room);
    } else null;
    const shown: vxfw.Size = if (fit) |picture| picture.size else .{ .width = @intCast(@min(label.len, room.width)), .height = @min(1, room.height) };
    const edges = @max(ctx.stringWidth(title) + 2, ctx.stringWidth(leave));
    const content = try vxfw.Surface.init(ctx.cell_arena, self.widget(), .{ .width = @intCast(@min(room.width, @max(shown.width, edges))), .height = shown.height });
    @memset(content.buffer, .{ .style = look.ground });
    if (content.size.width != 0 and content.size.height != 0) {
        const col = (content.size.width - shown.width) / 2;
        if (fit) |picture| {
            const placement = try ctx.cell_arena.create(vaxis.Image.Placement);
            placement.* = .{ .img_id = self.props.image.?.id, .options = picture.options };
            content.writeCell(col, 0, .{ .image = placement, .style = look.ground });
        } else {
            _ = @import("Chip.zig").print(content, ctx.withWidthMethod(.unicode), col, 0, label, look.quiet, content.size.width);
        }
    }
    return self.hold.lay(ctx, self.widget(), look, content, size, .{ .title = title, .leave = leave }, @intCast(self.props.at));
}

test "the viewer clears the screen and fits the shown image by its shape in the middle of the lit box" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var viewer: Self = .{};
    const Case = struct { size: vxfw.Size, image: vaxis.Image, at: vxfw.RelativePoint, fit: vxfw.Size };
    const cell: vxfw.Size = .{ .width = 10, .height = 20 };
    const cases = [_]Case{
        .{ .size = .{ .width = 140, .height = 40 }, .image = .init(3, 1920, 1080), .at = .{ .row = 2, .col = 3 + 3 }, .fit = .{ .width = 128, .height = 36 } },
        .{ .size = .{ .width = 140, .height = 40 }, .image = .init(4, 100, 400), .at = .{ .row = 2, .col = 3 + 58 }, .fit = .{ .width = 18, .height = 36 } },
        .{ .size = .{ .width = 30, .height = 8 }, .image = .init(5, 300, 160), .at = .{ .row = 0, .col = 0 }, .fit = .{ .width = 30, .height = 8 } },
    };
    for (cases) |case| {
        viewer.present(.{ .image = case.image, .at = 1, .count = 3, .caps = .{ .unicode = true } });
        const layer = try viewer.widget().draw(.{ .arena = allocator, .cell_arena = allocator, .min = .{}, .max = .{ .width = case.size.width, .height = case.size.height }, .cell_size = cell });
        try std.testing.expectEqual(case.size, layer.size);
        const content = layer.children[0];
        var found: ?vxfw.RelativePoint = null;
        for (0..content.surface.size.height) |row| for (0..content.surface.size.width) |col| {
            const placed = content.surface.readCell(@intCast(col), @intCast(row)).image orelse continue;
            try std.testing.expect(found == null);
            found = .{ .row = content.origin.row + @as(i17, @intCast(row)), .col = content.origin.col + @as(i17, @intCast(col)) };
            try std.testing.expectEqual(case.image.id, placed.img_id);
            try std.testing.expect(placed.options.clip_region == null);
            const fit = placed.options.size.?;
            try std.testing.expect((fit.cols == null) != (fit.rows == null));
            if (fit.cols) |cols| try std.testing.expectEqual(case.fit.width, cols);
            if (fit.rows) |rows| try std.testing.expectEqual(case.fit.height, rows);
            try std.testing.expectEqual(case.fit.height, content.surface.size.height);
        };
        try std.testing.expectEqual(case.at, found.?);
    }
}

test "the viewer's box names the image and its keys, and shows the label when the terminal has no image for it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var viewer: Self = .{};
    const Case = struct { count: u8, image: ?vaxis.Image, title: []const u8, keys: []const u8 };
    for ([_]Case{
        .{ .count = 3, .image = .init(3, 1920, 1080), .title = "Image 2 of 3", .keys = "← → · ⌫ remove · esc" },
        .{ .count = 2, .image = null, .title = "Image 2 of 2", .keys = "← → · ⌫ remove · esc" },
    }) |case| {
        viewer.present(.{ .image = case.image, .at = 1, .count = case.count, .caps = .{ .unicode = true } });
        const layer = try viewer.widget().draw(.{ .arena = allocator, .cell_arena = allocator, .min = .{}, .max = .{ .width = 100, .height = 30 }, .cell_size = .{ .width = 10, .height = 20 } });
        const box = layer.children[1].surface;
        var rows: [2]std.ArrayList(u8) = .{ .empty, .empty };
        for ([_]u16{ 0, box.size.height - 1 }, &rows) |row, *text| for (0..box.size.width) |col| try text.appendSlice(allocator, box.readCell(@intCast(col), row).char.grapheme);
        try std.testing.expect(std.mem.indexOf(u8, rows[0].items, case.title) != null);
        try std.testing.expect(std.mem.indexOf(u8, rows[1].items, case.keys) != null);
        const content = layer.children[0].surface;
        var middle: std.ArrayList(u8) = .empty;
        for (0..content.size.width) |col| try middle.appendSlice(allocator, content.readCell(@intCast(col), content.size.height / 2).char.grapheme);
        try std.testing.expectEqual(case.image == null, std.mem.indexOf(u8, middle.items, "[Image 2]") != null);
    }
    viewer.present(.{ .image = null, .at = 0, .count = 1, .caps = .{ .unicode = true } });
    const single = try viewer.widget().draw(.{ .arena = allocator, .cell_arena = allocator, .min = .{}, .max = .{ .width = 100, .height = 30 }, .cell_size = .{} });
    const bottom = single.children[1].surface;
    var last: std.ArrayList(u8) = .empty;
    for (0..bottom.size.width) |col| try last.appendSlice(allocator, bottom.readCell(@intCast(col), bottom.size.height - 1).char.grapheme);
    try std.testing.expect(std.mem.indexOf(u8, last.items, "← →") == null and std.mem.indexOf(u8, last.items, "⌫ remove · esc") != null);
}

test "a sent message's image has no remove and no arrows in its keys, only esc" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var viewer: Self = .{};
    for ([_]bool{ true, false }) |unicode| {
        viewer.present(.{ .image = .init(3, 1920, 1080), .at = 1, .count = 3, .caps = .{ .unicode = unicode }, .keys = .history });
        const layer = try viewer.widget().draw(.{ .arena = allocator, .cell_arena = allocator, .min = .{}, .max = .{ .width = 100, .height = 30 }, .cell_size = .{ .width = 10, .height = 20 } });
        const box = layer.children[1].surface;
        var title: std.ArrayList(u8) = .empty;
        var keys: std.ArrayList(u8) = .empty;
        for (0..box.size.width) |col| try title.appendSlice(allocator, box.readCell(@intCast(col), 0).char.grapheme);
        for (0..box.size.width) |col| try keys.appendSlice(allocator, box.readCell(@intCast(col), box.size.height - 1).char.grapheme);
        try std.testing.expect(std.mem.indexOf(u8, title.items, "Image 2 of 3") != null);
        try std.testing.expect(std.mem.indexOf(u8, keys.items, "esc") != null);
        try std.testing.expect(std.mem.indexOf(u8, keys.items, "remove") == null);
        try std.testing.expect(std.mem.indexOf(u8, keys.items, "⌫") == null);
        try std.testing.expect(std.mem.indexOf(u8, keys.items, "backspace") == null);
        try std.testing.expect(std.mem.indexOf(u8, keys.items, "<") == null and std.mem.indexOf(u8, keys.items, "←") == null);
    }
}
