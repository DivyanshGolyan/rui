const std = @import("std");
const vaxis = @import("vaxis");
const Size = vaxis.vxfw.Size;
const input_media = @import("input_media.zig");

pub const Held = struct {
    diagram: bool = false,
    digest: [32]u8,
    media: input_media.Metadata,
};

const thumbnail_rows: u16 = 3;
const tile_cols: u16 = 16;
const min_cols = 3;

pub const Preview = struct {
    size: Size,
    options: vaxis.Image.DrawOptions,
};

fn ceiling(numerator: u64, denominator: u64) u64 {
    return 1 + (numerator - 1) / denominator;
}

pub fn fitted(width: u32, height: u32, cell: Size, slot: Size) Preview {
    std.debug.assert(cell.width != 0 and cell.height != 0 and slot.width != 0 and slot.height != 0);
    const horizontal = @as(u64, @max(width, 1)) * cell.height;
    const vertical = @as(u64, @max(height, 1)) * cell.width;
    if (horizontal * slot.height > vertical * slot.width) return .{
        .size = .{ .width = slot.width, .height = @intCast(ceiling(vertical * slot.width, horizontal)) },
        .options = .{ .size = .{ .cols = slot.width } },
    };
    return .{
        .size = .{ .width = @intCast(ceiling(horizontal * slot.height, vertical)), .height = slot.height },
        .options = .{ .size = .{ .rows = slot.height } },
    };
}

pub fn visiblePreview(image: vaxis.Image, cell: Size, slot: Size, skipped: u16, visible: u16) ?struct { row: u16, preview: Preview } {
    var fit = fitted(image.width, image.height, cell, slot);
    const inset = (slot.height - fit.size.height) / 2;
    const start = @max(inset, skipped);
    const end = @min(inset + fit.size.height, skipped + visible);
    if (start >= end) return null;
    if (end - start != fit.size.height) {
        const y = @as(u32, image.height) * (start - inset) / fit.size.height;
        const bottom = ceiling(@as(u64, image.height) * (end - inset), fit.size.height);
        fit.size.height = end - start;
        fit.options.clip_region = .{ .y = @intCast(y), .height = @intCast(bottom - y) };
        fit.options.size = .{ .rows = fit.size.height, .cols = fit.size.width };
    }
    return .{ .row = start - skipped, .preview = fit };
}

pub fn preview(width: u32, height: u32, cell: Size) Preview {
    const slot: Size = .{ .width = tile_cols, .height = thumbnail_rows };
    var result = fitted(width, height, cell, slot);
    if (width == 0 or height == 0 or width > std.math.maxInt(u16) or height > std.math.maxInt(u16)) return result;
    const max_height = ceiling(@as(u64, width) * cell.height * thumbnail_rows, @as(u64, cell.width) * min_cols);
    const max_width = ceiling(@as(u64, height) * cell.width * tile_cols, cell.height);
    const w: u16 = @intCast(@min(width, max_width));
    const h: u16 = @intCast(@min(height, max_height));
    if (w != width or h != height) {
        result.options.clip_region = .{ .x = @intCast((width - w) / 2), .y = @intCast((height - h) / 2), .width = w, .height = h };
    }
    result.size.width = @max(min_cols, result.size.width);
    return result;
}

pub const Strip = struct {
    shown: usize = 0,
    height: u16,
    gap: u16,

    pub fn top(self: Strip, height: u16) u16 {
        return (self.height - height) / 2;
    }
};

pub fn pack(sizes: []const Size, total: usize, room: usize, kind: enum { composer, feed }) Strip {
    const control: u16 = @intFromBool(kind == .composer);
    var strip: Strip = .{ .height = @intFromBool(total != 0 and room != 0), .gap = 2 + control };
    var used: usize = 0;
    var tallest: u16 = 0;
    for (sizes[0..@min(sizes.len, total)], 0..) |size, i| {
        if (i != 0) used += strip.gap;
        used += size.width;
        if (used + control > room) break;
        tallest = @max(tallest, size.height);
        const remaining = total - i - 1;
        if (remaining != 0 and used + strip.gap + std.fmt.count("+{d}", .{remaining}) > room) continue;
        strip.shown = i + 1;
        strip.height = tallest;
    }
    return strip;
}

