const std = @import("std");
const usage_fetch = @import("usage_fetch.zig");
const Self = @This();

last_ask: std.atomic.Value(u64) = .init(0),
pending: std.atomic.Value(bool) = .init(false),

fn lastAsk(stored: u64) ?u64 {
    return if (stored == 0) null else stored - 1;
}

fn stamped(second: u64) u64 {
    return second +| 1;
}

pub fn ask(self: *Self, now: u64) bool {
    const stored = self.last_ask.load(.acquire);
    if (!usage_fetch.askDue(lastAsk(stored), now)) return false;
    if (self.last_ask.cmpxchgStrong(stored, stamped(now), .acq_rel, .acquire) != null) return false;
    self.pending.store(true, .release);
    return true;
}

pub fn take(self: *Self) bool {
    return self.pending.swap(false, .acq_rel);
}

test "USG-7 a new ask is taken once, and asks within the minute add none" {
    var asks: Self = .{};
    try std.testing.expect(!asks.take());
    try std.testing.expect(asks.ask(1000));
    try std.testing.expect(!asks.ask(1059));
    try std.testing.expect(asks.take());
    try std.testing.expect(!asks.take());
    try std.testing.expect(asks.ask(1060));
    try std.testing.expect(asks.take());
    var zero: Self = .{};
    try std.testing.expect(zero.ask(0));
    try std.testing.expect(!zero.ask(0));
}
