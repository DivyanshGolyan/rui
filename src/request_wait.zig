const std = @import("std");
const poll_timeout = @import("poll_timeout.zig");

pub const Disposition = enum { done, later, absent };

pub const default_timeout_seconds: u32 = 300;
pub const max_timeout_seconds: u32 = 86_400;

const first_poll_ms: u32 = 250;
const max_poll_ms: u32 = 2_000;

pub fn pollDelayMs(polls: u32) u32 {
    return @min(max_poll_ms, first_poll_ms << @intCast(@min(polls, 3)));
}

pub const DirectReads = struct {
    at: ?u64 = 0,
    polls: u32 = 0,

    pub fn due(self: *DirectReads, now_ms: u64, link_reads: bool) bool {
        if (link_reads) {
            self.* = .{ .at = null };
            return false;
        }
        const at = self.at orelse blk: {
            self.at = now_ms + pollDelayMs(self.polls);
            break :blk self.at.?;
        };
        return now_ms >= at;
    }

    pub fn read(self: *DirectReads, now_ms: u64) void {
        self.at = now_ms + pollDelayMs(self.polls);
        self.polls +|= 1;
    }

    pub fn dueAt(self: *const DirectReads) ?u64 {
        return self.at;
    }
};

pub fn timeoutAccepted(seconds: u32) bool {
    return seconds != 0 and seconds <= max_timeout_seconds;
}

pub const Step = enum { settle, give_up, follow, read, poll };

pub const Waiting = struct {
    settled: bool = false,
    over: bool = false,
    following: bool = false,
    session_known: bool = false,
    link_reads: bool = false,
};

pub fn step(waiting: Waiting, direct: *DirectReads, now_ms: u64) Step {
    if (waiting.settled) return .settle;
    if (waiting.over) return .give_up;
    if (!waiting.following and waiting.session_known) return .follow;
    if (direct.due(now_ms, waiting.following and waiting.link_reads)) return .read;
    return .poll;
}

pub const max_poll_wait_ms: u31 = 100;

pub fn pollWaitMs(now_ns: i128, until_ns: i128, link_due_ms: ?u64, direct_due_ms: ?u64) u32 {
    const ns_per_ms: i128 = 1_000_000;
    var until = until_ns;
    if (link_due_ms) |ms| until = @min(until, @as(i128, ms) * ns_per_ms);
    if (direct_due_ms) |ms| until = @min(until, @as(i128, ms) * ns_per_ms);
    return @intCast(poll_timeout.milliseconds(until, now_ns, max_poll_wait_ms) orelse 0);
}

pub const Woken = enum { read_line, tick, idle };

pub const Wake = struct {
    readable: bool,
    line_open: bool,
    link_due_ms: ?u64,
    now_ms: u64,
};

pub fn woken(wake: Wake) Woken {
    if (wake.readable and wake.line_open) return .read_line;
    const due = wake.link_due_ms orelse return .idle;
    return if (wake.now_ms >= due) .tick else .idle;
}

pub fn disposition(observation: anytype) ?Disposition {
    if (observation.status == .absent) return .absent;
    if (observation.status == .rejected or observation.kind != .message) return .done;
    const state = observation.state orelse return null;
    return switch (state) {
        .queued, .processing => null,
        .waiting_for_permission, .completed, .failed, .cancelled, .rejected => .done,
    };
}

test "request wait schedule doubles from 250 ms and caps at two seconds" {
    for ([_]u32{ 250, 500, 1_000, 2_000, 2_000, 2_000 }, 0..) |expected, polls| {
        try std.testing.expectEqual(expected, pollDelayMs(@intCast(polls)));
    }
    try std.testing.expectEqual(max_poll_ms, pollDelayMs(std.math.maxInt(u32)));
}

test "request wait disposition covers every Message state and observation status" {
    const State = enum { queued, processing, waiting_for_permission, completed, failed, cancelled, rejected };
    const Facts = struct {
        status: enum { absent, accepted, rejected } = .accepted,
        kind: ?enum { message, configure, stop, decision, interrupt } = .message,
        state: ?State = null,
    };
    for ([_]struct { state: State, expected: ?Disposition }{
        .{ .state = .queued, .expected = null },
        .{ .state = .processing, .expected = null },
        .{ .state = .waiting_for_permission, .expected = .done },
        .{ .state = .completed, .expected = .done },
        .{ .state = .failed, .expected = .done },
        .{ .state = .cancelled, .expected = .done },
        .{ .state = .rejected, .expected = .done },
    }) |case| try std.testing.expectEqual(case.expected, disposition(Facts{ .state = case.state }));
    try std.testing.expectEqual(@as(?Disposition, null), disposition(Facts{}));
    try std.testing.expectEqual(@as(?Disposition, .absent), disposition(Facts{ .status = .absent, .kind = null }));
    try std.testing.expectEqual(@as(?Disposition, .done), disposition(Facts{ .status = .rejected, .kind = null }));
    for ([_]@FieldType(Facts, "kind"){ .configure, .stop, .decision, .interrupt }) |kind| {
        try std.testing.expectEqual(@as(?Disposition, .done), disposition(Facts{ .kind = kind }));
    }
}