test "image previews preserve proportions with one terminal dimension and only clip extreme ratios" {
    const cell: Size = .{ .width = 10, .height = 20 };
    const Case = struct { w: u16, h: u16, cols: u16, rows: u16 };
    for ([_]Case{
        .{ .w = 9, .h = 16, .cols = 4, .rows = 3 },
        .{ .w = 1, .h = 1, .cols = 6, .rows = 3 },
        .{ .w = 4, .h = 3, .cols = 8, .rows = 3 },
        .{ .w = 1920, .h = 1080, .cols = 11, .rows = 3 },
        .{ .w = 4, .h = 1, .cols = 16, .rows = 2 },
        .{ .w = 8, .h = 1, .cols = 16, .rows = 1 },
    }) |case| {
        const image = preview(case.w, case.h, cell);
        try std.testing.expectEqual(Size{ .width = case.cols, .height = case.rows }, image.size);
        try std.testing.expect(image.options.clip_region == null);
        try std.testing.expect((image.options.size.?.cols == null) != (image.options.size.?.rows == null));
    }
    const tall = preview(100, 400, cell);
    try std.testing.expectEqual(Size{ .width = 3, .height = 3 }, tall.size);
    try std.testing.expectEqual(100, tall.options.clip_region.?.y.?);
    try std.testing.expectEqual(200, tall.options.clip_region.?.height.?);
    const wide = preview(1000, 50, cell);
    try std.testing.expectEqual(Size{ .width = 16, .height = 1 }, wide.size);
    try std.testing.expectEqual(300, wide.options.clip_region.?.x.?);
    try std.testing.expectEqual(400, wide.options.clip_region.?.width.?);
}

test "image strip height excludes hidden pictures and reserves controls and overflow" {
    const sizes = [_]Size{ .{ .width = 16, .height = 1 }, .{ .width = 3, .height = 3 } };
    const compact = pack(&sizes, 2, 20, .feed);
    try std.testing.expectEqual(1, compact.shown);
    try std.testing.expectEqual(1, compact.height);
    const mixed = pack(&sizes, 2, 21, .feed);
    try std.testing.expectEqual(2, mixed.shown);
    try std.testing.expectEqual(1, mixed.top(1));
    try std.testing.expectEqual(0, pack(&sizes, 2, 20, .composer).shown);
    try std.testing.expectEqual(1, pack(&sizes, 2, 21, .composer).shown);
    try std.testing.expectEqual(2, pack(&sizes, 2, 23, .composer).shown);
    try std.testing.expectEqual(0, pack(&sizes, 2, 0, .feed).shown);
    try std.testing.expectEqual(0, pack(&sizes, 0, 80, .composer).height);
}

test "image preview source stays centered and fits reserved cells across font proportions" {
    for ([_]Size{ .{ .width = 7, .height = 15 }, .{ .width = 13, .height = 22 }, .{ .width = 20, .height = 20 } }) |cell| {
        for ([_]u16{ 1, 99, 257, 1920, 65535 }) |w| for ([_]u16{ 1, 83, 401, 1080, 65535 }) |h| {
            const image = preview(w, h, cell);
            try std.testing.expect(image.size.width >= 3 and image.size.width <= 16);
            try std.testing.expect(image.size.height >= 1 and image.size.height <= 3);
            const source = image.options.clip_region;
            const width: u64 = if (source) |clip| clip.width.? else w;
            const height: u64 = if (source) |clip| clip.height.? else h;
            if (source) |clip| {
                try std.testing.expectEqual((w - width) / 2, clip.x.?);
                try std.testing.expectEqual((h - height) / 2, clip.y.?);
            }
            const limits = image.options.size.?;
            const across = image.size.width * cell.width * height;
            const down = image.size.height * cell.height * width;
            if (limits.rows != null) {
                try std.testing.expect(limits.cols == null and down <= across);
            } else {
                try std.testing.expect(limits.cols != null and across <= down);
            }
            const original = fitted(w, h, cell, .{ .width = 80, .height = 24 });
            try std.testing.expect(original.options.clip_region == null);
        };
    }
}
