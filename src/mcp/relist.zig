const std = @import("std");

pub const first_retry_ms: u64 = 1_000;
pub const max_retry_ms: u64 = 300_000;
const refresh_floor_ms: u64 = 60_000;
pub const max_jitter_ms: u64 = 30_000;

pub const Outcome = union(enum) { listed: struct { stale_at_ms: u64 }, failed };
pub const Last = enum { never, listed, failed };
pub const State = enum { idle, listing, waiting };

pub const Status = struct {
    state: State,
    last: Last,
    finished: u64,
    tools: u64,
    left_out: u64,
};

pub const Slot = struct {
    state: State = .idle,
    asked: u64 = 0,
    started: u64 = 0,
    finished: u64 = 0,
    failures: u32 = 0,
    retry_at_ms: u64 = 0,
    last: Last = .never,
    refresh: union(enum) { none, on_access: u64, requested } = .none,
    refresh_after_ms: u64 = 0,

    pub fn access(self: *Slot, now_ms: u64) void {
        self.apply(.{ .access = now_ms });
    }

    pub fn replaceServer(self: *Slot, asked: u64) void {
        self.* = .{ .asked = asked, .refresh_after_ms = self.refresh_after_ms };
    }

    pub fn want(self: *Slot) u64 {
        self.asked += 1;
        return self.asked;
    }

    pub fn due(self: *const Slot, now_ms: u64) bool {
        const at = self.wakeAt() orelse return false;
        return now_ms >= at;
    }

    pub const Event = union(enum) {
        access: u64,
        begin: u64,
        end: struct { outcome: Outcome, now_ms: u64 },
    };

    pub fn begin(self: *Slot, now_ms: u64) void {
        self.apply(.{ .begin = now_ms });
    }

    pub fn end(self: *Slot, outcome: Outcome, now_ms: u64) void {
        self.apply(.{ .end = .{ .outcome = outcome, .now_ms = now_ms } });
    }

    pub fn apply(self: *Slot, event: Event) void {
        switch (event) {
            .access => |now_ms| if (self.refresh == .on_access and now_ms >= self.refresh.on_access) {
                self.refresh = .requested;
            },
            .begin => |now_ms| {
                self.state = .listing;
                self.started = self.asked;
                if (self.refresh == .requested) self.refresh_after_ms = now_ms +| refresh_floor_ms;
                if (self.started > self.finished or self.refresh == .on_access) self.refresh = .none;
            },
            .end => |ending| {
                self.finished = self.started;
                self.last = switch (ending.outcome) {
                    .listed => .listed,
                    .failed => .failed,
                };
                const stale_at_ms = switch (ending.outcome) {
                    .listed => |listed| listed.stale_at_ms,
                    .failed => if (self.refresh == .requested) 0 else {
                        self.failures +|= 1;
                        self.state = .waiting;
                        self.retry_at_ms = ending.now_ms +| retryDelay(self.failures);
                        return;
                    },
                };
                self.failures = 0;
                self.state = .idle;
                self.refresh = .{ .on_access = @max(stale_at_ms, self.refresh_after_ms) };
            },
        }
    }

    pub fn wakeAt(self: *const Slot) ?u64 {
        return switch (self.state) {
            .waiting => if (self.asked > self.finished) 0 else self.retry_at_ms,
            .idle => if (self.asked > self.finished or self.refresh == .requested) 0 else null,
            .listing => null,
        };
    }
};

pub fn jittered(delay_ms: u64, seed: u64) u64 {
    const spread = @min(delay_ms / 10, max_jitter_ms);
    return delay_ms +| splitmix64(seed) % (spread + 1);
}

pub fn mix(host_seed: u64, index: usize, generation: u64, landed_ms: u64) u64 {
    return splitmix64(splitmix64(splitmix64(host_seed ^ splitmix64(index)) ^ generation) ^ landed_ms);
}

fn splitmix64(input: u64) u64 {
    var z = input +% 0x9E37_79B9_7F4A_7C15;
    z = (z ^ (z >> 30)) *% 0xBF58_476D_1CE4_E5B9;
    z = (z ^ (z >> 27)) *% 0x94D0_49BB_1331_11EB;
    return z ^ (z >> 31);
}

pub fn retryDelay(failures: u32) u64 {
    const doublings = failures - 1;
    if (doublings >= 32) return max_retry_ms;
    return @min(first_retry_ms << @intCast(doublings), max_retry_ms);
}

const Snap = struct {
    state: State,
    asked: u64,
    started: u64,
    finished: u64,
    failures: u32,
    retry_at_ms: u64,
    last: Last,
    due: bool,
    wake: ?u64,
};

