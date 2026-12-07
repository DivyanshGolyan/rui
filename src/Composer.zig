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
const session_line = @import("session_line.zig");
const Hover = @import("widgets/Hover.zig");

editor: *Editor,
method: vaxis.gwidth.Method = .unicode,
style: vaxis.Style = .{},
quiet: vaxis.Style = .{ .dim = true },
caps: Caps = .{},
command_style: vaxis.Style = .{},
known_word: ?commands.Span = null,
placeholder: []const u8 = "",
images: usize = 0,
/// Each held image's terminal thumbnail in paste order (null: none); empty when the terminal shows no images.
thumbnails: []const ?vaxis.Image = &.{},
/// Who removes a held image when its tile's ✕ is clicked; without one the tiles show no ✕.
on_images: ?ImageActions = null,
/// The ✕ beside each tile, kept across frames so a press and its release reach the same one.
removers: [max_tiles]Remover = @splat(.{}),
openers: [max_tiles]Opener = @splat(.{}),
ascii: bool = false,
caret: bool = true,
/// The chat name on the top edge (empty when it is not shown); the legend style draws it on the ground.
title: []const u8 = "",
legend: vaxis.Style = .{},
panel: ?vxfw.Widget = null,
draft: Draft = .shown,
/// A control centred on the top edge, such as the way back to the feed's end; it takes the centre from the hidden-lines label.
marker: ?vxfw.Widget = null,
max_rows: u16 = std.math.maxInt(u16),
/// The tile the keyboard has selected, as its place among the tiles shown (null: none); see image_tiles.zig.
selected: ?usize = null,
/// The selected tile of this frame, when the selection is among the tiles drawn.
lit: ?usize = null,
/// How many tiles the last frame drew: the keyboard's places are among these.
tiles_drawn: usize = 0,

/// What a frame presents: the caps derive the styles, and the rest are the frame's facts.
pub const Props = struct {
    caps: Caps,
    images: usize = 0,
    thumbnails: []const ?vaxis.Image = &.{},
    on_images: ?ImageActions = null,
    caret: bool = true,
    placeholder: []const u8 = "",
    editor: *Editor,
    known_word: ?commands.Span = null,
    title: []const u8 = "",
    selected: ?usize = null,
};

/// Takes this frame's presentation; the composer draws from it until the next call.
pub fn present(self: *Self, props: Props) void {
    const caps = props.caps;
    self.editor = props.editor;
    self.images = props.images;
    self.thumbnails = props.thumbnails;
    self.on_images = props.on_images;
    self.caret = props.caret;
    self.placeholder = props.placeholder;
    self.known_word = props.known_word;
    self.title = props.title;
    self.selected = props.selected;
    self.style = widget_style.of(caps, .{});
    self.quiet = widget_style.of(caps, .{ .colour = .quiet });
    self.legend = widget_style.of(caps, .{ .colour = .quiet });
    self.caps = caps;
    self.command_style = widget_style.of(caps, .{ .colour = .ink });
    self.method = caps.width;
    self.ascii = !caps.unicode;
}

/// Removes the held image at `index` in paste order.
/// What a click on a tile does: its image opens the viewer at its place, its ✕ removes it from the draft.
pub const ImageActions = struct {
    userdata: *anyopaque,
    removed: *const fn (*anyopaque, *vxfw.EventContext, index: usize) anyerror!void,
    opened: *const fn (*anyopaque, *vxfw.EventContext, index: usize) anyerror!void,
};

/// A tile's ✕: a click on it removes that tile's image from the draft; underlined while the pointer is on it.
const Remover = struct {
    composer: *const Self = undefined,
    index: usize = 0,
    label: []const u8 = "",
    style: vaxis.Style = .{},
    hover: vaxis.Style = .{},
    pressed: bool = false,
    hovered: bool = false,

    fn widget(self: *Remover) vxfw.Widget {
        return .{ .userdata = self, .eventHandler = removerEvent, .drawFn = removerDraw };
    }

    fn removerEvent(raw: *anyopaque, ctx: *vxfw.EventContext, input: vxfw.Event) !void {
        const self: *Remover = @ptrCast(@alignCast(raw));
        switch (input) {
            .mouse => |mouse| {
                if (mouse.button == .left and mouse.type == .press) {
                    self.pressed = true;
                    return ctx.consumeAndRedraw();
                }
                if (mouse.type == .release and self.pressed) {
                    self.pressed = false;
                    ctx.consumeAndRedraw();
                    const actions = self.composer.on_images orelse return;
                    return actions.removed(actions.userdata, ctx, self.index);
                }
            },
            .mouse_enter => {
                self.hovered = true;
                try ctx.setMouseShape(.pointer);
                ctx.redraw = true;
            },
            .mouse_leave => {
                self.hovered = false;
                self.pressed = false;
                try ctx.setMouseShape(.default);
                ctx.redraw = true;
            },
            else => {},
        }
    }

    fn removerDraw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *Remover = @ptrCast(@alignCast(raw));
        const surface = try vxfw.Surface.init(ctx.cell_arena, self.widget(), .{ .width = 1, .height = 1 });
        const style = if (self.hovered) self.hover else self.style;
        surface.writeCell(0, 0, .{ .char = .{ .grapheme = self.label, .width = 1 }, .style = style });
        return surface;
    }
};

/// A tile's image as its own surface, so a click on any of its cells opens the viewer at its place.
const Opener = struct {
    composer: *const Self = undefined,
    index: usize = 0,
    placement: vaxis.Image.Placement = undefined,
    size: vxfw.Size = .{},
    ground: vaxis.Style = .{},
    pressed: bool = false,

    fn widget(self: *Opener) vxfw.Widget {
        return .{ .userdata = self, .eventHandler = openerEvent, .drawFn = openerDraw };
    }

    fn openerEvent(raw: *anyopaque, ctx: *vxfw.EventContext, input: vxfw.Event) !void {
        const self: *Opener = @ptrCast(@alignCast(raw));
        switch (input) {
            .mouse => |mouse| {
                if (mouse.button == .left and mouse.type == .press) {
                    self.pressed = true;
                    return ctx.consumeEvent();
                }
                if (mouse.type == .release and self.pressed) {
                    self.pressed = false;
                    ctx.consumeAndRedraw();
                    const actions = self.composer.on_images orelse return;
                    return actions.opened(actions.userdata, ctx, self.index);
                }
            },
            .mouse_enter => if (self.composer.on_images != null) try ctx.setMouseShape(.pointer),
            .mouse_leave => {
                self.pressed = false;
                try ctx.setMouseShape(.default);
            },
            else => {},
        }
    }

    fn openerDraw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *Opener = @ptrCast(@alignCast(raw));
        const surface = try vxfw.Surface.init(ctx.cell_arena, self.widget(), self.size);
        @memset(surface.buffer, .{ .style = self.ground });
        const placement = try ctx.cell_arena.create(vaxis.Image.Placement);
        placement.* = self.placement;
        surface.writeCell(0, 0, .{ .image = placement, .style = self.ground });
        return surface;
    }
};

