const std = @import("std");
pub const DispatchCapacity = @import("execution.zig").DispatchCapacity;

pub const retained_cleanup_retry_ms = 100;

pub const Admission = enum { no_work, retry_later, progress, admitted };

pub const Kind = enum { bash, retry, message, tool_continuation };

pub const Allowance = struct {
    bytes: usize,
    items: usize,
};

const initial_preference = [4]Kind{ .bash, .retry, .message, .tool_continuation };

fn served(preference: *[4]Kind, index: usize) void {
    const kind = preference[index];
    std.mem.copyForwards(Kind, preference[index .. preference.len - 1], preference[index + 1 ..]);
    preference[preference.len - 1] = kind;
}

pub const AbandonedSweep = struct {
    pub const interval_ms = 1000;

    last_empty_ms: ?u64 = null,

    pub fn due(sweep: AbandonedSweep, now_ms: u64) bool {
        const last = sweep.last_empty_ms orelse return true;
        return now_ms < last or now_ms - last >= interval_ms;
    }

    pub fn foundNone(sweep: *AbandonedSweep, now_ms: u64) void {
        sweep.last_empty_ms = now_ms;
    }

    pub fn wake(sweep: AbandonedSweep, now_ms: u64) ?u64 {
        return if (sweep.due(now_ms)) null else sweep.last_empty_ms.? + interval_ms;
    }
};

test "a sweep for abandoned attempts repeats at once until it finds none, then once an interval" {
    var sweep: AbandonedSweep = .{};
    try std.testing.expect(sweep.due(5_000) and sweep.wake(5_000) == null);
    sweep.foundNone(5_000);
    for ([_]struct { now: u64, wake: ?u64 }{
        .{ .now = 4_999, .wake = null },
        .{ .now = 5_000, .wake = 6_000 },
        .{ .now = 5_999, .wake = 6_000 },
        .{ .now = 6_000, .wake = null },
    }) |row| {
        try std.testing.expectEqual(row.wake, sweep.wake(row.now));
        try std.testing.expectEqual(row.wake == null, sweep.due(row.now));
    }
}

pub const HomeTurns = struct {
    pub const Class = enum { client, completion, preparation, recovery, survey, message_read, continuation_read, admission, core, mcp, task_discovery, relist, local, catalog, promotion, expiry, cutoff };
    const classes = std.enums.values(Class);
    first: usize = 0,
    preference: [4]Kind = initial_preference,

    pub fn start(turns: *HomeTurns, home: anytype, native: anytype, now: ?u64) !bool {
        for (0..classes.len) |offset| {
            const index = (turns.first + offset) % classes.len;
            const class = classes[index];
            const started = if (class == .admission) try turns.admit(home, native, now) else try home.startClass(native, class);
            if (started) {
                turns.first = (index + 1) % classes.len;
                return true;
            }
        }
        return false;
    }

    fn admit(turns: *HomeTurns, home: anytype, native: anytype, now: ?u64) !bool {
        for (turns.preference, 0..) |kind, index| {
            if (!try home.startAdmission(native, kind, now)) continue;
            served(&turns.preference, index);
            return true;
        }
        return false;
    }
};

test "home turns service sparse maintenance between continuous Message and Bash admissions" {
    const Fixture = struct {
        turns: HomeTurns = .{},
        picked: ?HomeTurns.Class = null,

        pub fn startClass(self: *@This(), sparse: ?HomeTurns.Class, class: HomeTurns.Class) !bool {
            if (class != sparse) return false;
            self.picked = class;
            return true;
        }

        pub fn startAdmission(_: *@This(), _: ?HomeTurns.Class, kind: Kind, _: ?u64) !bool {
            return kind == .bash or kind == .message;
        }
    };
    var home: Fixture = .{};
    for (HomeTurns.classes) |class| {
        if (class == .admission) continue;
        try std.testing.expect(try home.turns.start(&home, @as(?HomeTurns.Class, null), 0));
        try std.testing.expect(try home.turns.start(&home, @as(?HomeTurns.Class, class), 0));
        try std.testing.expect(home.picked == class);
    }
}

test "home turns keep admission preference across completion and survey with one credit" {
    const Fixture = struct {
        turns: HomeTurns = .{},
        credit: bool = true,
        stale: bool = false,
        last: ?Kind = null,
        pub fn startClass(self: *@This(), _: ?Kind, class: HomeTurns.Class) !bool {
            if (class == .completion and !self.credit) {
                self.credit = true;
                self.stale = true;
                return true;
            }
            if (class != .survey or !self.stale) return false;
            self.stale = false;
            return true;
        }
        pub fn startAdmission(self: *@This(), sparse: ?Kind, kind: Kind, _: ?u64) !bool {
            if (!self.credit or self.stale or (kind != .message and kind != sparse)) return false;
            self.credit = false;
            self.last = kind;
            return true;
        }
    };
    for ([_]Kind{ .retry, .tool_continuation, .bash }) |sparse| {
        var home: Fixture = .{};
        for (0..8) |cycle| {
            const eligible: ?Kind = if (cycle % 2 == 1) sparse else null;
            home.last = null;
            for (0..3) |_| {
                try std.testing.expect(try home.turns.start(&home, eligible, 7));
                if (home.last != null) break;
            }
            try std.testing.expectEqual(eligible orelse Kind.message, home.last.?);
        }
    }
}