fn snap(slot: *const Slot, now_ms: u64) Snap {
    return .{
        .state = slot.state,
        .asked = slot.asked,
        .started = slot.started,
        .finished = slot.finished,
        .failures = slot.failures,
        .retry_at_ms = slot.retry_at_ms,
        .last = slot.last,
        .due = slot.due(now_ms),
        .wake = slot.wakeAt(),
    };
}

fn expectSnap(slot: *const Slot, now_ms: u64, expected: Snap) !void {
    try std.testing.expectEqual(expected, snap(slot, now_ms));
}

const listed_plain: Outcome = .{ .listed = .{ .stale_at_ms = 0 } };

const Base = enum { fresh, listing, waiting };

fn reach(base: Base) Slot {
    var s: Slot = .{};
    _ = s.want();
    switch (base) {
        .fresh => {},
        .listing => s.begin(0),
        .waiting => {
            s.begin(0);
            s.end(.failed, 100);
        },
    }
    return s;
}

const Action = enum { begin, end_listed, end_failed };

fn drive(s: *Slot, action: Action, now_ms: u64) void {
    switch (action) {
        .begin => s.begin(now_ms),
        .end_listed => s.end(listed_plain, now_ms),
        .end_failed => s.end(.failed, now_ms),
    }
}

fn eventOf(action: Action, now_ms: u64) Slot.Event {
    return switch (action) {
        .begin => .{ .begin = now_ms },
        .end_listed => .{ .end = .{ .outcome = listed_plain, .now_ms = now_ms } },
        .end_failed => .{ .end = .{ .outcome = .failed, .now_ms = now_ms } },
    };
}

test "EXR-104 a re-list slot moves through every state x event as its rules say" {
    const now_ms: u64 = 5_000;
    const Row = struct {
        from: Base,
        action: Action,
        state: State,
        last: Last,
        started: u64,
        finished: u64,
        failures: u32,
        retry_at_ms: u64,
    };
    const rows = [_]Row{
        .{ .from = .fresh, .action = .begin, .state = .listing, .last = .never, .started = 1, .finished = 0, .failures = 0, .retry_at_ms = 0 },
        .{ .from = .fresh, .action = .end_listed, .state = .idle, .last = .listed, .started = 0, .finished = 0, .failures = 0, .retry_at_ms = 0 },
        .{ .from = .fresh, .action = .end_failed, .state = .waiting, .last = .failed, .started = 0, .finished = 0, .failures = 1, .retry_at_ms = 6_000 },
        .{ .from = .listing, .action = .begin, .state = .listing, .last = .never, .started = 1, .finished = 0, .failures = 0, .retry_at_ms = 0 },
        .{ .from = .listing, .action = .end_listed, .state = .idle, .last = .listed, .started = 1, .finished = 1, .failures = 0, .retry_at_ms = 0 },
        .{ .from = .listing, .action = .end_failed, .state = .waiting, .last = .failed, .started = 1, .finished = 1, .failures = 1, .retry_at_ms = 6_000 },
        .{ .from = .waiting, .action = .begin, .state = .listing, .last = .failed, .started = 1, .finished = 1, .failures = 1, .retry_at_ms = 1_100 },
        .{ .from = .waiting, .action = .end_listed, .state = .idle, .last = .listed, .started = 1, .finished = 1, .failures = 0, .retry_at_ms = 1_100 },
        .{ .from = .waiting, .action = .end_failed, .state = .waiting, .last = .failed, .started = 1, .finished = 1, .failures = 2, .retry_at_ms = 7_000 },
    };
    for (rows) |row| {
        var s = reach(row.from);
        drive(&s, row.action, now_ms);
        errdefer std.debug.print("from {s} action {s}\n", .{ @tagName(row.from), @tagName(row.action) });
        try std.testing.expectEqual(row.state, s.state);
        try std.testing.expectEqual(row.last, s.last);
        try std.testing.expectEqual(@as(u64, 1), s.asked);
        try std.testing.expectEqual(row.started, s.started);
        try std.testing.expectEqual(row.finished, s.finished);
        try std.testing.expectEqual(row.failures, s.failures);
        try std.testing.expectEqual(row.retry_at_ms, s.retry_at_ms);
    }

    for (rows) |row| {
        var by_verb = reach(row.from);
        drive(&by_verb, row.action, now_ms);
        var by_table = reach(row.from);
        by_table.apply(eventOf(row.action, now_ms));
        try std.testing.expectEqual(by_table, by_verb);
    }
}