/// Lays the composer out in an input area `area_height` rows tall with `panel` above the text and `marker` on the top edge;
/// the text takes at most a third (draft_layout.cap).
/// `hidden`: the panel takes the draft's place, so the text, its caret and placeholder are not drawn, and the draft stays as it was.
pub const Draft = enum { shown, hidden };

pub fn frame(self: *Self, panel: ?vxfw.Widget, draft: Draft, marker: ?vxfw.Widget, area_height: u16) vxfw.Widget {
    self.panel = panel;
    self.draft = draft;
    self.marker = marker;
    self.max_rows = layout.cap(area_height);
    // A frame that does not draw the composer leaves no tile shown and none lit, so the frontend's selection normalizes away.
    self.lit = null;
    self.tiles_drawn = 0;
    return self.widget();
}

/// How many tiles the last frame drew.
pub fn tilesDrawn(self: *const Self) usize {
    return self.tiles_drawn;
}

/// Whether the last frame drew a tile selected, when the footer names the tile keys instead of the model.
pub fn selecting(self: *const Self) bool {
    return self.lit != null;
}

/// The columns each side of the box takes before the text: the side line and one cell of ground.
pub const box_side = 2;

/// Whether a composer drawn `width` by `height` closes its line box: the one rule the footer's place on the bottom edge
/// follows too.
pub fn edged(width: u16, height: u16) bool {
    return height >= layout.min_rule_height and width >= 2 * box_side + 1;
}

pub fn widget(self: *Self) vxfw.Widget {
    return .{ .userdata = self, .eventHandler = event, .drawFn = draw };
}

fn event(_: *anyopaque, _: *vxfw.EventContext, _: vxfw.Event) !void {}

fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *Self = @ptrCast(@alignCast(raw));
    const width = ctx.max.width.?;
    const height = ctx.max.height.?;
    self.lit = null;
    self.tiles_drawn = 0;
    if (width == 0 or height == 0) return vxfw.Surface.init(ctx.cell_arena, self.widget(), .{});
    // The line box closes on all four sides with rounded corners; `rule` is the row inset and `side` the column inset each side:
    // the side line and one cell of ground, so the text never touches either side.
    const boxed = edged(width, height);
    const rule: u16 = @intFromBool(boxed);
    const side: u16 = if (boxed) box_side else 0;
    const inner: u16 = width - 2 * side;
    const held = self.draft == .shown and self.images != 0;
    // With a thumbnail to show, the images are tiles that replace the labels; otherwise each is a compact label.
    const pictured = held and ctx.cell_size.width != 0 and ctx.cell_size.height != 0 and height > 2 * rule + picture_rows and
        for (self.thumbnails) |thumbnail| {
            if (thumbnail != null) break true;
        } else false;
    const labelled = held and !pictured and height > 2 * rule + 1;
    const image_rows: u16 = if (pictured) picture_rows else @intFromBool(labelled);
    const text_drawn = try self.editor.draw(ctx.withConstraints(.{}, .{ .width = inner, .height = @min(height - 2 * rule - image_rows, self.max_rows) }), self.style, self.method);
    const text = if (self.draft == .hidden) try vxfw.Surface.init(ctx.cell_arena, self.widget(), .{ .width = inner, .height = 0 }) else text_drawn.surface;
    const shown = if (self.draft == .hidden) @TypeOf(text_drawn.shown){} else text_drawn.shown;
    const panel = if (self.panel) |child| try child.draw(ctx.withConstraints(.{}, .{ .width = inner, .height = height - text.size.height - 2 * rule - image_rows })) else null;
    const panel_rows: u16 = if (panel) |drawn_panel| drawn_panel.size.height else 0;
    const text_row = rule + panel_rows + image_rows;
    var surface = try vxfw.Surface.init(ctx.cell_arena, self.widget(), .{ .width = width, .height = text.size.height + 2 * rule + panel_rows + image_rows });
    @memset(surface.buffer, .{ .style = widget_style.of(self.caps, .{}) });
    const command = if (self.known_word) |span| self.editor.text()[span.start..][0..span.len] else null;
    for (0..text.size.height) |row| for (0..text.size.width) |col| {
        var cell = text.readCell(col, row);
        if (command) |word| {
            const glyph = cell.char.grapheme;
            const start = @intFromPtr(word.ptr);
            const at = @intFromPtr(glyph.ptr);
            if (glyph.len != 0 and at >= start and at - start < word.len and glyph.len <= word.len - (at - start)) cell.style = self.command_style;
        }
        surface.writeCell(@intCast(col + side), @intCast(row + text_row), cell);
    };
    // The top and bottom rules meet the sides at ╭ ╮ and ╰ ╯; each side is │ on the rows between.
    if (boxed) @import("card_box.zig").box(surface, self.caps, self.caret);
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
    // The top rule carries the hidden-lines label, centred, and the chat name before the closing ─╮; both sit on the ground.
    const label_storage = try ctx.arena.create([64]u8);
    const label = layout.label(label_storage, shown.hidden_above, shown.hidden_below, if (self.ascii) .{ .up = "^", .down = "v", .dot = "-" } else .{ .up = "↑", .down = "↓", .dot = "·" });
    const label_cells = vaxis.gwidth.gwidth(label, self.method);
    // The marker takes the centre with a ground cell each side; the hidden-lines label then starts after the ╭─.
    const marker_drawn = if (!boxed) null else if (self.marker) |marker| try marker.draw(ctx.withConstraints(.{}, .{ .width = inner -| 2, .height = 1 })) else null;
    const marker_column: ?usize = if (marker_drawn) |drawn| if (drawn.size.width == 0) null else layout.labelColumn(drawn.size.width + 2, inner) else null;
    var marker_end: usize = side;
    if (marker_column) |column| {
        _ = window.child(.{ .x_off = @intCast(column + side), .height = 1 }).printSegment(.{ .text = " ", .style = self.legend }, .{ .wrap = .none });
        _ = window.child(.{ .x_off = @intCast(column + side + 1 + marker_drawn.?.size.width), .height = 1 }).printSegment(.{ .text = " ", .style = self.legend }, .{ .wrap = .none });
        marker_end = column + side + marker_drawn.?.size.width + 2 + 1;
    }
    const label_column: ?usize = if (!boxed) null else if (marker_column) |column|
        (if (label_cells != 0 and side + label_cells + 1 <= column + side) side else null)
    else if (layout.labelColumn(label_cells, inner)) |column| column + side else null;
    if (label_column) |column| {
        _ = window.child(.{ .x_off = @intCast(column), .height = 1 }).printSegment(.{ .text = label, .style = self.legend }, .{ .wrap = .none });
    }
    if (boxed and self.title.len != 0) {
        // The name starts no further left than the ─ after the ╭.
        const first_free: usize = @max(marker_end, if (label_column) |column| column + label_cells + 1 else side);
        // The name ends before the ─ that meets the ╮, so its last cell is width - 3.
        const right_end: usize = width - 2;
        const room = right_end -| first_free;
        if (room >= 4) {
            const title_text = try titleText(ctx.arena, self.title, room, self.method);
            const title_cells = vaxis.gwidth.gwidth(title_text, self.method);
            _ = window.child(.{ .x_off = @intCast(right_end - title_cells), .height = 1 }).printSegment(.{ .text = title_text, .style = self.legend }, .{ .wrap = .none });
        }
    }
    if (labelled) {
        // Whole labels in paste order, then "+N" after a space for the rest.
        const whole = labelsShown(self.images, inner);
        var column: u16 = side;
        for (0..whole) |index| {
            const tag = try std.fmt.allocPrint(ctx.arena, "[Image {d}]", .{index + 1});
            _ = window.child(.{ .x_off = column, .y_off = text_row - 1, .height = 1, .width = (side + inner) -| column }).printSegment(.{ .text = tag, .style = self.quiet }, .{ .wrap = .none });
            column += @intCast(tag.len + 1);
        }
        if (whole < self.images) {
            const more = try std.fmt.allocPrint(ctx.arena, "+{d}", .{self.images - whole});
            _ = window.child(.{ .x_off = column, .y_off = text_row - 1, .height = 1, .width = (side + inner) -| column }).printSegment(.{ .text = more, .style = self.quiet }, .{ .wrap = .none });
        }
    }
    // Each tile is its thumbnail fitted inside tile_cols by thumbnail_rows (or its label when it has none), then its ✕
    // beside the top-right corner and two cells of ground; "+N" after the last whole tile counts the images with no room.
    // Only the first max_tiles images get tiles, so the ✕ arrays and the terminal uploads stay bounded.
    var controls: [2 * max_tiles]vxfw.SubSurface = undefined;
    var controls_shown: usize = 0;
    if (pictured) {
        const top = text_row - picture_rows;
        var widths: [max_tiles]u16 = undefined;
        const candidates = @min(self.images, max_tiles);
        for (widths[0..candidates], 0..) |*cols, index| cols.* = tileWidth(self.thumbnailAt(index), index + 1, ctx.cell_size);
        const tiles = tilesShown(widths[0..candidates], self.images, inner);
        self.tiles_drawn = tiles;
        self.lit = if (self.selected) |at| if (at < tiles) at else null else null;
        var column: u16 = side;
        for (0..tiles) |index| {
            if (self.thumbnailAt(index)) |image| {
                const size = fitted(image, ctx.cell_size);
                const opener = &self.openers[index];
                opener.composer = self;
                opener.index = index;
                opener.placement = .{ .img_id = image.id, .options = .{ .size = .{ .cols = size.width, .rows = size.height } } };
                opener.size = size;
                opener.ground = widget_style.of(self.caps, .{});
                controls[controls_shown] = .{ .origin = .{ .row = top, .col = column }, .surface = try opener.widget().draw(ctx), .z_index = 1 };
                controls_shown += 1;
            } else {
                const tag = try std.fmt.allocPrint(ctx.arena, "[Image {d}]", .{index + 1});
                _ = window.child(.{ .x_off = column, .y_off = top + 1, .height = 1, .width = widths[index] }).printSegment(.{ .text = tag, .style = self.quiet }, .{ .wrap = .none });
            }
            const cross_column = column + widths[index];
            // The selected tile's line sits on the reserved row under it, as wide as the tile.
            const lit = self.lit == index;
            if (lit) for (0..widths[index]) |offset| surface.writeCell(@intCast(column + offset), @intCast(top + thumbnail_rows), .{
                .char = .{ .grapheme = if (self.ascii) "-" else "━", .width = 1 },
                .style = widget_style.of(self.caps, .{ .colour = .ink }),
            });
            column = cross_column + tile_gap;
            if (self.on_images == null) continue;
            const remover = &self.removers[index];
            remover.composer = self;
            remover.index = index;
            remover.label = if (self.ascii) "x" else "✕";
            remover.style = widget_style.of(self.caps, .{ .colour = if (lit) .strong else .quiet });
            remover.hover = Hover.underlined(self.command_style);
            controls[controls_shown] = .{ .origin = .{ .row = top, .col = cross_column }, .surface = try remover.widget().draw(ctx), .z_index = 1 };
            controls_shown += 1;
        }
        if (tiles < self.images) {
            const more = try std.fmt.allocPrint(ctx.arena, "+{d}", .{self.images - tiles});
            _ = window.child(.{ .x_off = column, .y_off = top + 1, .height = 1, .width = (side + inner) -| column }).printSegment(.{ .text = more, .style = self.quiet }, .{ .wrap = .none });
        }
    }
    if (self.draft == .shown and self.images == 0 and self.editor.text().len == 0) _ = window.child(.{ .x_off = side, .y_off = text_row, .height = 1, .width = inner }).printSegment(.{ .text = self.placeholder, .style = self.quiet }, .{ .wrap = .none });
    if (self.caret and self.draft == .shown and self.lit == null) surface.cursor = .{ .row = text.cursor.?.row + text_row, .col = text.cursor.?.col + side, .shape = .block_blink };
    var children: [2 + 2 * max_tiles]vxfw.SubSurface = undefined;
    @memcpy(children[0..controls_shown], controls[0..controls_shown]);
    var count: usize = controls_shown;
    if (panel) |drawn| {
        children[count] = .{ .origin = .{ .row = rule, .col = side }, .surface = drawn };
        count += 1;
    }
    if (marker_column) |column| {
        children[count] = .{ .origin = .{ .row = 0, .col = @intCast(column + side + 1) }, .surface = marker_drawn.?, .z_index = 1 };
        count += 1;
    }
    if (count != 0) surface.children = try ctx.arena.dupe(vxfw.SubSurface, children[0..count]);
    return surface;
}

