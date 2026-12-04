const std = @import("std");

const ns_per_ms = 1_000_000;
const ns_per_min = 60_000 * ns_per_ms;

pub const Interval = struct {
    period_ns: i96,
    next_due_ns: i96,
    deadline_ns: i96,
    ordinal: u64 = 1,

    pub const Due = union(enum) { waiting, expired, tick: u64 };

    pub fn start(now_ns: i96, minutes: u16, budget_ms: u64) Interval {
        const period_ns = @as(i96, minutes) * ns_per_min;
        return .{
            .period_ns = period_ns,
            .next_due_ns = now_ns + period_ns,
            .deadline_ns = now_ns + @as(i96, budget_ms) * ns_per_ms,
        };
    }

    pub fn due(self: *const Interval, now_ns: i96) bool {
        return now_ns >= @min(self.next_due_ns, self.deadline_ns);
    }

    pub fn advance(self: *Interval, now_ns: i96) Due {
        if (now_ns >= self.deadline_ns) return .expired;
        if (now_ns < self.next_due_ns) return .waiting;
        const skipped = @divFloor(now_ns - self.next_due_ns, self.period_ns);
        const tick = self.ordinal + @as(u64, @intCast(skipped));
        self.ordinal = tick + 1;
        self.next_due_ns += (skipped + 1) * self.period_ns;
        return .{ .tick = tick };
    }
};

test "recurring timer waits a full period, skips elapsed ticks, and expires before a coincident tick" {
    const start_ns = 37;
    var interval: Interval = .start(start_ns, 2, 600_000);
    const first_due_ns = start_ns + 2 * ns_per_min;
    try std.testing.expect(!interval.due(first_due_ns - 1));
    try std.testing.expectEqual(.waiting, interval.advance(first_due_ns - 1));
    try std.testing.expect(interval.due(first_due_ns));
    try std.testing.expectEqual(Interval.Due{ .tick = 1 }, interval.advance(first_due_ns));
    try std.testing.expectEqual(Interval.Due{ .tick = 3 }, interval.advance(start_ns + 7 * ns_per_min));
    try std.testing.expectEqual(.waiting, interval.advance(start_ns + 7 * ns_per_min));
    try std.testing.expectEqual(Interval.Due{ .tick = 4 }, interval.advance(start_ns + 8 * ns_per_min));
    try std.testing.expectEqual(.expired, interval.advance(start_ns + 10 * ns_per_min));
}
