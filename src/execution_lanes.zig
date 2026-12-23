const std = @import("std");
const store = @import("store.zig");

pub fn validateStartup(lanes: usize, provider_sign_in: bool) error{UnsupportedMultiLaneProviderSignIn}!void {
    if (lanes > 1 and provider_sign_in) return error.UnsupportedMultiLaneProviderSignIn;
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
    marked: bool = false,
    waiting: [store.max_lanes]*store.Store.WaitingLane = undefined,
    count: usize = 0,

    pub fn note(sweep: *Sweep, moved: bool) void {
        sweep.progress = sweep.progress or moved;
    }

    pub fn busy(sweep: *const Sweep) bool {
        return sweep.progress or sweep.marked or sweep.count != 0;
    }

    pub fn canFinish(sweep: *Sweep, unit: *const store.LaneUnit) bool {
        if (!unit.idle()) return false;
        if (!unit.lane.snapshotHeld()) return true;
        sweep.marked = true;
        return false;
    }

    pub fn resumeUnit(sweep: *Sweep, unit: anytype) bool {
        if (unit.idle()) return false;
        const finished = unit.advance();
        sweep.note(finished);
        if (!finished) sweep.pending(unit);
        return finished;
    }

    pub fn startHome(sweep: *Sweep, home: anytype, native: anytype, observed: ?u64) !void {
        const unit = &home.link.unit;
        sweep.note(try home.start(native, observed));
        if (unit.inlineReady()) try home.advanceUnit(native, sweep) else sweep.pending(unit);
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

pub fn dispatch(native: anytype, homes: anytype, schedule: anytype) !void {
    const run = native.run;
    const lifecycle = run.shared.lifecycle;
    var rotation: Rotation = .{};
    var credit: CreditRotation = .{};
    var cleanup = native.now();
    while (!native.executionEnding()) {
        const active = if (comptime @TypeOf(schedule) == @TypeOf(null)) homes else try schedule.beforeSweep(native, homes) orelse return;
        lifecycle.resetDispatchWake();
        native.noteLifecycleOpportunity();
        if (run.shared.store.isFenced()) return error.StoreFenced;
        _ = native.releasePauses();
        var sweep: Sweep = .{ .progress = try native.collectCompletions() };
        const first = rotation.next(active.len);
        for (0..active.len) |offset| {
            const home = &active[(first + offset) % active.len];
            try home.advanceUnit(native, &sweep);
            sweep.note(try store.MailLoop.advance(&home.mail.?));
        }
        if (run.shared.store.isFenced()) return error.StoreFenced;
        const scanned = try native.serviceWorkers(&sweep, &cleanup, homes[0].relist, homes[0].link.unit.lane);
        var deadline: @import("execution_turn.zig").HomeDeadline = .{ .observed = native.unixMilliseconds() };
        var mcp_busy = false;
        const preferred = credit.first;
        for (0..active.len) |offset| {
            const index = (preferred + offset) % active.len;
            const home = &active[index];
            if (native.executionEnding() or lifecycle.stopping()) return;
            if (run.shared.store.isFenced()) return error.StoreFenced;
            if (home.link.unit.lane.available()) {
                const before = run.slots.freeSlots();
                try sweep.startHome(home, native, deadline.observed);
                credit.spent(index, active.len, before, run.slots.freeSlots());
            }
            mcp_busy = mcp_busy or home.link.mcp.busy();
        }
        const mcp = homes[0].pace(mcp_busy, lifecycle.launchAllowed(), native.nowNs());
        const busy = sweep.busy() or mcp.busy;
        if (run.shared.store.connectionPauses().nextEnd()) |end| deadline.pauseUntil(end);
        if (lifecycle.acceptsPreparation()) for (active) |*home| deadline.consider(&home.link.unit, if (home.timers.due) |due| due.wait_until else null);
        const wait = deadline.wait(native.unixMilliseconds());
        const limit = native.waitLimit(wait.outlook, busy, sweep.progress, homes[0].relist) orelse break;
        if (sweep.progress) continue;
        native.idleWait(&sweep, scanned, @min(wait.ms, limit, mcp.wait_ms));
    }
}

test "each lane gets first pick once per rotation" {
    for ([_]usize{ 1, 2, 4, 8 }) |n| {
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

test "lane startup limits provider sign-in to a single connection" {
    try validateStartup(1, true);
    for ([_]usize{ 2, 4, 8 }) |n| {
        try validateStartup(n, false);
        try std.testing.expectError(error.UnsupportedMultiLaneProviderSignIn, validateStartup(n, true));
    }
}