/// The width of the compact label "[Image N]" for the image numbered `number` (from 1).
fn labelWidth(number: usize) usize {
    return std.fmt.count("[Image {d}]", .{number});
}

/// How many whole labels of the `count` held images fit in `room` cells, with " +N" for the rest when some do not fit; at least one.
fn labelsShown(count: usize, room: usize) usize {
    std.debug.assert(count != 0);
    var shown: usize = 1;
    var width: usize = 0;
    for (1..count + 1) |number| {
        width += labelWidth(number) + @intFromBool(number > 1);
        if (width > room) break;
        const total = if (number == count) width else width + std.fmt.count(" +{d}", .{count - number});
        if (total <= room) shown = number;
    }
    return shown;
}

/// The thumbnail of the image at `index`, null when it has none yet.
fn thumbnailAt(self: *const Self, index: usize) ?vaxis.Image {
    return if (index < self.thumbnails.len) self.thumbnails[index] else null;
}

/// Rows a tile takes above the typing rows.
const thumbnail_rows: u16 = 3;
/// A picture's rows: its tiles, then the row under them the selection's line sits on.
const picture_rows: u16 = thumbnail_rows + 1;
/// The most columns a tile's thumbnail may take.
const tile_cols: u16 = 16;
/// Columns after a tile's image: its ✕ and two cells of ground.
const tile_gap: u16 = 3;

/// The columns a tile's image takes: the fitted thumbnail, or the label of image `number` when it has none.
fn tileWidth(thumbnail: ?vaxis.Image, number: usize, cell: vxfw.Size) u16 {
    const image = thumbnail orelse return @intCast(labelWidth(number));
    return fitted(image, cell).width;
}

/// How many whole tiles fit in `room` cells, leaving room for "+N" when some of the `total` held images do not fit; at least one.
/// `widths` are the first tiles in paste order, so it is no longer than `total`.
fn tilesShown(widths: []const u16, total: usize, room: usize) usize {
    var shown = widths.len;
    while (shown > 1) : (shown -= 1) {
        var used: usize = 0;
        for (widths[0..shown]) |cols| used += cols + tile_gap;
        const needed = if (shown == total) used - (tile_gap - 1) else used + std.fmt.count("+{d}", .{total - shown});
        if (needed <= room) break;
    }
    return shown;
}

/// The cells an image takes inside its tile_cols by thumbnail_rows slot, keeping its shape.
fn fitted(image: vaxis.Image, cell: vxfw.Size) vxfw.Size {
    return @import("image_viewer.zig").fitted(image, cell, .{ .width = tile_cols, .height = thumbnail_rows });
}

