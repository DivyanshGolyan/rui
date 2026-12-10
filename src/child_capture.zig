const std = @import("std");

pub const stderr_limit = 4096;

pub const Streams = struct {
    stdout_limit: usize,
    closed: [2]bool = .{ false, false },

    pub fn reader(self: *const Streams, stream: usize, handle: c_int) c_int {
        return if (self.closed[stream]) -1 else handle;
    }

    pub fn take(self: *Streams, held: [2]usize, counts: [2]usize, closed: [2]bool) error{StreamTooLong}!void {
        if (held[0] + counts[0] > self.stdout_limit or held[1] + counts[1] > stderr_limit) return error.StreamTooLong;
        for (&self.closed, closed) |*was, now| was.* = was.* or now;
    }

    pub fn pending(self: *const Streams, input_open: bool) bool {
        return input_open or !self.closed[0] or !self.closed[1];
    }

    pub fn idle(self: *const Streams, input_open: bool, progressed: bool) bool {
        return !progressed and self.pending(input_open);
    }
};

test "a capture reads each stream until it closes, refuses bytes past either stream's limit, and waits only while it made no progress and something is still open" {
    const Row = struct { held: [2]usize, counts: [2]usize, closed: [2]bool, refused: bool };
    const rows = [_]Row{
        .{ .held = .{ 0, 0 }, .counts = .{ 0, 0 }, .closed = .{ false, false }, .refused = false },
        .{ .held = .{ 10, 0 }, .counts = .{ 0, 0 }, .closed = .{ false, false }, .refused = false },
        .{ .held = .{ 6, 0 }, .counts = .{ 4, 0 }, .closed = .{ false, false }, .refused = false },
        .{ .held = .{ 6, 0 }, .counts = .{ 5, 0 }, .closed = .{ false, false }, .refused = true },
        .{ .held = .{ 11, 0 }, .counts = .{ 0, 0 }, .closed = .{ false, false }, .refused = true },
        .{ .held = .{ 0, 4000 }, .counts = .{ 0, 96 }, .closed = .{ false, false }, .refused = false },
        .{ .held = .{ 0, 4000 }, .counts = .{ 0, 97 }, .closed = .{ false, false }, .refused = true },
        .{ .held = .{ 10, 4096 }, .counts = .{ 0, 0 }, .closed = .{ true, true }, .refused = false },
        .{ .held = .{ 0, 0 }, .counts = .{ 11, 0 }, .closed = .{ true, false }, .refused = true },
    };
    for (&rows) |*row| {
        var streams: Streams = .{ .stdout_limit = 10 };
        if (row.refused) {
            try std.testing.expectError(error.StreamTooLong, streams.take(row.held, row.counts, row.closed));
            try std.testing.expectEqual([2]bool{ false, false }, streams.closed);
        } else {
            try streams.take(row.held, row.counts, row.closed);
            try std.testing.expectEqual(row.closed, streams.closed);
        }
    }

    var streams: Streams = .{ .stdout_limit = 10 };
    try std.testing.expectEqual(@as(c_int, 7), streams.reader(0, 7));
    try std.testing.expectEqual(@as(c_int, 8), streams.reader(1, 8));
    try std.testing.expect(streams.pending(false));
    try streams.take(.{ 0, 0 }, .{ 0, 0 }, .{ true, false });
    try std.testing.expectEqual(@as(c_int, -1), streams.reader(0, 7));
    try std.testing.expectEqual(@as(c_int, 8), streams.reader(1, 8));
    try streams.take(.{ 0, 0 }, .{ 0, 0 }, .{ false, false });
    try std.testing.expectEqual(@as(c_int, -1), streams.reader(0, 7));
    try std.testing.expect(streams.pending(false));
    try std.testing.expect(streams.idle(false, false));
    try std.testing.expect(!streams.idle(false, true));
    try streams.take(.{ 0, 0 }, .{ 0, 0 }, .{ false, true });
    try std.testing.expectEqual(@as(c_int, -1), streams.reader(1, 8));
    try std.testing.expect(!streams.pending(false));
    try std.testing.expect(streams.pending(true));
    try std.testing.expect(!streams.idle(false, false));
    try std.testing.expect(streams.idle(true, false));
    try std.testing.expect(!streams.idle(true, true));
    const stderr_open: Streams = .{ .stdout_limit = 10, .closed = .{ true, false } };
    try std.testing.expect(stderr_open.pending(false));
    try std.testing.expect(stderr_open.idle(false, false));
}
