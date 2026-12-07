//! Sizes shared by the composer thumbnails and the history tiles, so the draft and a sent message draw their images alike.
const std = @import("std");
const vxfw = @import("vaxis").vxfw;
const input_media = @import("input_media.zig");

/// An image a feed row or the draft holds: its digest names the bytes in the draft image store, and its media sizes the tile.
pub const Held = struct {
    digest: [32]u8,
    media: input_media.Metadata,
};

/// Rows a tile takes: its thumbnail, so the composer and history agree on how tall a tile is.
pub const thumbnail_rows: u16 = 3;
/// The most columns a tile's thumbnail may take.
pub const tile_cols: u16 = 16;
/// Columns after a tile's image before the next tile starts.
pub const tile_gap: u16 = 3;
/// Rows a history band takes: a tile row, and the blank row under it before the text.
pub const band_rows = thumbnail_rows + 1;

/// The cells an image of `width` by `height` pixels takes inside `slot` cells, keeping its shape, given the terminal's `cell` size in pixels.
pub fn fitted(width: u32, height: u32, cell: vxfw.Size, slot: vxfw.Size) vxfw.Size {
    std.debug.assert(cell.width != 0 and cell.height != 0 and slot.width != 0 and slot.height != 0);
    const cell_width: f64 = @floatFromInt(cell.width);
    const cell_height: f64 = @floatFromInt(cell.height);
    const image_width: f64 = @floatFromInt(@max(1, width));
    const image_height: f64 = @floatFromInt(@max(1, height));
    const slot_cols: f64 = @floatFromInt(slot.width);
    const slot_rows: f64 = @floatFromInt(slot.height);
    const scale = @min(slot_cols * cell_width / image_width, slot_rows * cell_height / image_height);
    return .{
        .width = @intFromFloat(std.math.clamp(@round(image_width * scale / cell_width), 1, slot_cols)),
        .height = @intFromFloat(std.math.clamp(@round(image_height * scale / cell_height), 1, slot_rows)),
    };
}

/// The cells a tile takes: an image of `width` by `height` pixels fitted inside tile_cols by thumbnail_rows.
pub fn tileSize(width: u32, height: u32, cell: vxfw.Size) vxfw.Size {
    return fitted(width, height, cell, .{ .width = tile_cols, .height = thumbnail_rows });
}

/// How many whole tiles fit in `room` cells, leaving room for "+N" when some of the `total` held images do not fit; at least one.
/// `widths` are the first tiles in paste order, so it is no longer than `total`.
pub fn tilesShown(widths: []const u16, total: usize, room: usize) usize {
    var shown = widths.len;
    while (shown > 1) : (shown -= 1) {
        var used: usize = 0;
        for (widths[0..shown]) |cols| used += cols + tile_gap;
        const needed = if (shown == total) used - (tile_gap - 1) else used + std.fmt.count("+{d}", .{total - shown});
        if (needed <= room) break;
    }
    return shown;
}

test "a tile keeps its image's shape inside tile_cols by thumbnail_rows at the terminal's cell size" {
    const cell: vxfw.Size = .{ .width = 10, .height = 20 };
    try std.testing.expectEqual(@as(vxfw.Size, .{ .width = 8, .height = 3 }), tileSize(4, 3, cell));
    try std.testing.expectEqual(@as(vxfw.Size, .{ .width = 16, .height = 1 }), tileSize(400, 30, cell));
    try std.testing.expectEqual(@as(vxfw.Size, .{ .width = 1, .height = 3 }), tileSize(1, 1000, cell));
}

test "tilesShown keeps whole tiles and leaves room for +N when some images do not fit" {
    const widths = [_]u16{ 8, 8, 8, 8, 8, 8 };
    try std.testing.expectEqual(@as(usize, 6), tilesShown(&widths, 6, 66));
    try std.testing.expectEqual(@as(usize, 5), tilesShown(&widths, 6, 63 - 1));
    try std.testing.expectEqual(@as(usize, 4), tilesShown(&widths, 6, 56));
    try std.testing.expectEqual(@as(usize, 1), tilesShown(&widths, 6, 0));
}