/// The most images that get a tile or a ✕ (and a terminal thumbnail); the rest show as labels or in "+N".
const max_tiles = @import("composer_thumbnails.zig").max_tiles;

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
    // The closed box puts the text at column 2 (the side line and one cell of ground), with the top and bottom rules on rows 0 and 4.
    try std.testing.expectEqualStrings("f", tail.readCell(2, 1).char.grapheme);
    try std.testing.expectEqualStrings("s", tail.readCell(2, 3).char.grapheme);
    try std.testing.expectEqual(@as(u16, 3), tail.cursor.?.row);
    try std.testing.expectEqual(@as(u16, 5), tail.cursor.?.col);
    try std.testing.expectEqualStrings("╭", tail.readCell(0, 0).char.grapheme);
    try std.testing.expectEqualStrings("─", tail.readCell(1, 0).char.grapheme);
    try std.testing.expectEqualStrings("╰", tail.readCell(0, 4).char.grapheme);
    try std.testing.expectEqualStrings("─", tail.readCell(1, 4).char.grapheme);
    try std.testing.expectEqualStrings("│", tail.readCell(0, 1).char.grapheme);
    try std.testing.expectEqualStrings("│", tail.readCell(79, 3).char.grapheme);
    editor.setCursor(0);
    const head = try composer.widget().draw(ctx.withConstraints(.{}, .{ .width = 8, .height = 5 }));
    try std.testing.expectEqualStrings("│", head.readCell(7, 1).char.grapheme);
    try std.testing.expectEqualStrings("o", head.readCell(2, 1).char.grapheme);
    try std.testing.expectEqual(@as(u16, 1), head.cursor.?.row);
    try std.testing.expectEqual(@as(u16, 2), head.cursor.?.col);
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
        // The text starts at column 2 ("a" is there), so the emoji is at column 3 and "b" follows it.
        try std.testing.expectEqual(emoji, wide.readCell(3, 1).char.width);
        try std.testing.expectEqualStrings("b", wide.readCell(3 + emoji, 1).char.grapheme);
        try std.testing.expectEqual(@as(u16, 1), wide.cursor.?.row);
        try std.testing.expectEqual(4 + emoji, wide.cursor.?.col);
        // The text starts at column 2 and the right side plus its ground take two more, so emoji + 5 columns leave the text the width (emoji + 1) that wraps "b" onto its own row.
        const narrow = try composer.widget().draw(ctx.withConstraints(.{}, .{ .width = 5 + emoji, .height = 6 }));
        try std.testing.expectEqual(@as(u16, 4), narrow.size.height);
        try std.testing.expectEqualStrings("b", narrow.readCell(2, 2).char.grapheme);
        try std.testing.expectEqual(@as(u16, 2), narrow.cursor.?.row);
        try std.testing.expectEqual(@as(u16, 3), narrow.cursor.?.col);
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
        // The text starts at column 2, so the cursor after "L" and the first fragment (two columns) sits at column 5.
        try std.testing.expectEqual(@as(u16, 5), joined.cursor.?.col);
        _ = editor.appEvent(keys, .{ .key_press = .{ .codepoint = 0, .text = case.second } }, true);
        const continued = try composer.widget().draw(ctx);
        try std.testing.expectEqualStrings(case.expected, editor.text());
        try std.testing.expectEqual(@as(u16, 5), continued.cursor.?.col);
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
    // The placeholder starts at column 2, inside the side line and the cell of ground that follows it.
    try std.testing.expectEqualStrings("W", surface.readCell(2, 1).char.grapheme);
    try std.testing.expect(surface.readCell(2, 1).style.dim);
    try std.testing.expectEqual(@as(u16, 2), surface.cursor.?.col);
    try std.testing.expectEqual(@as(usize, 0), editor.text().len);
    // The fill runs across the text cells, from column 2 to the cell of ground before the right side at width - 1.
    for (2..surface.size.width - 2) |col| try std.testing.expectEqual(vaxis.Color{ .index = 19 }, surface.readCell(col, 1).style.bg);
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
        // The closed box: the side line at column 0, then the ground and the prompt's blank text up to the ground before the right side.
        try std.testing.expectEqualStrings("│", shown.readCell(0, 1).char.grapheme);
        for (1..width - 1) |col| try std.testing.expectEqualStrings(" ", shown.readCell(col, 1).char.grapheme);
        try std.testing.expectEqualStrings("│", shown.readCell(width - 1, 1).char.grapheme);
        try std.testing.expectEqual(@as(u16, 2), shown.cursor.?.col);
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
    // The draft keeps its ink without the caret: there is no prompt glyph left to dim, and the draft's first cell sits at column 2.
    try std.testing.expect(!inactive.readCell(2, 1).style.dim);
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
            const ground = widget_style.of(caps, .{});
            for ([_]u16{ 140, 46 }) |width| for ([_][]const u8{ "What shall we work on?", "" }) |placeholder| {
                for ([_]bool{ false, true }) |has_draft| for ([_]bool{ false, true }) |caret| {
                    const text = if (has_draft) draft else "";
                    std.debug.assert(editor.set(text, text.len) == null);
                    var composer: Self = .{ .editor = &editor };
                    composer.present(.{ .caps = caps, .editor = &editor, .placeholder = placeholder, .caret = caret });
                    const surface = try composer.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 10 }, .cell_size = .{} });
                    try std.testing.expectEqual(@as(u16, if (has_draft) 5 else 3), surface.size.height);
                    // The closed line box sits on the page ground: no cell takes a fill of its own.
                    for (0..width) |col| for (0..surface.size.height) |row| {
                        try std.testing.expectEqual(ground.bg, surface.readCell(col, row).style.bg);
                    };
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
        const ink = widget_style.of(caps, .{ .colour = .ink });
        const body = widget_style.of(caps, .{});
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
                // A box of five columns or more closes with a rule above and below the text and a side line, then one cell of ground, on each side.
                // Narrower than that the text takes the whole width and no rule.
                const closed = width >= 5;
                const first_row: u16 = if (closed) 1 else 0;
                const end_row: u16 = if (closed) surface.size.height - 1 else surface.size.height;
                const first_col: u16 = if (closed) 2 else 0;
                const end_col: u16 = if (closed) width - 2 else width;
                for (first_row..end_row) |row| for (first_col..end_col) |col| {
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
        const before = try composer.frame(null, .shown, null, 6).draw(ctx);
        const after = try composer.frame(panel.widget(), .shown, null, 6).draw(ctx);
        const child = after.children[0];
        // A closed box needs three rows and five columns; the panel sits two columns in (side line plus ground) when it is drawn.
        const closed = height >= 3 and width >= 5;
        const rule: u16 = @intFromBool(closed);
        const side: i17 = if (closed) 2 else 0;
        try std.testing.expectEqual(@as(usize, 1), panel.draws);
        try std.testing.expectEqual(@as(i17, rule), child.origin.row);
        try std.testing.expectEqual(side, child.origin.col);
        try std.testing.expectEqual(@min(rows, height - before.size.height), child.surface.size.height);
        try std.testing.expectEqual(before.size.height + child.surface.size.height, after.size.height);
        try std.testing.expectEqual(before.cursor.?.row + child.surface.size.height, after.cursor.?.row);
        try std.testing.expectEqual(before.cursor.?.col, after.cursor.?.col);
        // The rules are the composer's own and stay where they were; the panel sits between them.
        if (rule != 0) {
            for (0..width) |col| {
                try std.testing.expectEqualDeep(before.readCell(col, 0), after.readCell(col, 0));
                try std.testing.expectEqualDeep(before.readCell(col, before.size.height - 1), after.readCell(col, after.size.height - 1));
            }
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
    try std.testing.expectEqual(@as(u16, 4 + 2), (try composer.frame(null, .shown, null, 12).draw(ctx)).size.height);
    try std.testing.expectEqual(@as(u16, 10 + 2), (try composer.frame(null, .shown, null, 30).draw(ctx)).size.height);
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

test "SUI-249 the way back sits centred on the top edge, and the hidden-lines label moves to the start of the edge beside it" {
    const draft = "one\ntwo\nthree\nfour\nfive\nsix";
    var bytes: [draft.len]u8 = undefined;
    var editor: Editor = .initText(&bytes, draft, draft.len);
    const marker: vxfw.Text = .{ .text = "↓ 3 new" };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]u16{ 12, 24, 46, 80, 140 }) |width| for ([_]bool{ false, true }) |hidden| {
        editor.setCursor(if (hidden) draft.len else 0);
        var composer: Self = .{ .editor = &editor, .title = "Retry deadline info" };
        const height: u16 = if (hidden) 5 else 8;
        const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = height }, .cell_size = .{} };
        const surface = try composer.frame(null, .shown, marker.widget(), height).draw(ctx);
        const inner = width - 2 * box_side;
        // The marker and a ground cell each side are centred in the cells between the two side columns, so ─ meets them on both sides.
        const column: ?usize = layout.labelColumn(7 + 2, inner);
        const drawn: ?vxfw.SubSurface = for (surface.children) |child| {
            if (child.surface.widget.eql(marker.widget())) break child;
        } else null;
        try std.testing.expectEqual(column != null, drawn != null);
        var row_storage: [1024]u8 = undefined;
        const top = rowCells(surface, 0, 0, width, &row_storage);
        if (column) |at| {
            try std.testing.expectEqual(@as(i17, @intCast(at + box_side + 1)), drawn.?.origin.col);
            try std.testing.expectEqual(@as(i17, 0), drawn.?.origin.row);
            try std.testing.expectEqualStrings(" ", surface.readCell(@intCast(at + box_side), 0).char.grapheme);
            try std.testing.expectEqualStrings(" ", surface.readCell(@intCast(at + box_side + 1 + 7), 0).char.grapheme);
            // A scrolled draft's label starts after "╭─" when it fits before the marker; it never takes the centre or overlaps the name.
            const label_shown = std.mem.indexOf(u8, top, "↑ 3 more lines");
            if (label_shown) |at_byte| try std.testing.expectEqual(@as(usize, "╭─".len), at_byte);
            if (!hidden) try std.testing.expect(label_shown == null);
            try std.testing.expect(std.mem.indexOf(u8, top, "Retry deadline") == null or std.mem.indexOf(u8, top, "Retry deadline").? > std.mem.indexOf(u8, top, "─ ").?);
        }
        try std.testing.expectEqualStrings(draft, editor.text());
    };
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