test "request wait timeout policy is five minutes bounded to one day" {
    try std.testing.expectEqual(@as(u32, 300), default_timeout_seconds);
    try std.testing.expectEqual(@as(u32, 86400), max_timeout_seconds);
    for ([_]struct { seconds: u32, want: bool }{
        .{ .seconds = 0, .want = false },
        .{ .seconds = 1, .want = true },
        .{ .seconds = default_timeout_seconds, .want = true },
        .{ .seconds = max_timeout_seconds, .want = true },
        .{ .seconds = max_timeout_seconds + 1, .want = false },
        .{ .seconds = std.math.maxInt(u32), .want = false },
    }) |row| try std.testing.expectEqual(row.want, timeoutAccepted(row.seconds));
}

test "a waiter returns its result, then gives up when over, then follows a newly known Session once, then reads directly when due, else waits" {
    const Row = struct { waiting: Waiting, want: Step };
    for ([_]Row{
        .{ .waiting = .{ .settled = true, .over = true, .session_known = true }, .want = .settle },
        .{ .waiting = .{ .settled = true }, .want = .settle },
        .{ .waiting = .{ .over = true, .session_known = true }, .want = .give_up },
        .{ .waiting = .{ .over = true, .following = true, .link_reads = true }, .want = .give_up },
        .{ .waiting = .{ .session_known = true }, .want = .follow },
        .{ .waiting = .{ .session_known = true, .link_reads = true }, .want = .follow },
        .{ .waiting = .{}, .want = .read },
        .{ .waiting = .{ .link_reads = true }, .want = .read },
        .{ .waiting = .{ .following = true, .session_known = true }, .want = .read },
        .{ .waiting = .{ .following = true, .session_known = true, .link_reads = true }, .want = .poll },
    }) |row| {
        var direct: DirectReads = .{};
        try std.testing.expectEqual(row.want, step(row.waiting, &direct, 0));
    }
    var direct: DirectReads = .{};
    direct.read(0);
    try std.testing.expectEqual(Step.poll, step(.{}, &direct, first_poll_ms - 1));
    try std.testing.expectEqual(Step.read, step(.{}, &direct, first_poll_ms));
    try std.testing.expectEqual(Step.settle, step(.{ .settled = true }, &direct, first_poll_ms));
    try std.testing.expectEqual(@as(?u64, first_poll_ms), direct.dueAt());
}

test "a waiter polls for at most 100 ms, never past its deadline, the link's next due time or its next direct read" {
    const ms: i128 = 1_000_000;
    const Row = struct { at: i128 = 0, until: i128, link: ?u64 = null, direct: ?u64 = null, want: u32 };
    for ([_]Row{
        .{ .until = 10 * 1000 * ms, .want = 100 },
        .{ .until = 40 * ms, .want = 40 },
        .{ .until = 40 * ms + 1, .want = 41 },
        .{ .until = 0, .want = 0 },
        .{ .at = 5 * ms, .until = 0, .want = 0 },
        .{ .until = 10 * 1000 * ms, .link = 30, .want = 30 },
        .{ .until = 10 * 1000 * ms, .direct = 20, .want = 20 },
        .{ .until = 10 * 1000 * ms, .link = 30, .direct = 20, .want = 20 },
        .{ .until = 10 * ms, .link = 30, .direct = 20, .want = 10 },
        .{ .at = 25 * ms, .until = 10 * 1000 * ms, .link = 30, .want = 5 },
        .{ .at = 50 * ms, .until = 10 * 1000 * ms, .link = 30, .want = 0 },
    }) |row| try std.testing.expectEqual(row.want, pollWaitMs(row.at, row.until, row.link, row.direct));
}

test "a woken waiter reads a readable open line first, else ticks the link once it is due" {
    const Row = struct { readable: bool = false, line_open: bool = false, link_due_ms: ?u64 = null, now_ms: u64 = 50, want: Woken };
    for ([_]Row{
        .{ .readable = true, .line_open = true, .link_due_ms = 10, .want = .read_line },
        .{ .readable = true, .line_open = true, .want = .read_line },
        .{ .readable = true, .want = .idle },
        .{ .readable = true, .link_due_ms = 50, .want = .tick },
        .{ .line_open = true, .link_due_ms = 49, .want = .tick },
        .{ .line_open = true, .link_due_ms = 51, .want = .idle },
        .{ .link_due_ms = 50, .want = .tick },
        .{ .want = .idle },
    }) |row| try std.testing.expectEqual(row.want, woken(.{ .readable = row.readable, .line_open = row.line_open, .link_due_ms = row.link_due_ms, .now_ms = row.now_ms }));
}

test "direct reads run before the Session is known, back off on the command schedule, and stop while the link reads" {
    var reads: DirectReads = .{};
    try std.testing.expect(reads.due(0, false));
    var now: u64 = 0;
    for ([_]u64{ 250, 500, 1_000, 2_000, 2_000 }) |gap| {
        reads.read(now);
        try std.testing.expect(!reads.due(now + gap - 1, false));
        try std.testing.expect(reads.due(now + gap, false));
        now += gap;
    }
    try std.testing.expect(!reads.due(now, true));
    try std.testing.expect(!reads.due(now + 3_600_000, true));
    try std.testing.expectEqual(@as(?u64, null), reads.dueAt());
    now += 3_600_000;
    try std.testing.expect(!reads.due(now, false));
    try std.testing.expect(!reads.due(now + 249, false));
    try std.testing.expect(reads.due(now + 250, false));
    reads.read(now + 250);
    try std.testing.expect(reads.due(now + 750, false));
}
