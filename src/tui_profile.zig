const std = @import("std");
const profile = @import("profile.zig");

const slow = 16 * std.time.ns_per_ms;

const terminal = @import("terminal.zig");
pub const Frame = terminal.OutputFrame;

threadlocal var waiting: Frame = .{};
threadlocal var rendering: Frame = .{};

pub fn reset() void {
    waiting = .{};
    rendering = .{};
}

pub fn finish(start: u64, stage: union(enum) { input: struct { redraw: bool }, paint }) void {
    if (start == 0) return;
    const elapsed = profile.begin() -| start;
    switch (stage) {
        .input => |input| {
            if (input.redraw or elapsed >= slow) profile.span(start, .input_route, 0, elapsed);
            if (input.redraw and waiting.input == 0) waiting.input = start;
        },
        .paint => if (waiting.pending() or elapsed >= slow) profile.span(start, .paint, 0, elapsed),
    }
}

pub fn switched(interval: @import("chat_open.zig").Handoff.Interval, outcome: enum { published, cancelled }) void {
    profile.end(interval.started_ns, switch (outcome) {
        .published => if (interval.input_rejected) .switch_published_input_rejected else .switch_published,
        .cancelled => if (interval.input_rejected) .switch_cancelled_input_rejected else .switch_cancelled,
    }, 0);
}

pub fn skills(start: u64) void {
    if (waiting.skills == 0) waiting.skills = start;
}

pub fn render(event: @import("vaxis").Vaxis.RenderEvent) void {
    switch (event) {
        .begin => {
            rendering = waiting;
            waiting = .{};
        },
        .end => rendering = .{},
    }
}

pub fn take() Frame {
    const frame = rendering;
    rendering = .{};
    return frame;
}

pub fn wrote(start: u64, frame: Frame) void {
    if (start == 0) return;
    const now = profile.begin();
    if (frame.pending() or now -| start >= slow) profile.span(start, .write, 0, now -| start);
    if (frame.input != 0) profile.span(frame.input, .input_to_write, 0, now -| frame.input);
    if (frame.skills != 0) profile.span(frame.skills, .skills_to_write, 0, now -| frame.skills);
}

test "TUI profile follows a coalesced frame past earlier queued output and ignores idle frames" {
    profile.testStart();
    defer profile.testStop();
    reset();
    defer reset();
    finish(std.math.maxInt(u64), .paint);
    wrote(std.math.maxInt(u64), take());
    try std.testing.expectEqual(0, profile.testCount(.paint));
    try std.testing.expectEqual(0, profile.testCount(.write));
    const first = profile.begin();
    finish(first, .{ .input = .{ .redraw = true } });
    finish(profile.begin(), .{ .input = .{ .redraw = true } });
    skills(profile.begin());
    try std.testing.expect(!take().pending());
    finish(profile.begin(), .paint);
    var queue: terminal.ImageTransfer = .{};
    queue.queued(12);
    render(.begin);
    try std.testing.expect(queue.track(take()));
    try std.testing.expect(!take().pending());
    render(.end);
    try std.testing.expect(!queue.sent(12).pending());
    const frame = queue.sent(1);
    try std.testing.expectEqual(first, frame.input);
    wrote(profile.begin(), frame);
    try std.testing.expect(!queue.sent(5).pending());
    try std.testing.expectEqual(2, profile.testCount(.input_route));
    try std.testing.expectEqual(1, profile.testCount(.paint));
    try std.testing.expectEqual(1, profile.testCount(.write));
    try std.testing.expectEqual(1, profile.testCount(.input_to_write));
    try std.testing.expectEqual(1, profile.testCount(.skills_to_write));
}
