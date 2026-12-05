const std = @import("std");
const Bounded = @import("bounded.zig").Bounded;
const utf8_validation = @import("utf8_validation.zig");

pub const max_line_bytes = 256;
pub const ellipsis = "…";

pub fn firstLine(bytes: []const u8) []const u8 {
    const end = std.mem.indexOfAny(u8, bytes, "\r\n") orelse bytes.len;
    return std.mem.trim(u8, bytes[0..end], " \t");
}

/// The first line with text in `bytes`, from the longest valid UTF-8 prefix, so a head read short of the whole value never yields a partial character.
pub fn firstTextLine(bytes: []const u8) []const u8 {
    var lines = std.mem.tokenizeAny(u8, utf8_validation.validPrefix(bytes), "\r\n");
    while (lines.next()) |line| {
        const text = std.mem.trim(u8, line, " \t");
        if (text.len != 0) return text;
    }
    return "";
}

pub fn cut(comptime limit: usize, bytes: []const u8) Bounded(limit) {
    var value: Bounded(limit) = .{};
    const kept = if (bytes.len <= limit) bytes.len else utf8_validation.scalarStart(bytes, limit - ellipsis.len);
    @memcpy(value.bytes[0..kept], bytes[0..kept]);
    value.len = kept;
    if (kept < bytes.len) {
        @memcpy(value.bytes[kept..][0..ellipsis.len], ellipsis);
        value.len += ellipsis.len;
    }
    return value;
}

test "firstTextLine skips blank lines and never ends in a partial character" {
    const Case = struct { bytes: []const u8, line: []const u8 };
    for ([_]Case{
        .{ .bytes = "\nBuilding 3/10", .line = "Building 3/10" },
        .{ .bytes = "\r\n  \t\r\nok\nrest", .line = "ok" },
        .{ .bytes = "  \n\t\r\n", .line = "" },
        .{ .bytes = "", .line = "" },
        .{ .bytes = "  é" ++ "\xc3", .line = "é" },
        .{ .bytes = "   \xc3", .line = "" },
    }) |case| try std.testing.expectEqualStrings(case.line, firstTextLine(case.bytes));
}
