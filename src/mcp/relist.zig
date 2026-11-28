const std = @import("std");

pub const first_retry_ms: u64 = 1_000;
pub const max_retry_ms: u64 = 300_000;
pub const ttl_floor_ms: u64 = 60_000;
pub const max_jitter_ms: u64 = 30_000;

pub const Listed = struct { ttl_ms: ?u64, seed: u64 };
pub const Outcome = union(enum) { listed: Listed, failed };
pub const Last = enum { never, listed, failed };
pub const State = enum { idle, listing, waiting };

pub const Status = struct {
    state: State,
    last: Last,
    finished: u64,
    tools: u32,
    left_out: u32,
};

pub const Slot = struct {
    state: State = .idle,
    asked: u64 = 0,
    started: u64 = 0,
    finished: u64 = 0,
    failures: u32 = 0,
    retry_at_ms: u64 = 0,
    last: Last = .never,
    stale_at_ms: ?u64 = null,

    pub fn want(self: *Slot) u64 {
        self.asked += 1;
        return self.asked;
    }

    pub fn due(self: *const Slot, now_ms: u64) bool {
        return switch (self.state) {
            .idle => self.asked > self.finished or self.isStale(now_ms),
            .listing => false,
            .waiting => self.asked > self.finished or now_ms >= self.retry_at_ms,
        };
    }

    pub const Event = union(enum) {
        begin,
        end: struct { outcome: Outcome, now_ms: u64 },
    };

    pub fn begin(self: *Slot) void {
        self.apply(.begin);
    }

    pub fn end(self: *Slot, outcome: Outcome, now_ms: u64) void {
        self.apply(.{ .end = .{ .outcome = outcome, .now_ms = now_ms } });
    }

    pub fn apply(self: *Slot, event: Event) void {
        switch (event) {
            .begin => {
                self.state = .listing;
                self.started = self.asked;
                self.stale_at_ms = null;
            },
            .end => |ending| {
                self.finished = self.started;
                self.last = switch (ending.outcome) {
                    .listed => .listed,
                    .failed => .failed,
                };
                switch (ending.outcome) {
                    .listed => |listed| {
                        self.failures = 0;
                        self.state = .idle;
                        self.stale_at_ms = staleAt(ending.now_ms, listed.ttl_ms, listed.seed);
                    },
                    .failed => {
                        self.failures +|= 1;
                        self.state = .waiting;
                        self.stale_at_ms = null;
                        self.retry_at_ms = ending.now_ms +| retryDelay(self.failures);
                    },
                }
            },
        }
    }

    pub fn wakeAt(self: *const Slot) ?u64 {
        return switch (self.state) {
            .waiting => if (self.asked > self.finished) 0 else self.retry_at_ms,
            .idle => if (self.asked > self.finished) 0 else self.stale_at_ms,
            .listing => null,
        };
    }

    fn isStale(self: *const Slot, now_ms: u64) bool {
        const at = self.stale_at_ms orelse return false;
        return now_ms >= at;
    }
};

pub fn staleAt(now_ms: u64, ttl_ms: ?u64, seed: u64) ?u64 {
    const ttl = ttl_ms orelse return null;
    if (ttl == 0) return null;
    return now_ms +| jittered(@max(ttl, ttl_floor_ms), seed);
}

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
    stale_at_ms: ?u64 = null,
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
        .stale_at_ms = slot.stale_at_ms,
    };
}

fn expectSnap(slot: *const Slot, now_ms: u64, expected: Snap) !void {
    try std.testing.expectEqual(expected, snap(slot, now_ms));
}

const listed_plain: Outcome = .{ .listed = .{ .ttl_ms = null, .seed = 0 } };

const Base = enum { fresh, listing, waiting };

fn reach(base: Base) Slot {
    var s: Slot = .{};
    _ = s.want();
    switch (base) {
        .fresh => {},
        .listing => s.begin(),
        .waiting => {
            s.begin();
            s.end(.failed, 100);
        },
    }
    return s;
}

const Action = enum { begin, end_listed, end_failed };

fn drive(s: *Slot, action: Action, now_ms: u64) void {
    switch (action) {
        .begin => s.begin(),
        .end_listed => s.end(listed_plain, now_ms),
        .end_failed => s.end(.failed, now_ms),
    }
}

