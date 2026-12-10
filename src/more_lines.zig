const std = @import("std");

pub const mark = "┄";
pub const max_count_bytes = std.fmt.count("{d} more lines", .{std.math.maxInt(u64)});
pub const max_marker_bytes = mark.len + " ".len + max_count_bytes;

pub fn count(buffer: *[max_count_bytes]u8, hidden: u64) []const u8 {
    return std.fmt.bufPrint(buffer, "{d} more {s}", .{ hidden, if (hidden == 1) "line" else "lines" }) catch unreachable;
}

pub fn marker(buffer: *[max_marker_bytes]u8, hidden: u64) []const u8 {
    var words: [max_count_bytes]u8 = undefined;
    return std.fmt.bufPrint(buffer, mark ++ " {s}", .{count(&words, hidden)}) catch unreachable;
}

test "hidden lines read one way, singular for one" {
    var words: [max_count_bytes]u8 = undefined;
    var line: [max_marker_bytes]u8 = undefined;
    for ([_]struct { u64, []const u8 }{ .{ 0, "0 more lines" }, .{ 1, "1 more line" }, .{ 2, "2 more lines" }, .{ std.math.maxInt(u64), "18446744073709551615 more lines" } }) |case| {
        try std.testing.expectEqualStrings(case[1], count(&words, case[0]));
        try std.testing.expect(std.mem.startsWith(u8, marker(&line, case[0]), mark ++ " "));
        try std.testing.expectEqualStrings(case[1], marker(&line, case[0])[mark.len + 1 ..]);
    }
}
