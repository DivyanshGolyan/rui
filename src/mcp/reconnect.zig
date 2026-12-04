const std = @import("std");
const retry = @import("relist.zig");

const stable_ms = 60_000;

pub const Slot = struct {
    phase: union(enum) {
        waiting: u64,
        probing,
        ready: u64,
        retiring: u64,
    } = .{ .waiting = 0 },
    failures: u32 = 0,

    pub const Event = union(enum) {
        idle,
        started,
        launch_failed,
        probing,
        ready,
        closed: struct { reaped: bool, drained: bool },
    };

    pub const Effect = enum { none, launch, publish_ready, diagnose, release, diagnose_and_release };

    pub fn apply(self: *Slot, event: Event, now_ms: u64, seed: u64) Effect {
        switch (event) {
            .idle => {
                std.debug.assert(self.phase == .waiting);
                return if (now_ms >= self.phase.waiting) .launch else .none;
            },
            .started => {
                std.debug.assert(self.phase == .waiting);
                self.phase = .probing;
            },
            .launch_failed => {
                std.debug.assert(self.phase == .waiting);
                self.phase = .{ .waiting = self.nextRetry(now_ms, seed) };
            },
            .probing => std.debug.assert(self.phase == .probing),
            .ready => switch (self.phase) {
                .probing => {
                    self.phase = .{ .ready = now_ms };
                    return .publish_ready;
                },
                .ready => {},
                else => unreachable,
            },
            .closed => |child| {
                const release = child.reaped and child.drained;
                const already_retiring = self.phase == .retiring;
                const next = switch (self.phase) {
                    .waiting => unreachable,
                    .probing => self.nextRetry(now_ms, seed),
                    .ready => |since| ready: {
                        if (now_ms -| since >= stable_ms) self.failures = 0;
                        break :ready self.nextRetry(now_ms, seed);
                    },
                    .retiring => |at| at,
                };
                self.phase = if (release) .{ .waiting = next } else .{ .retiring = next };
                return if (already_retiring)
                    (if (release) .release else .none)
                else
                    (if (release) .diagnose_and_release else .diagnose);
            },
        }
        return .none;
    }

    pub fn wakeAt(self: *const Slot) ?u64 {
        return if (self.phase == .waiting) self.phase.waiting else null;
    }

    fn nextRetry(self: *Slot, now_ms: u64, seed: u64) u64 {
        self.failures +|= 1;
        return now_ms +| retry.jittered(retry.retryDelay(self.failures), retry.mix(0, 0, seed, now_ms));
    }
};

test "MCP stdio reconnect waits for both process-group reap and ticket drain" {
    for ([_]bool{ false, true }) |reap_first| {
        var slot: Slot = .{};
        try std.testing.expectEqual(.launch, slot.apply(.idle, 0, 1));
        try std.testing.expectEqual(.none, slot.apply(.started, 0, 1));
        try std.testing.expectEqual(.none, slot.apply(.probing, 5, 1));
        try std.testing.expectEqual(.publish_ready, slot.apply(.ready, 10, 1));
        try std.testing.expectEqual(.none, slot.apply(.ready, 11, 1));
        try std.testing.expectEqual(.diagnose, slot.apply(.{ .closed = .{ .reaped = false, .drained = false } }, 12, 1));
        try std.testing.expectEqual(.none, slot.apply(.{ .closed = .{ .reaped = reap_first, .drained = !reap_first } }, 10_000, 1));
        try std.testing.expectEqual(null, slot.wakeAt());
        try std.testing.expectEqual(.release, slot.apply(.{ .closed = .{ .reaped = true, .drained = true } }, 10_001, 1));
        try std.testing.expect(slot.wakeAt().? < 10_001);
        try std.testing.expectEqual(.launch, slot.apply(.idle, 10_001, 2));
    }
}

test "MCP stdio reconnect backs off launch and probe failures and resets after a stable child" {
    var slot: Slot = .{};
    try std.testing.expectEqual(.launch, slot.apply(.idle, 0, 1));
    try std.testing.expectEqual(.none, slot.apply(.launch_failed, 0, 1));
    const first = slot.wakeAt().?;
    try std.testing.expect(first >= 1_000 and first <= 1_100);
    try std.testing.expectEqual(.none, slot.apply(.idle, first - 1, 2));
    try std.testing.expectEqual(.launch, slot.apply(.idle, first, 2));
    try std.testing.expectEqual(.none, slot.apply(.started, first, 2));
    try std.testing.expectEqual(.diagnose_and_release, slot.apply(.{ .closed = .{ .reaped = true, .drained = true } }, first, 2));
    const second = slot.wakeAt().?;
    try std.testing.expect(second - first >= 2_000 and second - first <= 2_200);
    try std.testing.expectEqual(.none, slot.apply(.idle, second - 1, 3));
    try std.testing.expectEqual(.launch, slot.apply(.idle, second, 3));
    try std.testing.expectEqual(.none, slot.apply(.started, second, 3));
    try std.testing.expectEqual(.publish_ready, slot.apply(.ready, second, 3));
    const brief = second + stable_ms - 1;
    try std.testing.expectEqual(.diagnose_and_release, slot.apply(.{ .closed = .{ .reaped = true, .drained = true } }, brief, 3));
    const third = slot.wakeAt().?;
    try std.testing.expect(third - brief >= 4_000 and third - brief <= 4_400);
    try std.testing.expectEqual(.launch, slot.apply(.idle, third, 4));
    try std.testing.expectEqual(.none, slot.apply(.started, third, 4));
    try std.testing.expectEqual(.publish_ready, slot.apply(.ready, third, 4));
    const stable = third + stable_ms;
    try std.testing.expectEqual(.diagnose_and_release, slot.apply(.{ .closed = .{ .reaped = true, .drained = true } }, stable, 4));
    try std.testing.expect(slot.wakeAt().? - stable >= 1_000 and slot.wakeAt().? - stable <= 1_100);
}