fn eventOf(action: Action, now_ms: u64) Slot.Event {
    return switch (action) {
        .begin => .begin,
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
        stale_at_ms: ?u64,
    };
    const rows = [_]Row{
        .{ .from = .fresh, .action = .begin, .state = .listing, .last = .never, .started = 1, .finished = 0, .failures = 0, .retry_at_ms = 0, .stale_at_ms = null },
        .{ .from = .fresh, .action = .end_listed, .state = .idle, .last = .listed, .started = 0, .finished = 0, .failures = 0, .retry_at_ms = 0, .stale_at_ms = null },
        .{ .from = .fresh, .action = .end_failed, .state = .waiting, .last = .failed, .started = 0, .finished = 0, .failures = 1, .retry_at_ms = 6_000, .stale_at_ms = null },
        .{ .from = .listing, .action = .begin, .state = .listing, .last = .never, .started = 1, .finished = 0, .failures = 0, .retry_at_ms = 0, .stale_at_ms = null },
        .{ .from = .listing, .action = .end_listed, .state = .idle, .last = .listed, .started = 1, .finished = 1, .failures = 0, .retry_at_ms = 0, .stale_at_ms = null },
        .{ .from = .listing, .action = .end_failed, .state = .waiting, .last = .failed, .started = 1, .finished = 1, .failures = 1, .retry_at_ms = 6_000, .stale_at_ms = null },
        .{ .from = .waiting, .action = .begin, .state = .listing, .last = .failed, .started = 1, .finished = 1, .failures = 1, .retry_at_ms = 1_100, .stale_at_ms = null },
        .{ .from = .waiting, .action = .end_listed, .state = .idle, .last = .listed, .started = 1, .finished = 1, .failures = 0, .retry_at_ms = 1_100, .stale_at_ms = null },
        .{ .from = .waiting, .action = .end_failed, .state = .waiting, .last = .failed, .started = 1, .finished = 1, .failures = 2, .retry_at_ms = 7_000, .stale_at_ms = null },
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
        try std.testing.expectEqual(row.stale_at_ms, s.stale_at_ms);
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
    s.begin();
    try expectSnap(&s, 0, .{ .state = .listing, .asked = 1, .started = 1, .finished = 0, .failures = 0, .retry_at_ms = 0, .last = .never, .due = false, .wake = null });
    try std.testing.expectEqual(@as(u64, 2), s.want());
    try expectSnap(&s, 0, .{ .state = .listing, .asked = 2, .started = 1, .finished = 0, .failures = 0, .retry_at_ms = 0, .last = .never, .due = false, .wake = null });
    s.end(listed_plain, 5);
    try expectSnap(&s, 5, .{ .state = .idle, .asked = 2, .started = 1, .finished = 1, .failures = 0, .retry_at_ms = 0, .last = .listed, .due = true, .wake = 0 });
    s.begin();
    s.end(listed_plain, 6);
    try expectSnap(&s, 6, .{ .state = .idle, .asked = 2, .started = 2, .finished = 2, .failures = 0, .retry_at_ms = 0, .last = .listed, .due = false, .wake = null });

    s.begin();
    _ = s.want();
    _ = s.want();
    try std.testing.expectEqual(@as(u64, 5), s.want());
    try expectSnap(&s, 6, .{ .state = .listing, .asked = 5, .started = 2, .finished = 2, .failures = 0, .retry_at_ms = 0, .last = .listed, .due = false, .wake = null });
    s.end(listed_plain, 7);
    try expectSnap(&s, 7, .{ .state = .idle, .asked = 5, .started = 2, .finished = 2, .failures = 0, .retry_at_ms = 0, .last = .listed, .due = true, .wake = 0 });
    s.begin();
    s.end(listed_plain, 8);
    try expectSnap(&s, 8, .{ .state = .idle, .asked = 5, .started = 5, .finished = 5, .failures = 0, .retry_at_ms = 0, .last = .listed, .due = false, .wake = null });

    _ = s.want();
    s.begin();
    s.end(.failed, 10);
    try expectSnap(&s, 9, .{ .state = .waiting, .asked = 6, .started = 6, .finished = 6, .failures = 1, .retry_at_ms = 1010, .last = .failed, .due = false, .wake = 1010 });
    try expectSnap(&s, 1010, .{ .state = .waiting, .asked = 6, .started = 6, .finished = 6, .failures = 1, .retry_at_ms = 1010, .last = .failed, .due = true, .wake = 1010 });

    var now: u64 = s.retry_at_ms;
    var failures: u32 = 2;
    while (failures <= 12) : (failures += 1) {
        try std.testing.expect(!s.due(now - 1));
        try std.testing.expect(s.due(now));
        s.begin();
        s.end(.failed, now);
        const delay = @min(first_retry_ms << @intCast(failures - 1), max_retry_ms);
        try std.testing.expectEqual(failures, s.failures);
        try std.testing.expectEqual(now + delay, s.retry_at_ms);
        now = s.retry_at_ms;
    }
    try expectSnap(&s, now - 1, .{ .state = .waiting, .asked = 6, .started = 6, .finished = 6, .failures = 12, .retry_at_ms = now, .last = .failed, .due = false, .wake = now });

    s.begin();
    s.end(listed_plain, now);
    try expectSnap(&s, now, .{ .state = .idle, .asked = 6, .started = 6, .finished = 6, .failures = 0, .retry_at_ms = now, .last = .listed, .due = false, .wake = null });

    _ = s.want();
    s.begin();
    s.end(.failed, 20_000);
    try expectSnap(&s, 20_000, .{ .state = .waiting, .asked = 7, .started = 7, .finished = 7, .failures = 1, .retry_at_ms = 21_000, .last = .failed, .due = false, .wake = 21_000 });
    _ = s.want();
    try expectSnap(&s, 20_000, .{ .state = .waiting, .asked = 8, .started = 7, .finished = 7, .failures = 1, .retry_at_ms = 21_000, .last = .failed, .due = true, .wake = 0 });
    s.begin();
    s.end(.failed, 20_001);
    try expectSnap(&s, 20_001, .{ .state = .waiting, .asked = 8, .started = 8, .finished = 8, .failures = 2, .retry_at_ms = 22_001, .last = .failed, .due = false, .wake = 22_001 });

    s.begin();
    s.end(listed_plain, 22_001);

    var saturated: Slot = .{ .failures = std.math.maxInt(u32) - 1 };
    _ = saturated.want();
    saturated.begin();
    saturated.end(.failed, 0);
    try expectSnap(&saturated, 0, .{ .state = .waiting, .asked = 1, .started = 1, .finished = 1, .failures = std.math.maxInt(u32), .retry_at_ms = max_retry_ms, .last = .failed, .due = false, .wake = max_retry_ms });
    _ = saturated.want();
    saturated.begin();
    saturated.end(.failed, 0);
    try expectSnap(&saturated, 0, .{ .state = .waiting, .asked = 2, .started = 2, .finished = 2, .failures = std.math.maxInt(u32), .retry_at_ms = max_retry_ms, .last = .failed, .due = false, .wake = max_retry_ms });
}

test "re-list slots carry the ttl deadline through asks, folds, failures and successes" {
    var s: Slot = .{};
    _ = s.want();
    s.begin();
    s.end(listedWith(120_000), 0);
    const first = s.stale_at_ms.?;
    try std.testing.expect(first >= 120_000 and first <= 132_000);
    try expectSnap(&s, 0, .{ .state = .idle, .asked = 1, .started = 1, .finished = 1, .failures = 0, .retry_at_ms = 0, .last = .listed, .due = false, .wake = first, .stale_at_ms = first });
    _ = s.want();
    try expectSnap(&s, 0, .{ .state = .idle, .asked = 2, .started = 1, .finished = 1, .failures = 0, .retry_at_ms = 0, .last = .listed, .due = true, .wake = 0, .stale_at_ms = first });

    s.begin();
    _ = s.want();
    try expectSnap(&s, 0, .{ .state = .listing, .asked = 3, .started = 2, .finished = 1, .failures = 0, .retry_at_ms = 0, .last = .listed, .due = false, .wake = null, .stale_at_ms = null });
    s.end(listedWith(120_000), 50_000);
    const second = s.stale_at_ms.?;
    try std.testing.expect(second >= 170_000 and second <= 182_000);
    try expectSnap(&s, 50_000, .{ .state = .idle, .asked = 3, .started = 2, .finished = 2, .failures = 0, .retry_at_ms = 0, .last = .listed, .due = true, .wake = 0, .stale_at_ms = second });
    s.begin();
    s.end(listedWith(120_000), 60_000);
    const third = s.stale_at_ms.?;
    try expectSnap(&s, 60_000, .{ .state = .idle, .asked = 3, .started = 3, .finished = 3, .failures = 0, .retry_at_ms = 0, .last = .listed, .due = false, .wake = third, .stale_at_ms = third });
    try std.testing.expect(!s.due(third - 1));
    try std.testing.expect(s.due(third));

    _ = s.want();
    s.begin();
    s.end(.failed, 200_000);
    try expectSnap(&s, 200_000, .{ .state = .waiting, .asked = 4, .started = 4, .finished = 4, .failures = 1, .retry_at_ms = 201_000, .last = .failed, .due = false, .wake = 201_000, .stale_at_ms = null });
    try expectSnap(&s, 201_000, .{ .state = .waiting, .asked = 4, .started = 4, .finished = 4, .failures = 1, .retry_at_ms = 201_000, .last = .failed, .due = true, .wake = 201_000, .stale_at_ms = null });

    s.begin();
    s.end(listedWith(120_000), 201_000);
    const fourth = s.stale_at_ms.?;
    try expectSnap(&s, 201_000, .{ .state = .idle, .asked = 4, .started = 4, .finished = 4, .failures = 0, .retry_at_ms = 201_000, .last = .listed, .due = false, .wake = fourth, .stale_at_ms = fourth });

    _ = s.want();
    s.begin();
    s.end(.failed, 300_000);
    try expectSnap(&s, 300_000, .{ .state = .waiting, .asked = 5, .started = 5, .finished = 5, .failures = 1, .retry_at_ms = 301_000, .last = .failed, .due = false, .wake = 301_000, .stale_at_ms = null });
}

fn listedWith(ttl_ms: ?u64) Outcome {
    return .{ .listed = .{ .ttl_ms = ttl_ms, .seed = 7 } };
}

fn landAt(slot: *Slot, outcome: Outcome, now_ms: u64) void {
    _ = slot.want();
    slot.begin();
    slot.end(outcome, now_ms);
}

test "EXR-70 a list with a ttl goes stale at its deadline; a list without one never does" {
    const huge = std.math.maxInt(u64);
    const cases = [_]struct { ttl: ?u64, base: u64 }{
        .{ .ttl = null, .base = 0 },
        .{ .ttl = 0, .base = 0 },
        .{ .ttl = 1, .base = ttl_floor_ms },
        .{ .ttl = ttl_floor_ms - 1, .base = ttl_floor_ms },
        .{ .ttl = 120_000, .base = 120_000 },
        .{ .ttl = huge, .base = huge },
    };
    for (cases) |case| {
        var slot: Slot = .{};
        landAt(&slot, listedWith(case.ttl), 1_000);
        if (case.base == 0) {
            try std.testing.expectEqual(@as(?u64, null), slot.stale_at_ms);
            try std.testing.expectEqual(@as(?u64, null), slot.wakeAt());
            try std.testing.expect(!slot.due(huge));
            continue;
        }
        const at = slot.stale_at_ms.?;
        const spread = @min(case.base / 10, max_jitter_ms);
        try std.testing.expect(at >= @min(1_000 +| case.base, huge));
        try std.testing.expect(at <= @min(1_000 +| case.base +| spread, huge));
        try std.testing.expectEqual(@as(?u64, at), slot.wakeAt());
        if (at > 0) {
            try std.testing.expect(!slot.due(at - 1));
        }
        try std.testing.expect(slot.due(at));
        try std.testing.expect(slot.due(huge));
    }
}

test "EXR-70 a stale list is due at its deadline, not before, and a failed or begun list clears the timer" {
    var slot: Slot = .{};
    landAt(&slot, listedWith(120_000), 0);
    const at = slot.stale_at_ms.?;
    try std.testing.expect(!slot.due(at - 1));
    try std.testing.expect(slot.due(at));
    try std.testing.expectEqual(@as(?u64, at), slot.wakeAt());

    slot.begin();
    try std.testing.expectEqual(@as(?u64, null), slot.stale_at_ms);
    slot.end(listedWith(120_000), at);
    const again = slot.stale_at_ms.?;
    try std.testing.expect(again > at);

    _ = slot.want();
    slot.begin();
    slot.end(.failed, again);
    try std.testing.expectEqual(@as(?u64, null), slot.stale_at_ms);
    try std.testing.expectEqual(@as(?u64, again + first_retry_ms), slot.wakeAt());
}

test "EXR-70 a stale deadline saturates at the top of u64" {
    var slot: Slot = .{};
    landAt(&slot, listedWith(std.math.maxInt(u64)), std.math.maxInt(u64));
    try std.testing.expectEqual(@as(?u64, std.math.maxInt(u64)), slot.stale_at_ms);
    try std.testing.expect(!slot.due(std.math.maxInt(u64) - 1));
    try std.testing.expect(slot.due(std.math.maxInt(u64)));
}

test "EXR-70 staleAt stays within its bounds for every seed and is deterministic per seed" {
    var seed: u64 = 1;
    var jittered_once = false;
    for (0..2_000) |_| {
        seed = splitmix64(seed);
        const ttl = seed % 1_000_000_000 + 1;
        const now = splitmix64(seed) % 1_000_000_000_000;
        const base = @max(ttl, ttl_floor_ms);
        const spread = @min(base / 10, max_jitter_ms);
        const at = staleAt(now, ttl, seed).?;
        try std.testing.expect(at >= now + base);
        try std.testing.expect(at <= now + base + spread);
        try std.testing.expectEqual(at, staleAt(now, ttl, seed).?);
        jittered_once = jittered_once or at > now + base;
    }
    try std.testing.expect(jittered_once);
    try std.testing.expectEqual(@as(?u64, null), staleAt(0, null, 1));
    try std.testing.expectEqual(@as(?u64, null), staleAt(0, 0, 1));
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
