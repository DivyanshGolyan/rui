const std = @import("std");
const store = @import("store.zig");

const SignIns = struct { provider: bool, mcp: bool };

pub fn validateStartup(lanes: usize, sign_ins: SignIns) error{ UnsupportedMultiLaneProviderSignIn, UnsupportedMultiLaneMcpSignIn }!void {
    if (lanes <= 1) return;
    if (sign_ins.provider) return error.UnsupportedMultiLaneProviderSignIn;
    if (sign_ins.mcp) return error.UnsupportedMultiLaneMcpSignIn;
}

pub const Rotation = struct {
    first: usize = 0,

    pub fn next(self: *Rotation, n: usize) usize {
        const start = self.first;
        self.first = (start + 1) % n;
        return start;
    }
};

pub const CreditRotation = struct {
    first: usize = 0,

    pub fn spent(self: *CreditRotation, index: usize, count: usize, before: usize, after: usize) void {
        if (after < before) self.first = (index + 1) % count;
    }
};

pub const Sweep = struct {
    progress: bool = false,
    waiting: [store.max_lanes]*store.Store.WaitingLane = undefined,
    count: usize = 0,

    pub fn note(sweep: *Sweep, moved: bool) void {
        sweep.progress = sweep.progress or moved;
    }

    pub fn busy(sweep: *const Sweep) bool {
        return sweep.progress or sweep.count != 0;
    }

    pub fn resumeUnit(sweep: *Sweep, unit: anytype) bool {
        if (unit.idle()) return false;
        const finished = unit.advance();
        sweep.note(finished);
        if (!finished) sweep.pending(unit);
        return finished;
    }

    pub fn pending(sweep: *Sweep, unit: anytype) void {
        if (unit.idle()) return;
        if (unit.ready()) {
            sweep.note(true);
            return;
        }
        sweep.waiting[sweep.count] = unit.lane;
        sweep.count += 1;
    }

    pub fn wait(sweep: *const Sweep, lifecycle: anytype, limit_ms: u64) void {
        if (sweep.progress or lifecycle.dispatchWakeIsSet()) return;
        lifecycle.awaitDispatchWake(@intCast(@min(limit_ms, std.math.maxInt(u32))), sweep.waiting[0..sweep.count]);
    }
};

test "each lane gets first pick once per rotation" {
    for ([_]usize{ 2, 4, 8 }) |n| {
        var rotation: Rotation = .{};
        for (0..n * 2) |i| try std.testing.expectEqual(i % n, rotation.next(n));
    }
}

test "each lane gets first pick without waiting for its sibling's pending answer" {
    const Fixture = struct {
        const Self = @This();
        unit: struct {
            lane: *store.Store.WaitingLane,
            finished: bool = false,
            polls: usize = 0,

            fn idle(unit: *const @This()) bool {
                return unit.finished;
            }
            fn advance(unit: *@This()) bool {
                unit.polls += 1;
                return false;
            }
            fn ready(_: *@This()) bool {
                return false;
            }
        },
        waits: usize = 0,
        fn dispatchWakeIsSet(_: *Self) bool {
            return false;
        }
        fn awaitDispatchWake(self: *Self, timeout: u32, lanes: []const *store.Store.WaitingLane) void {
            std.debug.assert(timeout == 17 and lanes.len == 1 and lanes[0] == self.unit.lane);
            self.waits += 1;
        }
    };
    var lane: store.Store.WaitingLane = undefined;
    var home: Fixture = .{ .unit = .{ .lane = &lane } };
    for (0..3) |_| {
        var sweep: Sweep = .{};
        try std.testing.expect(!sweep.resumeUnit(&home.unit));
        sweep.wait(&home, 17);
    }
    try std.testing.expectEqual(3, home.unit.polls);
    try std.testing.expectEqual(3, home.waits);
}

test "lane startup allows sign-in only on a single connection" {
    for ([_]SignIns{
        .{ .provider = false, .mcp = false },
        .{ .provider = true, .mcp = false },
        .{ .provider = false, .mcp = true },
        .{ .provider = true, .mcp = true },
    }) |sign_ins| try validateStartup(1, sign_ins);
    for ([_]usize{ 2, 4, 8 }) |n| {
        try validateStartup(n, .{ .provider = false, .mcp = false });
        try std.testing.expectError(error.UnsupportedMultiLaneProviderSignIn, validateStartup(n, .{ .provider = true, .mcp = false }));
        try std.testing.expectError(error.UnsupportedMultiLaneMcpSignIn, validateStartup(n, .{ .provider = false, .mcp = true }));
        try std.testing.expectError(error.UnsupportedMultiLaneProviderSignIn, validateStartup(n, .{ .provider = true, .mcp = true }));
    }
}
