//! The rules of running a helper process to its end: when the caller gives up on it, and how much
//! output each of its streams may add.
const std = @import("std");

/// stderr is drained so a chatty helper cannot block on a full pipe, but only this much of it.
pub const max_stderr = 64 * 1024;

/// Why the caller stops waiting for a helper: cancellation wins over an expired deadline.
pub fn stop(cancelled: bool, now_ns: i96, deadline_ns: i96) error{ Cancelled, Timeout }!void {
    if (cancelled) return error.Cancelled;
    if (now_ns >= deadline_ns) return error.Timeout;
}

/// What a helper has written: stdout fills the caller's buffer, stderr is counted and dropped.
pub const Tally = struct {
    output: []u8,
    used: usize = 0,
    stderr: usize = 0,

    pub const Stream = enum(u1) { stdout, stderr };

    /// Takes `bytes` read from `stream`, or refuses when they would pass that stream's bound.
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
