const std = @import("std");
const Bounded = @import("bounded.zig").Bounded;
const session_line = @import("session_line.zig");
const display_text = @import("display_text.zig");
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

pub const bubble_capacity = std.fmt.count("{d} · ", .{std.math.maxInt(u64)}) + session_line.max_line_bytes + session_line.ellipsis.len;

/// The text of the faded bubble for Messages the model has not read yet: the newest line, after how many wait when more than one does,
/// spelled as the feed spells it under `method` (a cluster no cell can show becomes its escape) and cut to `width` cells.
/// Measuring the escapes here, not the raw clusters, is what keeps the band the feed draws around this text one row tall.
pub fn bubbleText(buffer: *[bubble_capacity]u8, line: []const u8, count: u64, width: usize, method: Method) []const u8 {
    std.debug.assert(count != 0 and line.len <= session_line.max_line_bytes);
    var joined: [bubble_capacity]u8 = undefined;
    var source = std.Io.Writer.fixed(&joined);
    if (count > 1) source.print("{d} · ", .{count}) catch unreachable;
    source.writeAll(line) catch unreachable;
    const text = source.buffered();
    const ellipsis = session_line.cells(session_line.ellipsis, method);
    var out = std.Io.Writer.fixed(buffer[0 .. buffer.len - session_line.ellipsis.len]);
    var used: usize = 0;
    // The longest prefix that still leaves room for the ellipsis, where a cut ends.
    var cut_at: usize = 0;
    const whole = done: {
        var clusters = unicode.graphemeIterator(text);
        while (clusters.next()) |cluster| {
            var shown: display_text.Cluster = .{ .raw = cluster.bytes(text), .method = method };
            while (shown.next()) |piece| {
                if (used + piece.cells > width) break :done false;
                out.writeAll(piece.bytes) catch break :done false;
                used += piece.cells;
                if (used + ellipsis <= width) cut_at = out.buffered().len;
            }
        }
        break :done true;
    };
    if (whole) return out.buffered();
    if (ellipsis > width) return buffer[0..0];
    @memcpy(buffer[cut_at..][0..session_line.ellipsis.len], session_line.ellipsis);
    return buffer[0 .. cut_at + session_line.ellipsis.len];
}

test "the faded bubble shows the newest line after how many wait, cut to its room" {
    var buffer: [bubble_capacity]u8 = undefined;
    try std.testing.expectEqualStrings("also update docs/using-rui.md", bubbleText(&buffer, "also update docs/using-rui.md", 1, 80, .unicode));
    try std.testing.expectEqualStrings("3 · also update docs/using-rui.md", bubbleText(&buffer, "also update docs/using-rui.md", 3, 80, .unicode));
    try std.testing.expectEqualStrings("also upda…", bubbleText(&buffer, "also update docs", 1, 10, .unicode));
    try std.testing.expectEqualStrings("12 · a…", bubbleText(&buffer, "also", 12, 7, .unicode));
    try std.testing.expectEqualStrings("日本…", bubbleText(&buffer, "日本語です", 1, 6, .unicode));
    try std.testing.expectEqualStrings("…", bubbleText(&buffer, "also", 3, 1, .unicode));
    try std.testing.expectEqualStrings("", bubbleText(&buffer, "also", 1, 0, .unicode));
    // A cluster no cell can show is measured, and cut, as the escape the feed draws for it.
    try std.testing.expectEqualStrings("a\\u{200b}b", bubbleText(&buffer, "a\u{200b}b", 1, 10, .unicode));
    try std.testing.expectEqualStrings("a\\u{200b}…", bubbleText(&buffer, "a\u{200b}bc", 1, 10, .unicode));
    try std.testing.expectEqualStrings("ok 🧑‍🧑‍🧑‍🧑‍🧑", bubbleText(&buffer, "ok 🧑‍🧑‍🧑‍🧑‍🧑", 1, 5, .unicode));
    try std.testing.expectEqualStrings("ok \\u{1f9d1}…", bubbleText(&buffer, "ok 🧑‍🧑‍🧑‍🧑‍🧑", 1, 14, .wcwidth));
}