pub const HomeDeadline = struct {
    observed: ?u64,
    retry: ?u64 = null,
    retry_paused: bool = false,
    pause_end: ?u64 = null,
    app: ?u64 = null,

    pub fn consider(self: *HomeDeadline, unit: anytype, app_due: ?u64) void {
        const selected_at = self.observed orelse return;
        if (!unit.available()) return;
        if (unit.retryDeadline(selected_at)) |due| self.retry = earlier(self.retry, due);
        self.retry_paused = self.retry_paused or unit.retryPaused();
        if (app_due) |due| self.app = earlier(self.app, due);
    }

    pub fn pauseUntil(self: *HomeDeadline, end_ms: i64) void {
        self.pause_end = @intCast(@max(0, end_ms));
    }

    fn earlier(known: ?u64, found: ?u64) ?u64 {
        return @min(known orelse return found, found orelse return known);
    }

    pub fn wait(self: HomeDeadline, now: ?u64) struct { ms: u64 = std.math.maxInt(u64), outlook: @import("host_drain.zig").RetryOutlook } {
        if (self.observed == null or now == null) return .{ .outlook = .unknown };
        const scheduled = if (self.retry_paused) earlier(self.retry, self.pause_end) else self.retry;
        const wake = earlier(scheduled, earlier(self.pause_end, self.app));
        return .{
            .ms = if (wake) |due| due -| now.? else std.math.maxInt(u64),
            .outlook = if (scheduled) |due| .{ .in_ns = (due -| now.?) *| std.time.ns_per_ms } else .none,
        };
    }
};

test "the wait wakes for every deadline it may act on, and drain waits only for a retry" {
    const drain = @import("host_drain.zig");
    const Retry = enum { none, ready, paused };
    const Lane = struct {
        free: bool,
        retry: Retry,

        pub fn available(lane: @This()) bool {
            return lane.free;
        }
        pub fn retryDeadline(lane: @This(), _: u64) ?u64 {
            return if (lane.retry == .ready) 100 else null;
        }
        pub fn retryPaused(lane: @This()) bool {
            return lane.retry == .paused;
        }
    };
    const none: u64 = std.math.maxInt(u64);
    const Row = struct { free: bool, retry: Retry, pause: ?u64, app: ?u64, wake: u64, drain: u64 };
    const rows = [_]Row{
        .{ .free = true, .retry = .none, .pause = null, .app = null, .wake = none, .drain = none },
        .{ .free = true, .retry = .none, .pause = null, .app = 80, .wake = 80, .drain = none },
        .{ .free = true, .retry = .none, .pause = 300, .app = null, .wake = 300, .drain = none },
        .{ .free = true, .retry = .none, .pause = 300, .app = 80, .wake = 80, .drain = none },
        .{ .free = true, .retry = .ready, .pause = null, .app = null, .wake = 100, .drain = 100 },
        .{ .free = true, .retry = .ready, .pause = null, .app = 80, .wake = 80, .drain = 100 },
        .{ .free = true, .retry = .ready, .pause = 50, .app = null, .wake = 50, .drain = 100 },
        .{ .free = true, .retry = .ready, .pause = 300, .app = 80, .wake = 80, .drain = 100 },
        .{ .free = true, .retry = .paused, .pause = 300, .app = null, .wake = 300, .drain = 300 },
        .{ .free = true, .retry = .paused, .pause = 300, .app = 80, .wake = 80, .drain = 300 },
        .{ .free = false, .retry = .none, .pause = null, .app = 80, .wake = none, .drain = none },
        .{ .free = false, .retry = .ready, .pause = null, .app = 80, .wake = none, .drain = none },
        .{ .free = false, .retry = .ready, .pause = 300, .app = 80, .wake = 300, .drain = none },
        .{ .free = false, .retry = .paused, .pause = 300, .app = 80, .wake = 300, .drain = none },
    };
    for (rows) |row| {
        var deadline: HomeDeadline = .{ .observed = 40, .pause_end = row.pause };
        deadline.consider(Lane{ .free = row.free, .retry = row.retry }, row.app);
        for ([_]u64{ 40, 100, 400 }) |now| {
            const wait = deadline.wait(now);
            try std.testing.expectEqual(if (row.wake == none) none else row.wake -| now, wait.ms);
            var watch: drain.Watch = .{ .quiet_since_ns = 0 };
            const decision = watch.observe(.{ .now_ns = drain.settle_ns, .until_ns = 2 * drain.settle_ns, .idle = true, .running = 0, .retry = wait.outlook });
            try std.testing.expectEqual(row.drain == none, decision == .stop);
        }
    }
}
