const std = @import("std");

pub const Schedule = struct {
    next: i64 = 0,
    failures: u32 = 0,
    last_activity: ?i64 = null,
    last_notice: ?struct { time: i64, denied: bool } = null,
    running_since: ?i64 = null,

    pub fn success(self: *Schedule, now: i64, changed: bool, running: bool, jitter: u32) bool {
        const recovered = self.last_notice != null;
        self.failures = 0;
        self.last_notice = null;
        if (changed or self.last_activity == null) self.last_activity = now;
        if (!running) self.running_since = null else if (self.running_since == null) {
            self.running_since = now;
        }
        const idle = now -| self.last_activity.?;
        const delay: i64 = if (self.running_since) |start|
            (if (now -| start < 60) @as(i64, 10) else 30)
        else if (idle >= 3600) 120 else if (idle >= 600) 60 else 30;
        self.next = now +| delay +| (jitter % @as(u32, @intCast(1 + @divTrunc(delay, 10))));
        return recovered;
    }

    pub fn fail(self: *Schedule, now: i64, reason: anyerror, retry_at: ?i64, jitter: u32) bool {
        self.failures +|= 1;
        const denied = reason == error.AuthenticationFailed or reason == error.AccessDenied;
        const minimum: i64 = if (denied) 300 else if (reason == error.RateLimited) 60 else 5;
        const exponent: u4 = @intCast(@min(6, self.failures - 1));
        const delay = @min(300, minimum << exponent);
        self.next = @max(now +| delay, retry_at orelse now) +| (jitter % 6);
        if (self.last_notice) |last| {
            if ((!denied or last.denied) and (self.failures % 10 != 0 or now -| last.time < 1800)) return false;
        } else if (!denied and self.failures < 3) return false;
        self.last_notice = .{ .time = now, .denied = denied };
        return true;
    }
};

test "GitHub polling reports persistent gaps and exactly one recovery without expiring" {
    var ci: Schedule = .{};
    var reviews: Schedule = .{};
    try std.testing.expect(!ci.fail(0, error.RateLimited, 100, 0));
    try std.testing.expectEqual(100, ci.next);
    try std.testing.expect(!ci.fail(100, error.RateLimited, null, 0));
    try std.testing.expect(ci.fail(220, error.RateLimited, null, 0));
    try std.testing.expectEqual(0, reviews.next);
    for (4..21) |attempt| {
        const report = ci.fail(ci.next, error.RateLimited, null, 0);
        try std.testing.expectEqual(attempt % 10 == 0, report);
    }
    try std.testing.expect(ci.success(ci.next, false, true, 0));
    try std.testing.expect(!ci.success(ci.next, false, true, 0));
    try std.testing.expect(reviews.fail(0, error.AccessDenied, null, 0));
}

test "GitHub polling slows for long running CI and idle targets" {
    var schedule: Schedule = .{};
    for ([_]struct { i64, bool, bool, i64 }{
        .{ 0, false, true, 10 },    .{ 50, false, true, 10 },     .{ 60, false, true, 30 },
        .{ 600, false, false, 60 }, .{ 3600, false, false, 120 }, .{ 3610, true, false, 30 },
    }) |case| {
        _ = schedule.success(case[0], case[1], case[2], 0);
        try std.testing.expectEqual(case[3], schedule.next - case[0]);
    }
}

test "GitHub polling reports loss of access after a transient notice" {
    for ([_]anyerror{ error.AuthenticationFailed, error.AccessDenied }) |denial| {
        var source: Schedule = .{};
        for (1..4) |i| try std.testing.expectEqual(i == 3, source.fail(source.next, error.HttpFailure, null, 0));
        try std.testing.expect(source.fail(source.next, denial, null, 0));
        try std.testing.expect(!source.fail(source.next, denial, null, 0));
        try std.testing.expect(source.success(source.next, false, false, 0));
        try std.testing.expect(!source.success(source.next, false, false, 0));
    }
}