test "re-list slots fold asks, answer each ask once and back off failures" {
    var s: Slot = .{};
    try expectSnap(&s, 0, .{ .state = .idle, .asked = 0, .started = 0, .finished = 0, .failures = 0, .retry_at_ms = 0, .last = .never, .due = false, .wake = null });

    try std.testing.expectEqual(@as(u64, 1), s.want());
    try expectSnap(&s, 0, .{ .state = .idle, .asked = 1, .started = 0, .finished = 0, .failures = 0, .retry_at_ms = 0, .last = .never, .due = true, .wake = 0 });
    s.begin(0);
    try expectSnap(&s, 0, .{ .state = .listing, .asked = 1, .started = 1, .finished = 0, .failures = 0, .retry_at_ms = 0, .last = .never, .due = false, .wake = null });
    try std.testing.expectEqual(@as(u64, 2), s.want());
    try expectSnap(&s, 0, .{ .state = .listing, .asked = 2, .started = 1, .finished = 0, .failures = 0, .retry_at_ms = 0, .last = .never, .due = false, .wake = null });
    s.end(listed_plain, 5);
    try expectSnap(&s, 5, .{ .state = .idle, .asked = 2, .started = 1, .finished = 1, .failures = 0, .retry_at_ms = 0, .last = .listed, .due = true, .wake = 0 });
    s.begin(5);
    s.end(listed_plain, 6);
    try expectSnap(&s, 6, .{ .state = .idle, .asked = 2, .started = 2, .finished = 2, .failures = 0, .retry_at_ms = 0, .last = .listed, .due = false, .wake = null });

    s.begin(6);
    _ = s.want();
    _ = s.want();
    try std.testing.expectEqual(@as(u64, 5), s.want());
    try expectSnap(&s, 6, .{ .state = .listing, .asked = 5, .started = 2, .finished = 2, .failures = 0, .retry_at_ms = 0, .last = .listed, .due = false, .wake = null });
    s.end(listed_plain, 7);
    try expectSnap(&s, 7, .{ .state = .idle, .asked = 5, .started = 2, .finished = 2, .failures = 0, .retry_at_ms = 0, .last = .listed, .due = true, .wake = 0 });
    s.begin(7);
    s.end(listed_plain, 8);
    try expectSnap(&s, 8, .{ .state = .idle, .asked = 5, .started = 5, .finished = 5, .failures = 0, .retry_at_ms = 0, .last = .listed, .due = false, .wake = null });

    _ = s.want();
    s.begin(8);
    s.end(.failed, 10);
    try expectSnap(&s, 9, .{ .state = .waiting, .asked = 6, .started = 6, .finished = 6, .failures = 1, .retry_at_ms = 1010, .last = .failed, .due = false, .wake = 1010 });
    try expectSnap(&s, 1010, .{ .state = .waiting, .asked = 6, .started = 6, .finished = 6, .failures = 1, .retry_at_ms = 1010, .last = .failed, .due = true, .wake = 1010 });

    var now: u64 = s.retry_at_ms;
    var failures: u32 = 2;
    while (failures <= 12) : (failures += 1) {
        try std.testing.expect(!s.due(now - 1));
        try std.testing.expect(s.due(now));
        s.begin(now);
        s.end(.failed, now);
        const delay = @min(first_retry_ms << @intCast(failures - 1), max_retry_ms);
        try std.testing.expectEqual(failures, s.failures);
        try std.testing.expectEqual(now + delay, s.retry_at_ms);
        now = s.retry_at_ms;
    }
    try expectSnap(&s, now - 1, .{ .state = .waiting, .asked = 6, .started = 6, .finished = 6, .failures = 12, .retry_at_ms = now, .last = .failed, .due = false, .wake = now });

    s.begin(now);
    s.end(listed_plain, now);
    try expectSnap(&s, now, .{ .state = .idle, .asked = 6, .started = 6, .finished = 6, .failures = 0, .retry_at_ms = now, .last = .listed, .due = false, .wake = null });

    _ = s.want();
    s.begin(20_000);
    s.end(.failed, 20_000);
    try expectSnap(&s, 20_000, .{ .state = .waiting, .asked = 7, .started = 7, .finished = 7, .failures = 1, .retry_at_ms = 21_000, .last = .failed, .due = false, .wake = 21_000 });
    _ = s.want();
    try expectSnap(&s, 20_000, .{ .state = .waiting, .asked = 8, .started = 7, .finished = 7, .failures = 1, .retry_at_ms = 21_000, .last = .failed, .due = true, .wake = 0 });
    s.begin(20_001);
    s.end(.failed, 20_001);
    try expectSnap(&s, 20_001, .{ .state = .waiting, .asked = 8, .started = 8, .finished = 8, .failures = 2, .retry_at_ms = 22_001, .last = .failed, .due = false, .wake = 22_001 });

    s.begin(22_001);
    s.end(listed_plain, 22_001);

    var saturated: Slot = .{ .failures = std.math.maxInt(u32) - 1 };
    _ = saturated.want();
    saturated.begin(0);
    saturated.end(.failed, 0);
    try expectSnap(&saturated, 0, .{ .state = .waiting, .asked = 1, .started = 1, .finished = 1, .failures = std.math.maxInt(u32), .retry_at_ms = max_retry_ms, .last = .failed, .due = false, .wake = max_retry_ms });
    _ = saturated.want();
    saturated.begin(0);
    saturated.end(.failed, 0);
    try expectSnap(&saturated, 0, .{ .state = .waiting, .asked = 2, .started = 2, .finished = 2, .failures = std.math.maxInt(u32), .retry_at_ms = max_retry_ms, .last = .failed, .due = false, .wake = max_retry_ms });
}

