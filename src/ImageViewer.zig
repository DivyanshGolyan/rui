//! One held image shown big: the screen cleared to page ground and the image fitted by its shape in the middle of the
//! lit dialog box, which says on its top edge which image this is and on its bottom edge the keys it takes. A terminal
//! cannot draw over an image, so nothing else shares its cells.
const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const Caps = @import("terminal.zig").Caps;
const Dialog = @import("Dialog.zig");
const tile_layout = @import("tile_layout.zig");
const Self = @This();

/// Which keys the viewer takes: a draft image's move, remove and close, or a sent message's image, which only closes.
pub const Keys = enum { draft, history };

pub const Props = struct {
    /// The shown image as the terminal holds it; null when the terminal has none for it, so its label stands in.
    image: ?vaxis.Image,
    at: usize,
    count: usize,
    caps: Caps,
    keys: Keys = .draft,
};

props: Props = .{ .image = null, .at = 0, .count = 1, .caps = .{} },
/// The box the viewer keeps while one image stays shown.
hold: Dialog.Hold = .{},

pub fn present(self: *Self, props: Props) void {
    std.debug.assert(props.at < props.count);
    // Another image is another page: its box is measured afresh.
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
    const dot = if (self.props.caps.unicode) " · " else " - ";
    const leave = switch (self.props.keys) {
        .history => "esc",
        .draft => if (self.props.count > 1)
            try std.fmt.allocPrint(ctx.arena, "{s}{s}{s}{s}esc", .{ arrows, dot, remove, dot })
        else
            try std.fmt.allocPrint(ctx.arena, "{s}{s}esc", .{ remove, dot }),
    };
    const label = try std.fmt.allocPrint(ctx.arena, "[Image {d}]", .{self.props.at + 1});
    const image = if (self.props.image != null and ctx.cell_size.width != 0 and ctx.cell_size.height != 0 and room.width != 0 and room.height != 0) self.props.image.? else null;
    const shown: vxfw.Size = if (image) |picture| tile_layout.fitted(picture.width, picture.height, ctx.cell_size, room) else .{ .width = @intCast(@min(label.len, room.width)), .height = @min(1, room.height) };
    // The box wraps what it shows, widened only so its edges keep the title and keys whole.
    const edges = @max(ctx.stringWidth(title) + 2, ctx.stringWidth(leave));
    const content = try vxfw.Surface.init(ctx.cell_arena, self.widget(), .{ .width = @intCast(@min(room.width, @max(shown.width, edges))), .height = shown.height });
    @memset(content.buffer, .{ .style = look.ground });
    if (content.size.width != 0 and content.size.height != 0) {
        const col = (content.size.width - shown.width) / 2;
        if (image) |picture| {
            const placement = try ctx.cell_arena.create(vaxis.Image.Placement);
            placement.* = .{ .img_id = picture.id, .options = .{ .size = .{ .cols = shown.width, .rows = shown.height } } };
            content.writeCell(col, 0, .{ .image = placement, .style = look.ground });
        } else {
            _ = @import("Chip.zig").print(content, .unicode, col, 0, label, look.quiet, content.size.width);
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
        // 140x40 framed: the content is 134x36 cells (1340x720 px) at row 2, column 3; 1920x1080 is height-bound at 36
        // rows and 128 columns, centred 3 columns in.
        .{ .size = .{ .width = 140, .height = 40 }, .image = .init(3, 1920, 1080), .at = .{ .row = 2, .col = 3 + 3 }, .fit = .{ .width = 128, .height = 36 } },
        // A tall image is height-bound too, and narrow: 18 columns, centred 58 columns in.
        .{ .size = .{ .width = 140, .height = 40 }, .image = .init(4, 100, 400), .at = .{ .row = 2, .col = 3 + 58 }, .fit = .{ .width = 18, .height = 36 } },
        // Too small to frame: the image takes the whole screen's room.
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
            try std.testing.expectEqual(@as(?u16, case.fit.width), placed.options.size.?.cols);
            try std.testing.expectEqual(@as(?u16, case.fit.height), placed.options.size.?.rows);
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
