const std = @import("std");

const Self = @This();

pub const Gate = enum(u8) { cancellable, cancelled, publishing };

gate: std.atomic.Value(Gate) = .init(.cancellable),
shown_pending: bool = false,

pub fn arm(self: *Self) void {
    self.shown_pending = false;
    self.gate.store(.cancellable, .release);
}

pub fn cancel(self: *Self) void {
    _ = self.gate.cmpxchgStrong(.cancellable, .cancelled, .acq_rel, .acquire);
}

pub fn cancelled(self: *const Self) bool {
    return self.gate.load(.acquire) == .cancelled;
}

pub fn publish(self: *Self) bool {
    return self.gate.cmpxchgStrong(.cancellable, .publishing, .acq_rel, .acquire) == null;
}

pub fn publishing(self: *const Self) bool {
    return self.gate.load(.acquire) == .publishing;
}

pub fn shown(self: *Self) void {
    self.shown_pending = true;
}

pub fn takeShown(self: *Self) bool {
    defer self.shown_pending = false;
    return self.shown_pending;
}

test "a cancel stops an attempt until it publishes, and a shown update is taken once" {
    var handoff: Self = .{};
    handoff.cancel();
    try std.testing.expect(handoff.cancelled() and !handoff.publish());
    handoff.arm();
    try std.testing.expect(handoff.publish() and handoff.publishing());
    handoff.cancel();
    try std.testing.expect(!handoff.cancelled() and handoff.publishing());
    handoff.shown();
    try std.testing.expect(handoff.takeShown());
    try std.testing.expect(!handoff.takeShown());
}
