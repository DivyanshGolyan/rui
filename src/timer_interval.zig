const std = @import("std");

const Timestamp = std.Io.Clock.Timestamp;
const Duration = std.Io.Clock.Duration;

pub const Interval = struct {
    period: Duration,
    next_due: Timestamp,
    deadline: Timestamp,
    ordinal: u64 = 1,

    pub const Due = union(enum) { waiting, expired, tick: u64 };

    pub fn start(now: Timestamp, minutes: u16, budget_ms: u64) Interval {
        const period: Duration = .{ .clock = .awake, .raw = .fromSeconds(@as(i64, minutes) * std.time.s_per_min) };
        return .{
            .period = period,
            .next_due = now.addDuration(period),
            .deadline = now.addDuration(.{ .clock = .awake, .raw = .fromMilliseconds(@intCast(budget_ms)) }),
        };
    }

    pub fn due(self: *const Interval, now: Timestamp) bool {
        return self.next_due.compare(.lte, now) or self.deadline.compare(.lte, now);
    }

    pub fn advance(self: *Interval, now: Timestamp) Due {
        if (self.deadline.compare(.lte, now)) return .expired;
        if (self.next_due.compare(.gt, now)) return .waiting;
        const period_ns = self.period.raw.nanoseconds;
        const elapsed = self.next_due.durationTo(now).raw.nanoseconds;
        const skipped = @divFloor(elapsed, period_ns);
        const tick = self.ordinal + @as(u64, @intCast(skipped));
        self.ordinal = tick + 1;
        self.next_due = self.next_due.addDuration(.{ .clock = .awake, .raw = .fromNanoseconds((skipped + 1) * period_ns) });
        return .{ .tick = tick };
    }
};

test "recurring timer waits a full period, skips elapsed ticks, and expires before a coincident tick" {
    const start = std.Io.Timestamp.fromNanoseconds(0).withClock(.awake);
    const Clock = struct {
        fn at(minutes: i64, seconds: i64) Timestamp {
            return std.Io.Timestamp.fromNanoseconds((minutes * 60 + seconds) * std.time.ns_per_s).withClock(.awake);
        }
    };
    var interval: Interval = .start(start, 2, 10 * std.time.ms_per_min);
    try std.testing.expectEqual(.waiting, interval.advance(Clock.at(1, 59)));
    try std.testing.expectEqual(Interval.Due{ .tick = 1 }, interval.advance(Clock.at(2, 0)));
    try std.testing.expectEqual(Interval.Due{ .tick = 3 }, interval.advance(Clock.at(7, 0)));
    try std.testing.expectEqual(.waiting, interval.advance(Clock.at(7, 0)));
    try std.testing.expectEqual(Interval.Due{ .tick = 4 }, interval.advance(Clock.at(8, 0)));
    try std.testing.expectEqual(.expired, interval.advance(Clock.at(10, 0)));
}
