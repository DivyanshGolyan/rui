const std = @import("std");
const Bounded = @import("bounded.zig").Bounded;
const session_line = @import("session_line.zig");
const display_text = @import("display_text.zig");
const glyphs = @import("glyphs.zig");
const text_cut = @import("text_cut.zig");
const unicode = @import("terminal_unicode");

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

const max_mark_bytes = max: {
    var bytes = 0;
    for (glyphs.table.values) |set| bytes = @max(bytes, set.ellipsis.len);
    break :max bytes;
};

pub const bubble_capacity = std.fmt.count("{d} · ", .{std.math.maxInt(u64)}) + session_line.max_line_bytes + max_mark_bytes;

pub fn bubbleText(buffer: *[bubble_capacity]u8, line: []const u8, count: u64, width: usize, script: glyphs.Script, method: Method) []const u8 {
    std.debug.assert(count != 0 and line.len <= session_line.max_line_bytes);
    var joined: [bubble_capacity]u8 = undefined;
    var source = std.Io.Writer.fixed(&joined);
    if (count > 1) source.print("{d} · ", .{count}) catch unreachable;
    source.writeAll(line) catch unreachable;
    const text = source.buffered();
    var total: usize = 0;
    var clusters = unicode.graphemeIterator(text);
    while (clusters.next()) |cluster| {
        var shown: display_text.Cluster = .{ .raw = cluster.bytes(text), .method = method };
        while (shown.next()) |piece| total += piece.cells;
    }
    const fitted = text_cut.plan(total, width, script, method);
    const room = buffer.len - fitted.mark.len;
    var used: usize = 0;
    var end: usize = 0;
    clusters = unicode.graphemeIterator(text);
    walk: while (clusters.next()) |cluster| {
        var shown: display_text.Cluster = .{ .raw = cluster.bytes(text), .method = method };
        while (shown.next()) |piece| {
            if (used + piece.cells > fitted.budget or end + piece.bytes.len > room) break :walk;
            @memcpy(buffer[end..][0..piece.bytes.len], piece.bytes);
            end += piece.bytes.len;
            used += piece.cells;
        }
    }
    @memcpy(buffer[end..][0..fitted.mark.len], fitted.mark);
    return buffer[0 .. end + fitted.mark.len];
}

test "the faded bubble shows the newest line after how many wait, cut to its room" {
    var buffer: [bubble_capacity]u8 = undefined;
    try std.testing.expectEqualStrings("also update docs/using-rui.md", bubbleText(&buffer, "also update docs/using-rui.md", 1, 80, .unicode, .unicode));
    try std.testing.expectEqualStrings("3 · also update docs/using-rui.md", bubbleText(&buffer, "also update docs/using-rui.md", 3, 80, .unicode, .unicode));
    try std.testing.expectEqualStrings("also upda…", bubbleText(&buffer, "also update docs", 1, 10, .unicode, .unicode));
    try std.testing.expectEqualStrings("3 · also ...", bubbleText(&buffer, "also update docs", 3, 12, .ascii, .unicode));
    try std.testing.expectEqualStrings("12 · a…", bubbleText(&buffer, "also", 12, 7, .unicode, .unicode));
    try std.testing.expectEqualStrings("日本…", bubbleText(&buffer, "日本語です", 1, 6, .unicode, .unicode));
    try std.testing.expectEqualStrings("…", bubbleText(&buffer, "also", 3, 1, .unicode, .unicode));
    try std.testing.expectEqualStrings("", bubbleText(&buffer, "also", 1, 0, .unicode, .unicode));
    try std.testing.expectEqualStrings("a\\u{200b}b", bubbleText(&buffer, "a\u{200b}b", 1, 10, .unicode, .unicode));
    try std.testing.expectEqualStrings("a\\u{200b}…", bubbleText(&buffer, "a\u{200b}bc", 1, 10, .unicode, .unicode));
    try std.testing.expectEqualStrings("ok 🧑‍🧑‍🧑‍🧑‍🧑", bubbleText(&buffer, "ok 🧑‍🧑‍🧑‍🧑‍🧑", 1, 5, .unicode, .unicode));
    try std.testing.expectEqualStrings("ok \\u{1f9d1}…", bubbleText(&buffer, "ok 🧑‍🧑‍🧑‍🧑‍🧑", 1, 14, .unicode, .wcwidth));
}
