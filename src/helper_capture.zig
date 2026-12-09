const std = @import("std");

pub const max_stderr = 64 * 1024;

pub fn stop(cancelled: bool, now_ns: i96, deadline_ns: i96) error{ Cancelled, Timeout }!void {
    if (cancelled) return error.Cancelled;
    if (now_ns >= deadline_ns) return error.Timeout;
}

pub const Tally = struct {
    output: []u8,
    used: usize = 0,
    stderr: usize = 0,

    pub const Stream = enum(u1) { stdout, stderr };

    pub fn take(self: *Tally, stream: Stream, bytes: []const u8) error{HelperOutputTooLong}!void {
        switch (stream) {
            .stdout => {
                if (bytes.len > self.output.len - self.used) return error.HelperOutputTooLong;
                @memcpy(self.output[self.used..][0..bytes.len], bytes);
                self.used += bytes.len;
            },
            .stderr => {
                if (bytes.len > max_stderr - self.stderr) return error.HelperOutputTooLong;
                self.stderr += bytes.len;
            },
        }
    }
};

pub const Streams = struct {
    tally: Tally,
    closed: [2]bool,

    pub fn init(output: []u8, discard_stderr: bool) Streams {
        return .{ .tally = .{ .output = output }, .closed = .{ false, discard_stderr } };
    }

    pub fn open(self: *const Streams) bool {
        return !self.closed[0] or !self.closed[1];
    }

    pub fn ended(self: *const Streams, stream: Tally.Stream) bool {
        return self.closed[@backingInt(stream)];
    }

    pub fn read(self: *Streams, stream: Tally.Stream, result: isize, errno: anytype, buffer: []const u8) error{ InputOutput, HelperOutputTooLong }!bool {
        if (result < 0) {
            if (errno == .AGAIN or errno == .INTR) return false;
            return error.InputOutput;
        }
        if (result == 0) {
            self.closed[@backingInt(stream)] = true;
            return false;
        }
        try self.tally.take(stream, buffer[0..@intCast(result)]);
        return true;
    }
};

test "a cancelled helper stops first, then one whose deadline has come" {
    const Row = struct { cancelled: bool, at: i96, want: error{ Cancelled, Timeout }!void };
    for ([_]Row{
        .{ .cancelled = false, .at = 99, .want = {} },
        .{ .cancelled = false, .at = 100, .want = error.Timeout },
        .{ .cancelled = false, .at = 101, .want = error.Timeout },
        .{ .cancelled = true, .at = 99, .want = error.Cancelled },
        .{ .cancelled = true, .at = 100, .want = error.Cancelled },
    }) |row| {
        if (row.want) |_| try stop(row.cancelled, row.at, 100) else |err| try std.testing.expectError(err, stop(row.cancelled, row.at, 100));
    }
}

test "stdout may fill the caller's buffer and stderr its own bound, and no byte more" {
    const Step = struct { stream: Tally.Stream, len: usize };
    const Row = struct { steps: []const Step, want: error{HelperOutputTooLong}!void, used: usize, stderr: usize, text: []const u8 = "" };
    for ([_]Row{
        .{ .steps = &.{}, .want = {}, .used = 0, .stderr = 0 },
        .{ .steps = &.{ .{ .stream = .stdout, .len = 3 }, .{ .stream = .stdout, .len = 5 } }, .want = {}, .used = 8, .stderr = 0, .text = "abcabcde" },
        .{ .steps = &.{ .{ .stream = .stdout, .len = 8 }, .{ .stream = .stdout, .len = 0 } }, .want = {}, .used = 8, .stderr = 0 },
        .{ .steps = &.{ .{ .stream = .stdout, .len = 8 }, .{ .stream = .stdout, .len = 1 } }, .want = error.HelperOutputTooLong, .used = 8, .stderr = 0 },
        .{ .steps = &.{.{ .stream = .stdout, .len = 9 }}, .want = error.HelperOutputTooLong, .used = 0, .stderr = 0 },
        .{ .steps = &.{ .{ .stream = .stderr, .len = max_stderr - 1 }, .{ .stream = .stderr, .len = 1 } }, .want = {}, .used = 0, .stderr = max_stderr },
        .{ .steps = &.{ .{ .stream = .stderr, .len = max_stderr }, .{ .stream = .stderr, .len = 1 } }, .want = error.HelperOutputTooLong, .used = 0, .stderr = max_stderr },
        .{ .steps = &.{ .{ .stream = .stderr, .len = max_stderr }, .{ .stream = .stdout, .len = 8 } }, .want = {}, .used = 8, .stderr = max_stderr },
    }) |row| {
        var output: [8]u8 = undefined;
        var source: [max_stderr]u8 = @splat('x');
        for (0..8) |at| source[at] = @intCast('a' + at);
        var tally: Tally = .{ .output = &output };
        const got = for (row.steps) |step| tally.take(step.stream, source[0..step.len]) catch |err| break err else {};
        if (row.want) |_| try got else |err| try std.testing.expectError(err, got);
        try std.testing.expectEqual(row.used, tally.used);
        try std.testing.expectEqual(row.stderr, tally.stderr);
        if (row.text.len != 0) try std.testing.expectEqualStrings(row.text, output[0..tally.used]);
    }
}

