const std = @import("std");
const print = @import("Chip.zig").print;
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const Caps = @import("terminal.zig").Caps;
const Dialog = @import("Dialog.zig");
const tile_layout = @import("tile_layout.zig");
const model = @import("image_viewer.zig");
const Self = @This();

pub const Props = struct {
    image: ?vaxis.Image,
    at: usize,
    count: usize,
    caps: Caps,
    keys: model.Shown = .draft,
};

props: Props = .{ .image = null, .at = 0, .count = 1, .caps = .{} },
viewport: model.Viewport = .{},
layout: ?struct { room: vxfw.Size, inset: vxfw.Size, cell: vxfw.Size } = null,
controls: ?std.enums.EnumArray(model.Key, ?Dialog.Spot) = null,

pub fn present(self: *Self, props: Props) void {
    std.debug.assert(props.at < props.count);
    const changed = props.at != self.props.at or props.keys != self.props.keys;
    self.props = props;
    if (changed) {
        self.controls = null;
        self.viewport = .{};
        if (self.layout != null) _ = self.picture();
    }
}

pub fn handle(self: *Self, shown: model.Shown, event: vxfw.Event) model.Effect {
    switch (event) {
        .key_press => |press| {
            const key = @import("tui_keys.zig").viewerKey(@import("keypress.zig").classify(press)) orelse return .none;
            return self.viewport.key(shown, key);
        },
        .mouse => |mouse| return self.pointer(shown, mouse),
        .focus_out => self.viewport.cancelDrag(),
        else => {},
    }
    return .none;
}

fn pointer(self: *Self, shown: model.Shown, mouse: vaxis.Mouse) model.Effect {
    const controls = self.controls orelse return .none;
    if (mouse.type == .press and mouse.button == .left) {
        for (std.enums.values(model.Key)) |key| {
            const spot = controls.get(key) orelse continue;
            if (spot.contains(mouse.row, mouse.col)) return self.viewport.key(shown, key);
        }
    }
    const gesture: model.Gesture = switch (mouse.type) {
        .press => if (mouse.mods.alt or mouse.mods.shift or mouse.mods.ctrl) return .none else switch (mouse.button) {
            .wheel_up => .zoom_in,
            .wheel_down => .zoom_out,
            .middle => .toggle,
            .left => .grab,
            else => return .none,
        },
        .drag => if (mouse.button == .left) .drag else return .none,
        .release => .release,
        .motion => return .none,
    };
    return self.viewport.pointer(gesture, mouse.col, mouse.row);
}

pub fn widget(self: *Self) vxfw.Widget {
    return .{ .userdata = self, .drawFn = draw };
}

fn picture(self: *Self) ?tile_layout.Preview {
    const layout = self.layout.?;
    const image = self.props.image orelse return null;
    if (layout.cell.width == 0 or layout.cell.height == 0 or layout.room.width == 0 or layout.room.height == 0) return null;
    const room = layout.room;
    const cell = layout.cell;
    var fit = tile_layout.fitted(image.width, image.height, cell, room);
    fit.options.z_index = 1;
    if (image.width == 0 or image.height == 0 or image.width > 65535 or image.height > 65535) {
        self.viewport = .{};
        return fit;
    }
    const width = @as(f64, @floatFromInt(image.width)) / @as(f64, @floatFromInt(cell.width));
    const height = @as(f64, @floatFromInt(image.height)) / @as(f64, @floatFromInt(cell.height));
    const factor = if (fit.options.size.?.cols != null) @as(f64, @floatFromInt(room.width)) / width else @as(f64, @floatFromInt(room.height)) / height;
    const crop = self.viewport.crop(.{
        .x = .{ .fit_cells = width * factor, .pixels = @intCast(image.width), .room = room.width, .inset = layout.inset.width },
        .y = .{ .fit_cells = height * factor, .pixels = @intCast(image.height), .room = room.height, .inset = layout.inset.height },
    }) orelse return fit;
    return .{ .size = .{ .width = crop.x.cells, .height = crop.y.cells }, .options = .{
        .z_index = 2,
        .size = .{ .cols = crop.x.cells, .rows = crop.y.cells },
        .clip_region = .{ .x = crop.x.start, .y = crop.y.start, .width = crop.x.length, .height = crop.y.length },
    } };
}

fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *Self = @ptrCast(@alignCast(raw));
    const size = ctx.max.size();
    const look: Dialog.Look = .of(self.props.caps);
    const framed = Dialog.framed(size);
    const inset: vxfw.Size = if (framed) Dialog.inset else .{};
    const footer = !framed and size.height > 1;
    const room: vxfw.Size = .{ .width = size.width - 2 * inset.width, .height = size.height - 2 * inset.height - @as(u16, @intFromBool(footer)) };
    const title = try std.fmt.allocPrint(ctx.arena, "Image {d} of {d}", .{ self.props.at + 1, self.props.count });
    const content = try vxfw.Surface.init(ctx.cell_arena, self.widget(), .{ .width = room.width, .height = size.height - 2 * inset.height });
    @memset(content.buffer, .{ .style = look.ground });
    self.layout = .{ .cell = ctx.cell_size, .room = room, .inset = inset };
    if (self.picture()) |preview| {
        const placement = try ctx.cell_arena.create(vaxis.Image.Placement);
        placement.* = .{ .img_id = self.props.image.?.id, .options = preview.options };
        content.writeCell((room.width - preview.size.width) / 2, (room.height - preview.size.height) / 2, .{ .image = placement, .style = look.ground });
    } else {
        self.viewport = .{};
        const label = try std.fmt.allocPrint(ctx.arena, "[Image {d}]", .{self.props.at + 1});
        _ = print(content, ctx, (room.width -| @as(u16, @intCast(label.len))) / 2, room.height / 2, label, look.quiet, room.width);
    }
    var hold: Dialog.Hold = .{};
    const layer = try hold.lay(ctx, self.widget(), look, content, size, .{ .title = title }, 0);
    self.controls = .initFill(null);
    if (framed or footer) try self.shortcuts(ctx, if (framed) layer.children[1].surface else content, look, inset.width);
    return layer;
}

