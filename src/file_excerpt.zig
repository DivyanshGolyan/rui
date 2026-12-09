const std = @import("std");
const excerpt = @import("excerpt.zig");

pub fn retainedPath(scratch_path: []const u8, name: []const u8, out: []u8) ?[]const u8 {
    return std.fmt.bufPrint(out, "{s}/{s}", .{ scratch_path, name }) catch null;
}

pub fn admitStreams(count: usize, longest_label: usize) error{ TooManyStreams, InvalidRetainedLabel }!void {
    if (count > excerpt.max_retained) return error.TooManyStreams;
    if (longest_label > excerpt.max_label_bytes) return error.InvalidRetainedLabel;
}

pub const SampleRead = struct {
    length: u64,
    take: usize,
    head_read: usize,
    tail_read: usize,
    tail_at: u64,
    context: usize,

    pub fn of(length: u64, take: usize) SampleRead {
        if (length <= take) return .{ .length = length, .take = take, .head_read = take, .tail_read = 0, .tail_at = 0, .context = 0 };
        const head_take = take / 2;
        const tail_take = take - head_take;
        const tail_offset = length - tail_take;
        const context: usize = @intCast(@min(tail_offset, 4));
        return .{
            .length = length,
            .take = take,
            .head_read = @intCast(@min(length, head_take + 3)),
            .tail_read = tail_take + context,
            .tail_at = tail_offset - context,
            .context = context,
        };
    }

    pub fn sample(plan: SampleRead, head: []const u8, tail: []const u8) excerpt.Seekable {
        if (plan.length <= plan.take) return .{ .head = head, .tail = "", .tail_starts_line = true, .source_length = plan.length };
        var head_end: usize = 0;
        while (head_end < plan.take / 2) head_end += excerpt.utf8Unit(head, head_end).source;
        var start: usize = 0;
        while (start < plan.context) {
            const next = start + excerpt.utf8Unit(tail, start).source;
            if (next > plan.context) break;
            start = next;
        }
        return .{
            .head = head[0..head_end],
            .tail = tail[start..],
            .tail_starts_line = if (start == 0) plan.tail_at == 0 else tail[start - 1] == '\n',
            .source_length = plan.length,
        };
    }
};

pub fn writeCut(sample: excerpt.Seekable, cut: excerpt.Cut, out: []u8) std.Io.Writer.Error![]const u8 {
    var writer: std.Io.Writer = .fixed(out);
    try writeValid(&writer, sample.head[0..cut.head_end]);
    if (cut.truncated) {
        if (cut.head_end != 0 and sample.head[cut.head_end - 1] != '\n') try writer.writeByte('\n');
        try writer.print("[{d} bytes left out]\n", .{cut.left_out});
        const tail = if (sample.head.len == sample.source_length) sample.head else sample.tail;
        try writeValid(&writer, tail[cut.tail_start..]);
    }
    return writer.buffered();
}

fn writeValid(writer: *std.Io.Writer, bytes: []const u8) std.Io.Writer.Error!void {
    var at: usize = 0;
    while (at < bytes.len) {
        const unit = excerpt.utf8Unit(bytes, at);
        if (unit.valid) try writer.writeAll(bytes[at..][0..unit.source]) else try writer.writeAll("\u{fffd}");
        at += unit.source;
    }
}

test "a retained path joins the scratch directory and the spill name, or is absent when it does not fit" {
    var out: [8]u8 = undefined;
    try std.testing.expectEqualStrings("/s/name", retainedPath("/s", "name", &out).?);
    try std.testing.expectEqualStrings("/sc/name", retainedPath("/sc", "name", &out).?);
    try std.testing.expectEqual(null, retainedPath("/scr", "name", &out));
    try std.testing.expectEqualStrings("/", retainedPath("", "", &out).?);
}

test "file streams are admitted only up to the retained count and the label width" {
    const wide = excerpt.max_label_bytes + 1;
    const exact = excerpt.max_label_bytes;
    const Row = struct { count: usize, longest: usize, want: error{ TooManyStreams, InvalidRetainedLabel }!void };
    const rows = [_]Row{
        .{ .count = 0, .longest = 0, .want = {} },
        .{ .count = 1, .longest = exact, .want = {} },
        .{ .count = excerpt.max_retained, .longest = exact, .want = {} },
        .{ .count = excerpt.max_retained + 1, .longest = 1, .want = error.TooManyStreams },
        .{ .count = excerpt.max_retained + 1, .longest = wide, .want = error.TooManyStreams },
        .{ .count = 1, .longest = wide, .want = error.InvalidRetainedLabel },
        .{ .count = excerpt.max_retained, .longest = wide, .want = error.InvalidRetainedLabel },
    };
    for (rows) |row| try std.testing.expectEqual(row.want, admitStreams(row.count, row.longest));
}