test "EXR-70 mix and jittered are deterministic and differ across their inputs" {
    try std.testing.expectEqual(mix(9, 2, 3, 40), mix(9, 2, 3, 40));
    try std.testing.expect(mix(9, 2, 3, 40) != mix(9, 3, 3, 40));
    try std.testing.expect(mix(9, 2, 3, 40) != mix(9, 2, 4, 40));
    try std.testing.expect(mix(9, 2, 3, 40) != mix(10, 2, 3, 40));
    try std.testing.expect(mix(9, 2, 3, 40) != mix(9, 2, 3, 41));
    try std.testing.expect(jittered(100_000, 5) <= 110_000);
    try std.testing.expect(jittered(100_000, 5) >= 100_000);
}

test "MCP list freshness keeps its minute across a replaced server" {
    const listed: Outcome = .{ .listed = .{ .stale_at_ms = 0 } };
    var slot: Slot = .{};
    slot.replaceServer(1);
    slot.begin(0);
    slot.end(listed, 0);
    slot.access(0);
    try std.testing.expectEqual(0, slot.wakeAt());
    slot.begin(0);
    slot.end(listed, 0);

    slot.replaceServer(2);
    try std.testing.expect(slot.due(10_000));
    slot.begin(10_000);
    slot.end(listed, 10_000);
    slot.access(refresh_floor_ms - 1);
    try std.testing.expectEqual(null, slot.wakeAt());
    slot.access(refresh_floor_ms);
    try std.testing.expectEqual(0, slot.wakeAt());
}

test "MCP list freshness gates refresh on access without scheduling a wake" {
    const Row = struct { ttl: u64, elapsed: u64, first: bool, repeat: bool };
    const rows = [_]Row{
        .{ .ttl = 0, .elapsed = 0, .first = true, .repeat = false },
        .{ .ttl = 1, .elapsed = 0, .first = false, .repeat = false },
        .{ .ttl = 1, .elapsed = 1, .first = true, .repeat = false },
        .{ .ttl = 1, .elapsed = refresh_floor_ms - 1, .first = true, .repeat = false },
        .{ .ttl = 0, .elapsed = refresh_floor_ms, .first = true, .repeat = true },
        .{ .ttl = 120_000, .elapsed = 119_999, .first = false, .repeat = false },
        .{ .ttl = 120_000, .elapsed = 120_000, .first = true, .repeat = true },
    };
    var empty: Slot = .{};
    empty.access(100);
    try std.testing.expect(!empty.due(100));
    for (rows) |row| {
        for ([_]bool{ false, true }) |prior_refresh| {
            for ([_]State{ .idle, .listing, .waiting }) |state| {
                var slot: Slot = .{};
                _ = slot.want();
                slot.begin(100);
                if (prior_refresh) {
                    slot.end(listed_plain, 100);
                    slot.access(100);
                    try std.testing.expect(slot.due(100));
                    slot.begin(100);
                }
                slot.end(.{ .listed = .{ .stale_at_ms = 100 + row.ttl } }, 100);
                const now = 100 + row.elapsed;
                if (state != .idle) slot.begin(now);
                if (state == .waiting) slot.end(.failed, now);
                errdefer std.debug.print("ttl={d} elapsed={d} prior={} state={s}\n", .{ row.ttl, row.elapsed, prior_refresh, @tagName(state) });
                try std.testing.expect(!slot.due(now));
                try std.testing.expectEqual(if (state == .waiting) now + first_retry_ms else null, slot.wakeAt());
                slot.access(now);
                const refresh = state == .idle and (if (prior_refresh) row.repeat else row.first);
                try std.testing.expectEqual(refresh, slot.due(now));
                if (!refresh) continue;
                slot.access(now);
                slot.begin(now);
                slot.access(now + refresh_floor_ms);
                slot.end(listed_plain, now + refresh_floor_ms);
                try std.testing.expect(!slot.due(now + refresh_floor_ms));
            }
        }
    }
}