fn shortcuts(self: *Self, ctx: vxfw.DrawContext, surface: vxfw.Surface, look: Dialog.Look, margin: u16) !void {
    const row = surface.size.height - 1;
    const width = surface.size.width - 2 * margin;
    const zoomed = self.viewport.ticks != 0;
    const browse = !zoomed and self.props.keys == .draft and self.props.count > 1;
    const graphics = self.viewport.drawn != null;
    const escape = if (width < 3) "x" else if (width < 24) "esc" else if (zoomed) "esc Fit" else "esc Close";
    const level = if (zoomed) try std.fmt.allocPrint(ctx.arena, "{d}%", .{@as(u16, @intFromFloat(@round(self.viewport.scale() * 100)))}) else "Fit";
    const hint = if (!zoomed) "Scroll to zoom" else if (width >= 58) "Drag or arrows to pan  Scroll to zoom" else if (width >= 31) "Drag to pan" else "Pan";
    const Item = struct { text: []const u8, key: ?model.Key = null, show: bool = true, disabled: bool = false };
    var end = surface.size.width - margin;
    const gap: u16 = if (width >= 34) 2 else 1;
    for ([_]Item{
        .{ .text = escape, .key = .escape },
        .{ .text = "+", .key = .zoom_in, .show = graphics, .disabled = self.viewport.ticks == 16 },
        .{ .text = "-", .key = .zoom_out, .show = graphics, .disabled = !zoomed },
        .{ .text = if (look.caps.unicode) "→" else ">", .key = .right, .show = browse, .disabled = self.props.at + 1 == self.props.count },
        .{ .text = if (look.caps.unicode) "←" else "<", .key = .left, .show = browse, .disabled = self.props.at == 0 },
        .{ .text = level, .show = graphics },
        .{ .text = hint, .show = graphics },
    }) |item| {
        if (!item.show) continue;
        const cells: u16 = @intCast(ctx.stringWidth(item.text));
        if (end < margin + cells) break;
        const start = end - cells;
        if (margin > 0) {
            @memset(surface.buffer[@as(usize, row) * surface.size.width + start - 1 ..][0 .. cells + 2], .{ .style = look.ground });
        }
        _ = print(surface, ctx, start, row, item.text, if (item.disabled or item.key == null) look.quiet else look.title, end);
        if (item.key) |key| {
            if (!item.disabled) {
                const left = start -| 1;
                const right = if (gap == 2 and end < surface.size.width) end + 1 else end;
                self.controls.?.set(key, .{ .row = row, .col = left, .width = right - left });
            }
        }
        end = start -| gap;
    }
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
        .{ .size = .{ .width = 30, .height = 8 }, .image = .init(5, 300, 160), .at = .{ .row = 0, .col = 1 }, .fit = .{ .width = 27, .height = 7 } },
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
            try std.testing.expectEqual(1, placed.options.z_index.?);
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
        .{ .count = 3, .image = .init(3, 1920, 1080), .title = "Image 2 of 3", .keys = "←  →  -  +  esc Close" },
        .{ .count = 2, .image = null, .title = "Image 2 of 2", .keys = "←  →  esc Close" },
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
    try std.testing.expect(std.mem.indexOf(u8, last.items, "← →") == null and std.mem.indexOf(u8, last.items, "esc Close") != null);
}

test "a sent message's image has zoom shortcuts but no removal or browse shortcuts" {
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

test "image viewer fits controls without overlap across tiny and framed terminals" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var viewer: Self = .{};
    for ([_]bool{ true, false }) |unicode| for ([_]u16{ 0, 1, 2, 3, 7, 10, 20, 23, 24, 33, 34, 39, 40, 80 }) |width| for ([_]u16{ 0, 1, 2, 9, 10, 24 }) |height| {
        errdefer std.debug.print("width={d} height={d} unicode={}\n", .{ width, height, unicode });
        viewer.present(.{ .image = .init(1, 1200, 800), .at = 1, .count = 3, .caps = .{ .unicode = unicode } });
        const ctx: vxfw.DrawContext = .{ .arena = allocator, .cell_arena = allocator, .min = .{}, .max = .{ .width = width, .height = height }, .cell_size = .{ .width = 10, .height = 20 } };
        for ([_]model.Key{ .escape, .zoom_in }) |key| {
            _ = viewer.viewport.key(.draft, key);
            const layer = try viewer.widget().draw(ctx);
            var hit: [80]bool = @splat(false);
            for (std.enums.values(model.Key)) |action| {
                const spot = viewer.controls.?.get(action) orelse continue;
                try std.testing.expect(spot.col + spot.width <= width and spot.row == height - 1);
                for (spot.col..spot.col + spot.width) |i| {
                    try std.testing.expect(!hit[i]);
                    hit[i] = true;
                }
            }
            try std.testing.expectEqual(width > 0 and height > 1, viewer.controls.?.get(.escape) != null);
            if (width == 0 or height == 0) continue;
            const content = layer.children[0].surface;
            for (content.buffer) |cell| if (cell.image) |placement| {
                try std.testing.expectEqual(if (key == .escape) @as(i32, 1) else 2, placement.options.z_index.?);
                if (key == .zoom_in) {
                    const clip = placement.options.clip_region.?;
                    try std.testing.expect(clip.width.? > 0 and clip.x.? + clip.width.? <= 1200);
                    try std.testing.expect(clip.height.? > 0 and clip.y.? + clip.height.? <= 800);
                }
            };
        }
    };
}