fn repeated(allocator: std.mem.Allocator, glyph: []const u8, count: usize) std.mem.Allocator.Error![]const u8 {
    const out = try allocator.alloc(u8, glyph.len * count);
    for (0..count) |index| @memcpy(out[index * glyph.len ..][0..glyph.len], glyph);
    return out;
}

test "the composer is a closed line box on the page ground: rounded corners, the name on the top rule, both sides and a bottom rule, indigo with the keyboard" {
    const six_lines = "one\ntwo\nthree\nfour\nfive\nsix";
    const drafts = [_][]const u8{ "one", "two", "three", "four", "five", "six" };
    const long_title = "Refactor the composer box across every session pane";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    for (std.enums.values(Caps.Depth)) |depth| for ([_]bool{ false, true }) |keyboard| for ([_]bool{ false, true }) |unicode| for ([_]u16{ 20, 40, 84, 160 }) |width| for ([_][]const u8{ "", "Session", long_title }) |title| for ([_][]const u8{ "", six_lines }) |draft| for ([_]u8{ 0, 1, 2, 5 }) |images| {
        const caps: Caps = .{ .depth = depth, .unicode = unicode };
        var bytes: [six_lines.len]u8 = undefined;
        var editor: Editor = .init(&bytes);
        std.debug.assert(editor.set(draft, draft.len) == null);
        var composer: Self = .{ .editor = &editor };
        composer.present(.{ .caps = caps, .editor = &editor, .caret = keyboard, .title = title, .images = images });
        const surface = try composer.widget().draw(.{ .arena = allocator, .cell_arena = allocator, .min = .{}, .max = .{ .width = width, .height = 10 }, .cell_size = .{} });

        // Hand-computed rows: a top rule, the image row when attached, the typing rows, and a bottom rule. Both sides are closed.
        const text_rows: u16 = if (draft.len == 0) 1 else 6;
        const image_rows: u16 = @intFromBool(images != 0);
        const text_row: u16 = 1 + image_rows;
        const last: u16 = text_row + text_rows;
        try std.testing.expectEqual(text_rows + 2 + image_rows, surface.size.height);
        try std.testing.expectEqualStrings(draft, editor.text());
        try std.testing.expectEqual(keyboard, surface.cursor != null);

        const ground = widget_style.of(caps, .{});
        const lit = widget_style.of(caps, .{ .colour = if (keyboard) .ink else .rule });
        const horizontal: []const u8 = if (unicode) "─" else "-";
        const vertical: []const u8 = if (unicode) "│" else "|";
        const top_left: []const u8 = if (unicode) "╭" else "+";
        const top_right: []const u8 = if (unicode) "╮" else "+";
        const bottom_left: []const u8 = if (unicode) "╰" else "+";
        const bottom_right: []const u8 = if (unicode) "╯" else "+";
        for (0..surface.size.height) |row| for (0..width) |col| {
            try std.testing.expectEqual(ground.bg, surface.readCell(@intCast(col), @intCast(row)).style.bg);
        };

        var row_storage: [1024]u8 = undefined;
        // The top rule: ╭ and one dash, the name (when it fits, or cut with an ellipsis) then ─╮.
        const top = rowCells(surface, 0, 0, width, &row_storage);
        if (title.len == 0) {
            const expected = try std.mem.concat(allocator, u8, &.{ top_left, try repeated(allocator, horizontal, width - 2), top_right });
            try std.testing.expectEqualStrings(expected, top);
        } else {
            // The name starts no further left than column 2 and its last cell is width - 3, the cell before the ─ that meets the ╮.
            const full = try std.fmt.allocPrint(allocator, " {s} ", .{title});
            if (full.len <= width - 4) {
                const expected = try std.mem.concat(allocator, u8, &.{ top_left, try repeated(allocator, horizontal, width - 3 - full.len), full, horizontal, top_right });
                try std.testing.expectEqualStrings(expected, top);
            } else {
                // The name takes the room from column 2 to the closing ─╮: width - 4 cells, so width - 5 ASCII cells of name, then the ellipsis.
                const expected = try std.mem.concat(allocator, u8, &.{ top_left, horizontal, full[0 .. width - 5], session_line.ellipsis, horizontal, top_right });
                try std.testing.expectEqualStrings(expected, top);
            }
        }
        try std.testing.expectEqual(lit.fg, surface.readCell(0, 0).style.fg);
        try std.testing.expectEqual(lit.fg, surface.readCell(width - 1, 0).style.fg);

        // The bottom rule is solid and closes with ╰ and ╯.
        const bottom = rowCells(surface, last, 0, width, &row_storage);
        try std.testing.expectEqualStrings(try std.mem.concat(allocator, u8, &.{ bottom_left, try repeated(allocator, horizontal, width - 2), bottom_right }), bottom);
        try std.testing.expectEqual(lit.fg, surface.readCell(0, last).style.fg);
        try std.testing.expectEqual(lit.fg, surface.readCell(width - 1, last).style.fg);

        // Typing rows: the left side, one cell of ground, the line from column 2, then spaces, and the right side closes them.
        for (0..text_rows) |index| {
            const row: u16 = @intCast(text_row + index);
            const line: []const u8 = if (draft.len == 0) "" else drafts[index];
            const pad = try repeated(allocator, " ", width - 3 - line.len);
            const expected = try std.mem.concat(allocator, u8, &.{ vertical, " ", line, pad, vertical });
            try std.testing.expectEqualStrings(expected, rowCells(surface, row, 0, width, &row_storage));
            try std.testing.expectEqual(lit.fg, surface.readCell(0, row).style.fg);
            try std.testing.expectEqual(lit.fg, surface.readCell(width - 1, row).style.fg);
        }
        if (images != 0) {
            // Whole labels in paste order while they fit in the box's width - 4 inner cells, then how many more are held.
            const all = "[Image 1] [Image 2] [Image 3] [Image 4] [Image 5]";
            const labels: []const u8 = switch (images) {
                1 => "[Image 1]",
                2 => if (width == 20) "[Image 1] +1" else all[0..19],
                5 => switch (width) {
                    20 => "[Image 1] +4",
                    40 => "[Image 1] [Image 2] [Image 3] +2",
                    else => all,
                },
                else => unreachable,
            };
            const expected = try std.mem.concat(allocator, u8, &.{ vertical, " ", labels, try repeated(allocator, " ", width - 3 - labels.len), vertical });
            try std.testing.expectEqualStrings(expected, rowCells(surface, 1, 0, width, &row_storage));
            try std.testing.expectEqualStrings(vertical, surface.readCell(0, 1).char.grapheme);
            try std.testing.expectEqualStrings(vertical, surface.readCell(width - 1, 1).char.grapheme);
        }
        if (keyboard) {
            const cursor = surface.cursor.?;
            try std.testing.expectEqual(text_row + text_rows - 1, cursor.row);
            // The caret sits after the last line, "six" (three cells) in the six-line draft, two columns in from the left side.
            const last_line_cells: u16 = if (draft.len == 0) 0 else 3;
            try std.testing.expectEqual(2 + last_line_cells, cursor.col);
        }
    };
}

