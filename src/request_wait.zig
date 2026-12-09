const std = @import("std");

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
