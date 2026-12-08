//! The overview's frame clock: how many frames the root has drawn, when the next animation frame
//! is due, and the clock a test may hold still. Host-only: each client keeps its own.
const std = @import("std");

const Self = @This();

drawn: u64 = 0,
due_at: ?u64 = null,
held_ms: ?*const u64 = null,

pub fn frameDrawn(self: *Self) void {
    self.drawn += 1;
}

/// Frames drawn so far; a chat retired now is freed once a later frame is drawn.
pub fn count(self: *const Self) u64 {
    return self.drawn;
}

/// When the drawn rows next change on their own, as the last frame found; null when they do not.
pub fn dueAt(self: *Self, at: ?u64) void {
    self.due_at = at;
}

pub fn due(self: *const Self, awake_ms: u64) bool {
    return if (self.due_at) |at| awake_ms >= at else false;
}

/// The awake clock in milliseconds, or the one a test holds.
pub fn nowMs(self: *const Self, io: std.Io) u64 {
    if (self.held_ms) |held| return held.*;
    const now = std.Io.Clock.awake.now(io).nanoseconds;
    return @intCast(@divFloor(@max(now, 0), std.time.ns_per_ms));
}

/// Tests hold the clock at `time`, which they advance themselves.
pub fn hold(self: *Self, time: *const u64) void {
    self.held_ms = time;
}

test "a frame is due once the clock reaches the time the last frame asked for" {
    var frames: Self = .{};
    try std.testing.expect(!frames.due(0));
    frames.dueAt(100);
    try std.testing.expect(!frames.due(99) and frames.due(100));
    var time: u64 = 42;
    frames.hold(&time);
    try std.testing.expectEqual(@as(u64, 42), frames.nowMs(std.testing.io));
    frames.frameDrawn();
    try std.testing.expectEqual(@as(u64, 1), frames.count());
}