test "composer tiles replace the labels with a thumbnail or label and a ✕ each, only with a cell size and room" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var bytes: [8]u8 = undefined;
    var editor: Editor = .init(&bytes);
    const wide: vaxis.Image = .init(7, 1920, 1080);
    const tall: vaxis.Image = .init(9, 100, 400);
    const thumbnails = [_]?vaxis.Image{ wide, null, tall };
    const Placed = struct { col: u16, id: u32, cols: u16, rows: u16 };
    const Case = struct { width: u16, height: u16, cell: vxfw.Size, thumbnails: []const ?vaxis.Image, pictured: []const Placed, crosses: []const u16 = &.{}, middle: []const u8 = "" };
    const cell: vxfw.Size = .{ .width = 10, .height = 20 };
    const cases = [_]Case{
        // In a 160x60 px slot, 1920x1080 is height-bound at 3 rows and 11 columns; the second has no thumbnail, so its
        // label holds its tile; 100x400 takes 3 rows and 2 columns. Each ✕ sits right after its image's last column,
        // and the next tile starts two cells after the ✕.
        .{ .width = 84, .height = 10, .cell = cell, .thumbnails = &thumbnails, .pictured = &.{ .{ .col = 2, .id = 7, .cols = 11, .rows = 3 }, .{ .col = 28, .id = 9, .cols = 2, .rows = 3 } }, .crosses = &.{ 13, 25, 30 }, .middle = "[Image 2]" },
        // At 20 columns one tile and "+2" fit.
        .{ .width = 20, .height = 10, .cell = cell, .thumbnails = &thumbnails, .pictured = &.{.{ .col = 2, .id = 7, .cols = 11, .rows = 3 }}, .crosses = &.{13}, .middle = "+2" },
        // No pixel size, no thumbnail, or no room for the tiles: labels only.
        .{ .width = 84, .height = 10, .cell = .{}, .thumbnails = &thumbnails, .pictured = &.{} },
        .{ .width = 84, .height = 10, .cell = cell, .thumbnails = &.{ null, null, null }, .pictured = &.{} },
        .{ .width = 84, .height = 5, .cell = cell, .thumbnails = &thumbnails, .pictured = &.{} },
    };
    var ignored: u8 = 0;
    const ignore = struct {
        fn act(_: *anyopaque, _: *vxfw.EventContext, _: usize) !void {}
    }.act;
    const actions: ImageActions = .{ .userdata = &ignored, .removed = ignore, .opened = ignore };
    for (cases) |case| {
        var composer: Self = .{ .editor = &editor };
        composer.present(.{ .caps = .{ .unicode = true }, .editor = &editor, .images = 3, .thumbnails = case.thumbnails, .on_images = actions });
        const surface = try composer.widget().draw(.{ .arena = allocator, .cell_arena = allocator, .min = .{}, .max = .{ .width = case.width, .height = case.height }, .cell_size = case.cell });
        var row_storage: [1024]u8 = undefined;
        if (case.pictured.len == 0) {
            // A top rule, the labels, one typing row and a bottom rule.
            try std.testing.expectEqual(4, surface.size.height);
            try std.testing.expect(std.mem.indexOf(u8, rowCells(surface, 1, 0, case.width, &row_storage), "[Image 1]") != null);
            try std.testing.expectEqual(0, surface.children.len);
            continue;
        }
        // A top rule, the tiles, the reserved row under them (for the selection's line), one typing row and a bottom rule.
        try std.testing.expectEqual(3 + thumbnail_rows + 1, surface.size.height);
        for (1..1 + thumbnail_rows) |row| try std.testing.expect(std.mem.indexOf(u8, rowCells(surface, @intCast(row), 0, case.width, &row_storage), "[Image 1]") == null);
        try std.testing.expect(std.mem.indexOf(u8, rowCells(surface, 2, 0, case.width, &row_storage), case.middle) != null);
        // Each thumbnail is its own surface holding the placement in its first cell; each ✕ is a chip.
        var placed: usize = 0;
        var crossed: usize = 0;
        for (surface.children) |child| {
            try std.testing.expectEqual(@as(i17, 1), child.origin.row);
            if (child.surface.readCell(0, 0).image) |image| {
                const expected = case.pictured[placed];
                placed += 1;
                try std.testing.expectEqual(@as(i17, expected.col), child.origin.col);
                try std.testing.expectEqual(vxfw.Size{ .width = expected.cols, .height = expected.rows }, child.surface.size);
                try std.testing.expectEqual(expected.id, image.img_id);
                try std.testing.expectEqual(@as(?u16, expected.cols), image.options.size.?.cols);
                try std.testing.expectEqual(@as(?u16, expected.rows), image.options.size.?.rows);
            } else {
                try std.testing.expectEqual(@as(i17, case.crosses[crossed]), child.origin.col);
                try std.testing.expectEqualStrings("✕", child.surface.readCell(0, 0).char.grapheme);
                crossed += 1;
            }
        }
        try std.testing.expectEqual(case.pictured.len, placed);
        try std.testing.expectEqual(case.crosses.len, crossed);
    }
}

