const std = @import("std");
const usage_fetch = @import("usage_fetch.zig");
const Self = @This();

asked_after: std.atomic.Value(u64) = .init(0),
pending: std.atomic.Value(bool) = .init(false),

pub fn ask(self: *Self, now: u64) bool {
    const stored = self.asked_after.load(.acquire);
    if (!usage_fetch.askDue(if (stored == 0) null else stored - 1, now)) return false;
    if (self.asked_after.cmpxchgStrong(stored, now +| 1, .acq_rel, .acquire) != null) return false;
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
