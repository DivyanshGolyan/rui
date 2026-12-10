const std = @import("std");

const units = [_][]const u8{ "B", "KB", "MB", "GB", "TB", "PB", "EB" };

pub const max_text_bytes = std.fmt.count("{d}", .{std.math.maxInt(u64)}) + " KB".len;

pub fn text(bytes: u64, buffer: *[max_text_bytes]u8) []const u8 {
    var unit: usize = 0;
    var scale: u128 = 1;
    while (unit + 1 < units.len and rounded(bytes, scale, 1) >= 1024) : (unit += 1) scale *= 1024;
    const tenths = rounded(bytes, scale, 10);
    if (unit != 0 and tenths < 100) return std.fmt.bufPrint(buffer, "{d}.{d} {s}", .{ tenths / 10, tenths % 10, units[unit] }) catch unreachable;
    return std.fmt.bufPrint(buffer, "{d} {s}", .{ rounded(bytes, scale, 1), units[unit] }) catch unreachable;
}

pub fn comptimeText(comptime bytes: u64) []const u8 {
    const Shown = struct {
        const value = blk: {
            var buffer: [max_text_bytes]u8 = undefined;
            const shown = text(bytes, &buffer);
            var copy: [shown.len]u8 = undefined;
            @memcpy(&copy, shown);
            const final = copy;
            break :blk final;
        };
    };
    return &Shown.value;
}

fn rounded(bytes: u64, scale: u128, parts: u128) u128 {
    return (@as(u128, bytes) * parts + scale / 2) / scale;
}

test "sizes count in 1024s, step up a unit before showing 1024, and keep one decimal below ten" {
    var buffer: [max_text_bytes]u8 = undefined;
    const kib = 1024;
    const mib = 1024 * kib;
    const gib = 1024 * mib;
    for ([_]struct { u64, []const u8 }{
        .{ 0, "0 B" },
        .{ 9, "9 B" },
        .{ 1023, "1023 B" },
        .{ 1024, "1.0 KB" },
        .{ 1075, "1.0 KB" },
        .{ 1076, "1.1 KB" },
        .{ 10 * kib - 52, "9.9 KB" },
        .{ 10 * kib - 51, "10 KB" },
        .{ 65_536, "64 KB" },
        .{ 245_012, "239 KB" },
        .{ mib - 512, "1.0 MB" },
        .{ 1_500_000, "1.4 MB" },
        .{ 38 * mib, "38 MB" },
        .{ gib - 1, "1.0 GB" },
        .{ gib + gib / 2, "1.5 GB" },
        .{ std.math.maxInt(u64), "16 EB" },
    }) |case| {
        try std.testing.expectEqualStrings(case[1], text(case[0], &buffer));
    }
    try std.testing.expectEqualStrings("366 MB", comptimeText(384_000_000));
}