test "a file sample reads its head and tail around the take and starts each on a scalar boundary" {
    const Row = struct {
        source: []const u8,
        take: usize,
        head_read: usize,
        tail_read: usize,
        tail_at: u64,
        head: []const u8,
        tail: []const u8,
        tail_starts_line: bool,
    };
    const rows = [_]Row{
        .{ .source = "abc", .take = 3, .head_read = 3, .tail_read = 0, .tail_at = 0, .head = "abc", .tail = "", .tail_starts_line = true },
        .{ .source = "", .take = 0, .head_read = 0, .tail_read = 0, .tail_at = 0, .head = "", .tail = "", .tail_starts_line = true },
        .{ .source = "abcdefghij", .take = 4, .head_read = 5, .tail_read = 6, .tail_at = 4, .head = "ab", .tail = "ij", .tail_starts_line = false },
        .{ .source = "abc\nefghij", .take = 4, .head_read = 5, .tail_read = 6, .tail_at = 4, .head = "ab", .tail = "ij", .tail_starts_line = false },
        .{ .source = "abcdefg\nij", .take = 4, .head_read = 5, .tail_read = 6, .tail_at = 4, .head = "ab", .tail = "ij", .tail_starts_line = true },
        .{ .source = "abcde", .take = 4, .head_read = 5, .tail_read = 5, .tail_at = 0, .head = "ab", .tail = "de", .tail_starts_line = false },
        .{ .source = "abc", .take = 2, .head_read = 3, .tail_read = 3, .tail_at = 0, .head = "a", .tail = "c", .tail_starts_line = false },
        .{ .source = "ab", .take = 1, .head_read = 2, .tail_read = 2, .tail_at = 0, .head = "", .tail = "b", .tail_starts_line = false },
        .{ .source = "ab", .take = 0, .head_read = 2, .tail_read = 2, .tail_at = 0, .head = "", .tail = "", .tail_starts_line = false },
        .{ .source = "\u{e9}\u{e9}xxxxxx\u{1f642}", .take = 6, .head_read = 6, .tail_read = 7, .tail_at = 7, .head = "\u{e9}\u{e9}", .tail = "\u{1f642}", .tail_starts_line = false },
        .{ .source = "a\u{e9}xxxxxxxx\u{e9}b", .take = 4, .head_read = 5, .tail_read = 6, .tail_at = 8, .head = "a\u{e9}", .tail = "\u{e9}b", .tail_starts_line = false },
        .{ .source = "\u{1f642}b", .take = 4, .head_read = 5, .tail_read = 5, .tail_at = 0, .head = "\u{1f642}", .tail = "\u{1f642}b", .tail_starts_line = true },
        .{ .source = "xxxxxx\n\u{1f642}y", .take = 4, .head_read = 5, .tail_read = 6, .tail_at = 6, .head = "xx", .tail = "\u{1f642}y", .tail_starts_line = true },
    };
    for (rows, 0..) |row, at| {
        errdefer std.debug.print("row {d}\n", .{at});
        const plan: SampleRead = .of(row.source.len, row.take);
        try std.testing.expectEqual(row.head_read, plan.head_read);
        try std.testing.expectEqual(row.tail_read, plan.tail_read);
        try std.testing.expectEqual(row.tail_at, plan.tail_at);
        const tail_at: usize = @intCast(plan.tail_at);
        const sample = plan.sample(row.source[0..plan.head_read], row.source[tail_at..][0..plan.tail_read]);
        try std.testing.expectEqualStrings(row.head, sample.head);
        try std.testing.expectEqualStrings(row.tail, sample.tail);
        try std.testing.expectEqual(row.tail_starts_line, sample.tail_starts_line);
        try std.testing.expectEqual(@as(u64, row.source.len), sample.source_length);
    }
}

test "a cut sample writes its valid head, the left-out note on its own line, and its tail" {
    const Row = struct { sample: excerpt.Seekable, cut: excerpt.Cut, want: []const u8 };
    const whole: excerpt.Seekable = .{ .head = "abc\xffd", .tail = "", .tail_starts_line = true, .source_length = 5 };
    const split: excerpt.Seekable = .{ .head = "ab\n", .tail = "yz", .tail_starts_line = false, .source_length = 20 };
    const rows = [_]Row{
        .{ .sample = whole, .cut = .{ .head_end = 5, .tail_start = 5, .left_out = 0, .truncated = false }, .want = "abc\u{fffd}d" },
        .{ .sample = whole, .cut = .{ .head_end = 2, .tail_start = 4, .left_out = 2, .truncated = true }, .want = "ab\n[2 bytes left out]\nd" },
        .{ .sample = whole, .cut = .{ .head_end = 0, .tail_start = 3, .left_out = 3, .truncated = true }, .want = "[3 bytes left out]\n\u{fffd}d" },
        .{ .sample = split, .cut = .{ .head_end = 3, .tail_start = 0, .left_out = 15, .truncated = true }, .want = "ab\n[15 bytes left out]\nyz" },
        .{ .sample = split, .cut = .{ .head_end = 2, .tail_start = 1, .left_out = 17, .truncated = true }, .want = "ab\n[17 bytes left out]\nz" },
        .{ .sample = split, .cut = .{ .head_end = 0, .tail_start = 2, .left_out = 20, .truncated = true }, .want = "[20 bytes left out]\n" },
    };
    var out: [64]u8 = undefined;
    for (rows) |row| try std.testing.expectEqualStrings(row.want, try writeCut(row.sample, row.cut, &out));
    try std.testing.expectError(error.WriteFailed, writeCut(whole, rows[1].cut, out[0..4]));
}