test "a read that would block or was interrupted retries, end of file closes its stream, any other failure fails, and bytes count" {
    const Errno = enum { SUCCESS, AGAIN, INTR, IO, BADF };
    const Row = struct { stream: Tally.Stream, result: isize, errno: Errno, want: error{ InputOutput, HelperOutputTooLong }!bool, used: usize = 0, stderr: usize = 0, closed: [2]bool = .{ false, false } };
    for ([_]Row{
        .{ .stream = .stdout, .result = -1, .errno = .AGAIN, .want = false },
        .{ .stream = .stderr, .result = -1, .errno = .INTR, .want = false },
        .{ .stream = .stdout, .result = -1, .errno = .IO, .want = error.InputOutput },
        .{ .stream = .stderr, .result = -1, .errno = .BADF, .want = error.InputOutput },
        .{ .stream = .stdout, .result = 0, .errno = .SUCCESS, .want = false, .closed = .{ true, false } },
        .{ .stream = .stderr, .result = 0, .errno = .SUCCESS, .want = false, .closed = .{ false, true } },
        .{ .stream = .stdout, .result = 3, .errno = .SUCCESS, .want = true, .used = 3 },
        .{ .stream = .stderr, .result = 4, .errno = .SUCCESS, .want = true, .stderr = 4 },
        .{ .stream = .stdout, .result = 9, .errno = .SUCCESS, .want = error.HelperOutputTooLong },
    }) |row| {
        var output: [8]u8 = undefined;
        var streams: Streams = .init(&output, false);
        const got = streams.read(row.stream, row.result, row.errno, "abcdefghi");
        if (row.want) |want| try std.testing.expectEqual(want, try got) else |err| try std.testing.expectError(err, got);
        try std.testing.expectEqual(row.used, streams.tally.used);
        try std.testing.expectEqual(row.stderr, streams.tally.stderr);
        try std.testing.expectEqual(row.closed[0], streams.ended(.stdout));
        try std.testing.expectEqual(row.closed[1], streams.ended(.stderr));
        try std.testing.expectEqual(!(row.closed[0] and row.closed[1]), streams.open());
    }
}

test "a capture stays open until both streams close, and a discarded stderr starts closed" {
    const Row = struct { discard_stderr: bool, closes: []const Tally.Stream, open: bool };
    for ([_]Row{
        .{ .discard_stderr = false, .closes = &.{}, .open = true },
        .{ .discard_stderr = false, .closes = &.{.stdout}, .open = true },
        .{ .discard_stderr = false, .closes = &.{.stderr}, .open = true },
        .{ .discard_stderr = false, .closes = &.{ .stdout, .stderr }, .open = false },
        .{ .discard_stderr = true, .closes = &.{}, .open = true },
        .{ .discard_stderr = true, .closes = &.{.stdout}, .open = false },
    }) |row| {
        var output: [1]u8 = undefined;
        var streams: Streams = .init(&output, row.discard_stderr);
        try std.testing.expectEqual(row.discard_stderr, streams.ended(.stderr));
        for (row.closes) |stream| try std.testing.expect(!try streams.read(stream, 0, .SUCCESS, ""));
        try std.testing.expectEqual(row.open, streams.open());
    }
}
