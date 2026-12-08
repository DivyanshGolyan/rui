//! What the sign-in worker thread and the screen share while an attempt runs: the gate that decides whether a
//! cancel still stops the attempt or its result is already being published, and whether the worker has shown
//! something new (a code, a link) the screen has not drawn yet. Runtime, like a task's stop handle.
const std = @import("std");

const Self = @This();

pub const Gate = enum(u8) { cancellable, cancelled, publishing };

gate: std.atomic.Value(Gate) = .init(.cancellable),
/// Written and taken under the screen's exchange lock.
shown_pending: bool = false,

/// Readies the hand-off for a new attempt: cancellable, nothing shown.
pub fn arm(self: *Self) void {
    self.shown_pending = false;
    self.gate.store(.cancellable, .release);
}

/// Asks the attempt to stop, unless its result is already being published.
pub fn cancel(self: *Self) void {
    _ = self.gate.cmpxchgStrong(.cancellable, .cancelled, .acq_rel, .acquire);
}

pub fn cancelled(self: *const Self) bool {
    return self.gate.load(.acquire) == .cancelled;
}

/// The worker claims the right to publish its result; false once the person cancelled.
pub fn publish(self: *Self) bool {
    return self.gate.cmpxchgStrong(.cancellable, .publishing, .acq_rel, .acquire) == null;
}

pub fn publishing(self: *const Self) bool {
    return self.gate.load(.acquire) == .publishing;
}

/// The worker showed something new; call under the exchange lock.
pub fn shown(self: *Self) void {
    self.shown_pending = true;
}

/// Whether the worker showed something since the last take; call under the exchange lock.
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
