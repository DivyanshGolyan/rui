const std = @import("std");
const glyphs = @import("widgets/glyphs.zig");
const Bounded = @import("bounded.zig").Bounded;
const utf8_validation = @import("utf8_validation.zig");

pub const max_line_bytes = 256;
pub const ellipsis = glyphs.get(.unicode).ellipsis;

pub fn firstLine(bytes: []const u8) []const u8 {
    const end = std.mem.indexOfAny(u8, bytes, "\r\n") orelse bytes.len;
    return std.mem.trim(u8, bytes[0..end], " \t");
}

pub fn firstTextLine(bytes: []const u8) []const u8 {
    var lines = std.mem.tokenizeAny(u8, utf8_validation.validPrefix(bytes), "\r\n");
    while (lines.next()) |line| {
        const text = std.mem.trim(u8, line, " \t");
        if (text.len != 0) return text;
    }
    return "";
}

pub fn clippedPrefix(shown: []const u8, source: []const u8) bool {
    return std.mem.endsWith(u8, shown, ellipsis) and std.mem.startsWith(u8, source, shown[0 .. shown.len - ellipsis.len]);
}

test "captured commands distinguish clipped prefixes from other labels" {
    try std.testing.expect(clippedPrefix("de" ++ ellipsis, "demo"));
    try std.testing.expect(!clippedPrefix("de", "demo"));
    try std.testing.expect(!clippedPrefix("do" ++ ellipsis, "demo"));
}

pub fn cut(comptime limit: usize, bytes: []const u8) Bounded(limit) {
    var value: Bounded(limit) = .{};
    var out = std.Io.Writer.fixed(&value.bytes);
    write(&out, bytes, limit) catch unreachable;
    value.len = out.end;
    return value;
}

pub fn write(out: *std.Io.Writer, bytes: []const u8, limit: usize) std.Io.Writer.Error!void {
    if (bytes.len <= limit) return out.writeAll(bytes);
    var kept = utf8_validation.scalarStart(bytes, limit -| ellipsis.len);
    while (kept > 0 and bytes[kept - 1] == ' ') kept -= 1;
    try out.print("{s}{s}", .{ bytes[0..kept], ellipsis });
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
