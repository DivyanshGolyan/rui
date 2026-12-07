//! When a test run's TUI has settled: every key the test sent before a fence has been handled, no
//! background read it started is still running, and a whole tick since the last frame changed
//! nothing. Tests wait for this instead of guessing from a label on screen.
const std = @import("std");

/// A fence is a key the terminal can't produce: `CSI <fence_base + n> u`, a plane-15 private-use codepoint.
pub const fence_base: u21 = 0xF0000;
pub const fence_limit: u21 = 0xFFFFD;

/// Written to the terminal after the frame that settled fence `n`.
pub const report_prefix = "\x1b]7777;rui-settled;";
pub const report_suffix = "\x1b\\";

fn fenceOf(codepoint: u21) ?u16 {
    if (codepoint < fence_base or codepoint > fence_limit) return null;
    return @intCast(codepoint - fence_base);
}

pub const Tick = struct {
    /// The last frame drawn shows everything that happened before this tick.
    drawn: bool,
    /// This tick asked for a frame or issued a command.
    changed: bool,
    /// Background reads started and not yet taken back.
    running: u32,
};

pub const State = struct {
    fence: ?u16 = null,
    reported: ?u16 = null,

    /// Records a fence key and reports whether the key was one, so the caller consumes it.
    pub fn take(self: *State, codepoint: u21) bool {
        self.fence = fenceOf(codepoint) orelse return false;
        return true;
    }

    /// The fence to report after this tick, once per fence.
    pub fn step(self: *State, tick: Tick) ?u16 {
        if (!tick.drawn or tick.changed or tick.running != 0) return null;
        const fence = self.fence orelse return null;
        if (self.reported == fence) return null;
        self.reported = fence;
        return fence;
    }
};

test "a fence is reported once, only after a drawn tick that changed nothing with no reads running" {
    const Case = struct { tick: Tick, reports: ?u16 };
    const quiet: Tick = .{ .drawn = true, .changed = false, .running = 0 };
    var state: State = .{};
    try std.testing.expectEqual(@as(?u16, null), state.step(quiet));
    try std.testing.expect(!state.take('a'));
    try std.testing.expect(state.take(fence_base + 4));
    const cases = [_]Case{
        .{ .tick = .{ .drawn = false, .changed = false, .running = 0 }, .reports = null },
        .{ .tick = .{ .drawn = true, .changed = true, .running = 0 }, .reports = null },
        .{ .tick = .{ .drawn = true, .changed = false, .running = 1 }, .reports = null },
        .{ .tick = quiet, .reports = 4 },
        .{ .tick = quiet, .reports = null },
    };
    for (cases) |case| try std.testing.expectEqual(case.reports, state.step(case.tick));
    try std.testing.expect(state.take(fence_base + 5));
    try std.testing.expectEqual(@as(?u16, 5), state.step(quiet));
}

test "only plane-15 private-use keys are fences" {
    try std.testing.expectEqual(@as(?u16, null), fenceOf('a'));
    try std.testing.expectEqual(@as(?u16, null), fenceOf(fence_base - 1));
    try std.testing.expectEqual(@as(?u16, 0), fenceOf(fence_base));
    try std.testing.expectEqual(@as(?u16, 0xFFFD), fenceOf(fence_limit));
    try std.testing.expectEqual(@as(?u16, null), fenceOf(fence_limit + 1));
}
