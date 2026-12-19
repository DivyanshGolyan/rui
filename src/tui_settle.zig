const std = @import("std");

/// Terminals: no key produces `CSI u` with a plane-15 private-use codepoint.
pub const fence_base: u21 = 0xF0000;
pub const fence_limit: u21 = 0xFFFFD;
pub const probe: u21 = 0x100000;

pub const report_prefix = "\x1b]7777;rui-settled;";
pub const held_prefix = "\x1b]7777;rui-held;";
pub const report_suffix = "\x1b\\";

fn fenceOf(codepoint: u21) ?u16 {
    if (codepoint < fence_base or codepoint > fence_limit) return null;
    return @intCast(codepoint - fence_base);
}

pub const Tick = struct {
    drawn: bool,
    changed: bool,
    running: u32,
};

pub const Held = enum { idle, undrawn, changed, running };

pub const Taken = enum { other, fence, probe };

pub const Explanation = struct {
    fence: ?u16,
    reported: ?u16,
    held: Held,
    running: u32,
};

pub const State = struct {
    fence: ?u16 = null,
    reported: ?u16 = null,
    held: Held = .idle,
    running: u32 = 0,

    pub fn take(self: *State, codepoint: u21) Taken {
        if (codepoint == probe) return .probe;
        self.fence = fenceOf(codepoint) orelse return .other;
        return .fence;
    }

    pub fn step(self: *State, tick: Tick) ?u16 {
        self.running = tick.running;
        const fence = self.fence orelse {
            self.held = .idle;
            return null;
        };
        if (self.reported == fence) {
            self.held = .idle;
            return null;
        }
        if (!tick.drawn) {
            self.held = .undrawn;
            return null;
        }
        if (tick.changed) {
            self.held = .changed;
            return null;
        }
        if (tick.running != 0) {
            self.held = .running;
            return null;
        }
        self.held = .idle;
        self.reported = fence;
        return fence;
    }

    pub fn explanation(self: *const State) Explanation {
        return .{ .fence = self.fence, .reported = self.reported, .held = self.held, .running = self.running };
    }
};

test "a fence is reported once, only after a drawn tick that changed nothing with no reads running" {
    const Case = struct { tick: Tick, reports: ?u16 };
    const quiet: Tick = .{ .drawn = true, .changed = false, .running = 0 };
    var state: State = .{};
    try std.testing.expectEqual(@as(?u16, null), state.step(quiet));
    try std.testing.expectEqual(Taken.other, state.take('a'));
    try std.testing.expectEqual(Taken.fence, state.take(fence_base + 4));
    const cases = [_]Case{
        .{ .tick = .{ .drawn = false, .changed = false, .running = 0 }, .reports = null },
        .{ .tick = .{ .drawn = true, .changed = true, .running = 0 }, .reports = null },
        .{ .tick = .{ .drawn = true, .changed = false, .running = 1 }, .reports = null },
        .{ .tick = quiet, .reports = 4 },
        .{ .tick = quiet, .reports = null },
    };
    for (cases) |case| try std.testing.expectEqual(case.reports, state.step(case.tick));
    try std.testing.expectEqual(Taken.fence, state.take(fence_base + 5));
    try std.testing.expectEqual(@as(?u16, 5), state.step(quiet));
}

test "a withheld fence explains which condition holds it until it reports" {
    const Case = struct { tick: Tick, held: Held, running: u32 };
    var state: State = .{};
    try std.testing.expectEqual(Held.idle, state.explanation().held);
    try std.testing.expectEqual(Taken.fence, state.take(fence_base + 4));
    const cases = [_]Case{
        .{ .tick = .{ .drawn = false, .changed = true, .running = 2 }, .held = .undrawn, .running = 2 },
        .{ .tick = .{ .drawn = true, .changed = true, .running = 2 }, .held = .changed, .running = 2 },
        .{ .tick = .{ .drawn = true, .changed = false, .running = 1 }, .held = .running, .running = 1 },
    };
    for (cases) |case| {
        try std.testing.expectEqual(@as(?u16, null), state.step(case.tick));
        const explained = state.explanation();
        try std.testing.expectEqual(@as(?u16, 4), explained.fence);
        try std.testing.expectEqual(@as(?u16, null), explained.reported);
        try std.testing.expectEqual(case.held, explained.held);
        try std.testing.expectEqual(case.running, explained.running);
    }
    try std.testing.expectEqual(@as(?u16, 4), state.step(.{ .drawn = true, .changed = false, .running = 0 }));
    try std.testing.expectEqual(Held.idle, state.explanation().held);
    try std.testing.expectEqual(@as(?u16, 4), state.explanation().reported);
}

test "the probe key explains the state and is not a fence" {
    var state: State = .{};
    try std.testing.expectEqual(Taken.probe, state.take(probe));
    try std.testing.expectEqual(@as(?u16, null), state.explanation().fence);
    try std.testing.expectEqual(Taken.fence, state.take(fence_base + 4));
    _ = state.step(.{ .drawn = false, .changed = false, .running = 0 });
    try std.testing.expectEqual(Taken.probe, state.take(probe));
    const explained = state.explanation();
    try std.testing.expectEqual(@as(?u16, 4), explained.fence);
    try std.testing.expectEqual(Held.undrawn, explained.held);
    try std.testing.expectEqual(@as(?u16, null), fenceOf(probe));
}

test "only plane-15 private-use keys are fences" {
    try std.testing.expectEqual(@as(?u16, null), fenceOf('a'));
    try std.testing.expectEqual(@as(?u16, null), fenceOf(fence_base - 1));
    try std.testing.expectEqual(@as(?u16, 0), fenceOf(fence_base));
    try std.testing.expectEqual(@as(?u16, 0xFFFD), fenceOf(fence_limit));
    try std.testing.expectEqual(@as(?u16, null), fenceOf(fence_limit + 1));
}
