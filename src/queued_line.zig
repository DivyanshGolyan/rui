const std = @import("std");
const Bounded = @import("bounded.zig").Bounded;
const session_line = @import("session_line.zig");

pub const Method = session_line.Method;

pub const Line = Bounded(session_line.max_line_bytes);

pub const Shown = struct { admission: u64, line: Line };

pub const Waiting = struct { line: []const u8, count: u64 };

pub fn local(text: []const u8, has_image: bool) Line {
    const first = session_line.plain(session_line.max_line_bytes, session_line.firstLine(text));
    if (!has_image) return first;
    const image = @import("part_text.zig").first_image;
    if (first.len == 0) return session_line.plain(session_line.max_line_bytes, image);
    var buffer: [session_line.max_line_bytes + image.len + 1]u8 = undefined;
    const joined = std.fmt.bufPrint(&buffer, "{s} {s}", .{ image, first.slice() }) catch unreachable;
    return session_line.plain(session_line.max_line_bytes, joined);
}

pub const bubble_capacity = std.fmt.count("{d} · ", .{std.math.maxInt(u64)}) + session_line.max_line_bytes + session_line.ellipsis.len;

/// The text of the faded bubble for Messages the model has not read yet: the newest line, after how many wait when more than one does, cut to `width` cells.
pub fn bubbleText(buffer: *[bubble_capacity]u8, line: []const u8, count: u64, width: usize, method: Method) []const u8 {
    std.debug.assert(count != 0 and line.len <= session_line.max_line_bytes);
    var out = std.Io.Writer.fixed(buffer);
    if (count > 1) out.print("{d} · ", .{count}) catch unreachable;
    out.writeAll(line) catch unreachable;
    const text = out.buffered();
    if (session_line.cells(text, method) <= width) return text;
    const kept = session_line.fit(text, width -| session_line.cells(session_line.ellipsis, method), method);
    @memcpy(buffer[kept.len..][0..session_line.ellipsis.len], session_line.ellipsis);
    return buffer[0 .. kept.len + session_line.ellipsis.len];
}

test "the faded bubble shows the newest line after how many wait, cut to its room" {
    var buffer: [bubble_capacity]u8 = undefined;
    try std.testing.expectEqualStrings("also update docs/using-rui.md", bubbleText(&buffer, "also update docs/using-rui.md", 1, 80, .unicode));
    try std.testing.expectEqualStrings("3 · also update docs/using-rui.md", bubbleText(&buffer, "also update docs/using-rui.md", 3, 80, .unicode));
    try std.testing.expectEqualStrings("also upda…", bubbleText(&buffer, "also update docs", 1, 10, .unicode));
    try std.testing.expectEqualStrings("12 · a…", bubbleText(&buffer, "also", 12, 7, .unicode));
    try std.testing.expectEqualStrings("日本…", bubbleText(&buffer, "日本語です", 1, 6, .unicode));
    try std.testing.expectEqualStrings("…", bubbleText(&buffer, "also", 3, 1, .unicode));
}