test "the selected tile draws its line on the reserved row under it with a strong ✕, and hides the caret; a place past the tiles draws nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var bytes: [8]u8 = undefined;
    var editor: Editor = .init(&bytes);
    const wide: vaxis.Image = .init(7, 1920, 1080);
    const tall: vaxis.Image = .init(9, 100, 400);
    const thumbnails = [_]?vaxis.Image{ wide, null, tall };
    var ignored: u8 = 0;
    const ignore = struct {
        fn act(_: *anyopaque, _: *vxfw.EventContext, _: usize) !void {}
    }.act;
    const actions: ImageActions = .{ .userdata = &ignored, .removed = ignore, .opened = ignore };
    const draw_ctx: vxfw.DrawContext = .{ .arena = allocator, .cell_arena = allocator, .min = .{}, .max = .{ .width = 84, .height = 10 }, .cell_size = .{ .width = 10, .height = 20 } };
    // The first tile is 11 columns from column 2, so its line covers columns 2 to 12 on the row under the tiles; its ✕ is at column 13.
    const line_row = 1 + thumbnail_rows;
    var composer: Self = .{ .editor = &editor };

    composer.present(.{ .caps = .{ .unicode = true }, .editor = &editor, .images = 3, .thumbnails = &thumbnails, .on_images = actions, .selected = 0 });
    const lit = try composer.widget().draw(draw_ctx);
    try std.testing.expectEqual(3 + thumbnail_rows + 1, lit.size.height);
    try std.testing.expectEqual(3, composer.tilesDrawn());
    try std.testing.expect(composer.selecting());
    for (2..13) |col| try std.testing.expectEqualStrings("━", lit.readCell(col, line_row).char.grapheme);
    try std.testing.expect(!std.mem.eql(u8, "━", lit.readCell(1, line_row).char.grapheme));
    try std.testing.expect(!std.mem.eql(u8, "━", lit.readCell(13, line_row).char.grapheme));
    try std.testing.expect(lit.cursor == null);
    var removers: usize = 0;
    for (lit.children) |child| {
        const style = child.surface.readCell(0, 0).style;
        if (child.origin.col == 13) {
            removers += 1;
            try std.testing.expect(std.meta.eql(style, widget_style.of(composer.caps, .{ .colour = .strong })));
        } else if (child.origin.col == 25 or child.origin.col == 30) {
            removers += 1;
            try std.testing.expect(std.meta.eql(style, widget_style.of(composer.caps, .{ .colour = .quiet })));
        }
    }
    try std.testing.expectEqual(3, removers);

    // Without a selection the row is blank under the tiles, the caret is back and nothing is selected.
    composer.present(.{ .caps = .{ .unicode = true }, .editor = &editor, .images = 3, .thumbnails = &thumbnails, .on_images = actions });
    const plain = try composer.widget().draw(draw_ctx);
    for (2..13) |col| try std.testing.expect(!std.mem.eql(u8, "━", plain.readCell(col, line_row).char.grapheme));
    try std.testing.expect(plain.cursor != null);
    try std.testing.expect(!composer.selecting());

    // A place past the three tiles shown selects nothing.
    composer.present(.{ .caps = .{ .unicode = true }, .editor = &editor, .images = 3, .thumbnails = &thumbnails, .on_images = actions, .selected = 3 });
    const past = try composer.widget().draw(draw_ctx);
    for (0..84) |col| try std.testing.expect(!std.mem.eql(u8, "━", past.readCell(col, line_row).char.grapheme));
    try std.testing.expect(past.cursor != null);
    try std.testing.expect(!composer.selecting());
}

test "clicking a tile's image opens it and its ✕ removes it; without actions the tiles show no ✕ and clicks do nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var bytes: [8]u8 = undefined;
    var editor: Editor = .init(&bytes);
    const Clicked = struct {
        removed: ?usize = null,
        opened: ?usize = null,
        fn remove(raw: *anyopaque, _: *vxfw.EventContext, index: usize) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.removed = index;
        }
        fn open(raw: *anyopaque, _: *vxfw.EventContext, index: usize) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.opened = index;
        }
    };
    var clicked: Clicked = .{};
    const image: vaxis.Image = .init(7, 1920, 1080);
    const thumbnails = [_]?vaxis.Image{ image, image };
    const draw_ctx: vxfw.DrawContext = .{ .arena = allocator, .cell_arena = allocator, .min = .{}, .max = .{ .width = 84, .height = 10 }, .cell_size = .{ .width = 10, .height = 20 } };
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = allocator, .cmds = .empty };
    const Click = struct {
        fn on(event_ctx: *vxfw.EventContext, target: vxfw.Widget) !void {
            for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| try target.handleEvent(event_ctx, .{ .mouse = .{ .col = 0, .row = 0, .button = .left, .mods = .{}, .type = kind } });
        }
    };
    var composer: Self = .{ .editor = &editor };
    composer.present(.{ .caps = .{}, .editor = &editor, .images = 2, .thumbnails = &thumbnails });
    const inert = try composer.widget().draw(draw_ctx);
    try std.testing.expectEqual(2, inert.children.len);
    for (inert.children) |child| try std.testing.expect(child.surface.readCell(0, 0).image != null);
    try Click.on(&ctx, inert.children[1].surface.widget);
    composer.present(.{ .caps = .{ .unicode = false }, .editor = &editor, .images = 2, .thumbnails = &thumbnails, .on_images = .{ .userdata = &clicked, .removed = Clicked.remove, .opened = Clicked.open } });
    const surface = try composer.widget().draw(draw_ctx);
    // The first tile's image, its x, the second tile's image, its x.
    try std.testing.expectEqual(4, surface.children.len);
    try std.testing.expectEqualStrings("x", surface.children[3].surface.readCell(0, 0).char.grapheme);
    try Click.on(&ctx, surface.children[3].surface.widget);
    try std.testing.expectEqual(@as(?usize, 1), clicked.removed);
    try std.testing.expectEqual(@as(?usize, null), clicked.opened);
    try Click.on(&ctx, surface.children[2].surface.widget);
    try std.testing.expectEqual(@as(?usize, 1), clicked.opened);
}
