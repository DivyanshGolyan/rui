const std = @import("std");
const profile = @import("profile.zig");

const slow = 16 * std.time.ns_per_ms;

pub const Frame = struct {
    input: u64 = 0,
    skills: u64 = 0,

    fn pending(self: Frame) bool {
        return self.input != 0 or self.skills != 0;
    }
};

threadlocal var waiting: Frame = .{};
threadlocal var painted: Frame = .{};

pub fn reset() void {
    waiting = .{};
    painted = .{};
}

pub fn routed(start: u64, redraw: bool) void {
    if (start == 0) return;
    const elapsed = profile.begin() -| start;
    if (redraw or elapsed >= slow) profile.span(start, .input_route, 0, elapsed);
    if (redraw and waiting.input == 0) waiting.input = start;
}

pub fn skills(start: u64) void {
    if (waiting.skills == 0) waiting.skills = start;
}

pub fn drew(start: u64) void {
    painted = waiting;
    waiting = .{};
    if (start == 0) return;
    const elapsed = profile.begin() -| start;
    if (painted.pending() or elapsed >= slow) profile.span(start, .paint, 0, elapsed);
}

pub fn take() Frame {
    const frame = painted;
    painted = .{};
    return frame;
}

pub fn wrote(start: u64, frame: Frame) void {
    if (start == 0) return;
    const now = profile.begin();
    if (frame.pending() or now -| start >= slow) profile.span(start, .write, 0, now -| start);
    if (frame.input != 0) profile.span(frame.input, .input_to_write, 0, now -| frame.input);
    if (frame.skills != 0) profile.span(frame.skills, .skills_to_write, 0, now -| frame.skills);
}

pub const Queued = struct {
    after: u64 = 0,
    frame: Frame = .{},

    pub fn submit(self: *Queued, submitted: u64, frame: Frame) void {
        if (self.frame.pending()) return profile.drop(1);
        self.* = .{ .after = submitted, .frame = frame };
    }

    pub fn sent(self: *Queued, written: u64) Frame {
        if (written <= self.after) return .{};
        const frame = self.frame;
        self.* = .{};
        return frame;
    }
};

test "TUI profile follows a coalesced frame past earlier queued output and ignores idle frames" {
    profile.testStart();
    defer profile.testStop();
    reset();
    defer reset();
    drew(std.math.maxInt(u64));
    wrote(std.math.maxInt(u64), take());
    try std.testing.expectEqual(0, profile.testCount(.paint));
    try std.testing.expectEqual(0, profile.testCount(.write));
    const first = profile.begin();
    routed(first, true);
    routed(profile.begin(), true);
    skills(profile.begin());
    try std.testing.expect(!take().pending());
    drew(profile.begin());
    var queue: Queued = .{};
    queue.submit(12, take());
    try std.testing.expect(!take().pending());
    try std.testing.expect(!queue.sent(12).pending());
    const frame = queue.sent(13);
    try std.testing.expectEqual(first, frame.input);
    wrote(profile.begin(), frame);
    try std.testing.expect(!queue.sent(18).pending());
    try std.testing.expectEqual(2, profile.testCount(.input_route));
    try std.testing.expectEqual(1, profile.testCount(.paint));
    try std.testing.expectEqual(1, profile.testCount(.write));
    try std.testing.expectEqual(1, profile.testCount(.input_to_write));
    try std.testing.expectEqual(1, profile.testCount(.skills_to_write));
}
