const std = @import("std");

const Self = @This();

drawn: u64 = 0,
due_at: ?u64 = null,
held_ms: ?*const u64 = null,

pub fn frameDrawn(self: *Self) void {
    self.drawn += 1;
}

pub fn count(self: *const Self) u64 {
    return self.drawn;
}

pub fn dueAt(self: *Self, at: ?u64) void {
    self.due_at = at;
}

pub fn due(self: *const Self, now_ms: u64) bool {
    return if (self.due_at) |at| now_ms >= at else false;
}

pub fn takeDue(self: *Self, now_ms: u64) bool {
    if (!self.due(now_ms)) return false;
    self.due_at = null;
    return true;
}

pub fn nowMs(self: *const Self, io: std.Io) u64 {
    if (self.held_ms) |held| return held.*;
    const now = std.Io.Clock.awake.now(io).nanoseconds;
    return @intCast(@divFloor(@max(now, 0), std.time.ns_per_ms));
}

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
