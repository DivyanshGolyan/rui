const std = @import("std");
const relist = @import("relist.zig");

pub const State = enum {
    off,
    opening,
    open,
    unsupported,

    /// What one event does to a line: the state it leaves, and what the line records along the way.
    const Move = struct {
        state: State,
        ask: bool = false,
        acked: bool = false,
        backoff: bool = false,
        reset: bool = false,
    };

    fn holds(self: State) bool {
        return self == .opening or self == .open;
    }

    /// The one decision table: what `event` does to a line in this state. Reads the line, writes nothing.
    fn next(self: State, line: *const Line, event: Event, now_ms: u64) Move {
        if (!self.holds()) return .{ .state = self };
        switch (event) {
            .ignored => return .{ .state = self },
            .acknowledged => |ack| {
                if (self == .open) return .{ .state = .open };
                if (foreign(ack.subscription, line.opens)) return .{ .state = .off, .backoff = true };
                if (!ack.tools) return .{ .state = .unsupported };
                return .{ .state = .open, .ask = true, .acked = true };
            },
            .tools_changed => |subscription| return .{
                .state = self,
                .ask = self == .open and !foreign(subscription, line.opens),
            },
            .refused => |refusal| {
                if (self == .opening and unsupportedRefusal(refusal)) return .{ .state = .unsupported };
                return .{ .state = .off, .backoff = true };
            },
            .ended => |subscription| {
                if (foreign(subscription, line.opens)) return .{ .state = self };
                return .{ .state = .off, .backoff = true };
            },
            .dropped => return .{ .state = .off, .backoff = true },
            .timed_out => {
                if (self == .opening and now_ms >= line.ack_due_ms) return .{ .state = .off, .backoff = true };
                return .{ .state = self };
            },
        }
    }
};

pub const stable_ms: u64 = 60_000;

pub const ack_deadline_ms: u64 = 10_000;

const method_not_found: i64 = -32601;

pub const Event = union(enum) {
    acknowledged: struct { subscription: ?u64, tools: bool },
    tools_changed: ?u64,
    ignored,
    ended: ?u64,
    refused: Refusal,
    dropped,
    timed_out,
};

pub const Refusal = struct { status: ?u16, rpc_code: ?i64 };

pub const Line = struct {
    state: State = .off,
    opens: u64 = 0,
    failures: u32 = 0,
    retry_at_ms: u64 = 0,
    ack_due_ms: u64 = 0,
    acked_at_ms: u64 = 0,

    pub fn due(self: *const Line, now_ms: u64) bool {
        return self.state == .off and now_ms >= self.retry_at_ms;
    }

    pub fn begin(self: *Line, now_ms: u64) u64 {
        std.debug.assert(self.state == .off);
        self.opens += 1;
        self.ack_due_ms = now_ms +| ack_deadline_ms;
        self.apply(.{ .state = .opening }, now_ms, 0);
        return self.opens;
    }

    pub fn holdsStream(self: *const Line) bool {
        return self.state.holds();
    }

    pub fn step(self: *Line, event: Event, now_ms: u64, seed: u64) bool {
        const move = self.state.next(self, event, now_ms);
        self.apply(move, now_ms, seed);
        return move.ask;
    }

    pub fn reprobe(self: *Line) void {
        if (self.state != .unsupported) return;
        self.apply(.{ .state = .off, .reset = true }, 0, 0);
    }

    pub fn wakeAt(self: *const Line) ?u64 {
        return switch (self.state) {
            .off => self.retry_at_ms,
            .opening => self.ack_due_ms,
            .open, .unsupported => null,
        };
    }

    /// The only writer of `state`. A backoff reads the state it leaves before the final write.
    fn apply(self: *Line, move: State.Move, now_ms: u64, seed: u64) void {
        if (move.acked) self.acked_at_ms = now_ms;
        if (move.backoff) {
            const stable = self.state == .open and now_ms -| self.acked_at_ms >= stable_ms;
            self.failures = if (stable) 1 else self.failures +| 1;
            self.retry_at_ms = now_ms +| relist.jittered(relist.retryDelay(self.failures), seed);
        }
        if (move.reset) {
            self.failures = 0;
            self.retry_at_ms = 0;
        }
        self.state = move.state;
    }
};

fn foreign(named: ?u64, opens: u64) bool {
    const found = named orelse return false;
    return found != opens;
}

fn unsupportedRefusal(refusal: Refusal) bool {
    if (refusal.rpc_code == method_not_found) return true;
    const status = refusal.status orelse return false;
    return status == 404 or status == 405 or status == 501;
}

const all_states = [_]State{ .off, .opening, .open, .unsupported };

const events = [_]Event{
    .{ .acknowledged = .{ .subscription = 1, .tools = true } },
    .{ .acknowledged = .{ .subscription = 1, .tools = false } },
    .{ .acknowledged = .{ .subscription = null, .tools = true } },
    .{ .acknowledged = .{ .subscription = 9, .tools = true } },
    .{ .tools_changed = 1 },
    .{ .tools_changed = null },
    .{ .tools_changed = 9 },
    .ignored,
    .{ .ended = 1 },
    .{ .ended = 9 },
    .{ .refused = .{ .status = 404, .rpc_code = null } },
    .{ .refused = .{ .status = 405, .rpc_code = null } },
    .{ .refused = .{ .status = 501, .rpc_code = null } },
    .{ .refused = .{ .status = null, .rpc_code = -32601 } },
    .{ .refused = .{ .status = 401, .rpc_code = null } },
    .{ .refused = .{ .status = 503, .rpc_code = null } },
    .{ .refused = .{ .status = null, .rpc_code = -32000 } },
    .dropped,
    .timed_out,
};

const Row = struct { state: State, ask: bool = false, backoff: bool = false };

const table = [_][events.len]Row{
    .{
        .{ .state = .off }, .{ .state = .off }, .{ .state = .off }, .{ .state = .off },
        .{ .state = .off }, .{ .state = .off }, .{ .state = .off }, .{ .state = .off },
        .{ .state = .off }, .{ .state = .off }, .{ .state = .off }, .{ .state = .off },
        .{ .state = .off }, .{ .state = .off }, .{ .state = .off }, .{ .state = .off },
        .{ .state = .off }, .{ .state = .off }, .{ .state = .off },
    },
    .{
        .{ .state = .open, .ask = true },
        .{ .state = .unsupported },
        .{ .state = .open, .ask = true },
        .{ .state = .off, .backoff = true },
        .{ .state = .opening },
        .{ .state = .opening },
        .{ .state = .opening },
        .{ .state = .opening },
        .{ .state = .off, .backoff = true },
        .{ .state = .opening },
        .{ .state = .unsupported },
        .{ .state = .unsupported },
        .{ .state = .unsupported },
        .{ .state = .unsupported },
        .{ .state = .off, .backoff = true },
        .{ .state = .off, .backoff = true },
        .{ .state = .off, .backoff = true },
        .{ .state = .off, .backoff = true },
        .{ .state = .off, .backoff = true },
    },
    .{
        .{ .state = .open },
        .{ .state = .open },
        .{ .state = .open },
        .{ .state = .open },
        .{ .state = .open, .ask = true },
        .{ .state = .open, .ask = true },
        .{ .state = .open },
        .{ .state = .open },
        .{ .state = .off, .backoff = true },
        .{ .state = .open },
        .{ .state = .off, .backoff = true },
        .{ .state = .off, .backoff = true },
        .{ .state = .off, .backoff = true },
        .{ .state = .off, .backoff = true },
        .{ .state = .off, .backoff = true },
        .{ .state = .off, .backoff = true },
        .{ .state = .off, .backoff = true },
        .{ .state = .off, .backoff = true },
        .{ .state = .open },
    },
    .{
        .{ .state = .unsupported }, .{ .state = .unsupported }, .{ .state = .unsupported }, .{ .state = .unsupported },
        .{ .state = .unsupported }, .{ .state = .unsupported }, .{ .state = .unsupported }, .{ .state = .unsupported },
        .{ .state = .unsupported }, .{ .state = .unsupported }, .{ .state = .unsupported }, .{ .state = .unsupported },
        .{ .state = .unsupported }, .{ .state = .unsupported }, .{ .state = .unsupported }, .{ .state = .unsupported },
        .{ .state = .unsupported }, .{ .state = .unsupported }, .{ .state = .unsupported },
    },
};

fn lineIn(state: State) Line {
    return switch (state) {
        .off => .{ .state = .off, .opens = 1 },
        .opening => .{ .state = .opening, .opens = 1 },
        .open => .{ .state = .open, .opens = 1, .acked_at_ms = 0 },
        .unsupported => .{ .state = .unsupported, .opens = 1 },
    };
}

fn expectBackoff(line: *const Line, now_ms: u64, failures: u32) !void {
    try std.testing.expectEqual(failures, line.failures);
    const base = @min(@as(u64, 1_000) << @intCast(failures - 1), 300_000);
    const spread = @min(base / 10, 30_000);
    try std.testing.expect(line.retry_at_ms >= now_ms + base);
    try std.testing.expect(line.retry_at_ms <= now_ms + base + spread);
}

test "EXR-119 a listen line takes each state and event to its table row" {
    const now: u64 = 1_000;
    for (all_states, 0..) |state, row| {
        for (events, 0..) |event, column| {
            var line = lineIn(state);
            line.failures = 2;
            line.retry_at_ms = 900;
            const before = line;
            const want = table[row][column];
            errdefer std.debug.print("state {s} event {d}\n", .{ @tagName(state), column });
            const ask = line.step(event, now, 7);
            try std.testing.expectEqual(want.state, line.state);
            try std.testing.expectEqual(want.ask, ask);
            if (want.backoff) {
                try expectBackoff(&line, now, 3);
            } else {
                try std.testing.expectEqual(before.failures, line.failures);
                try std.testing.expectEqual(before.retry_at_ms, line.retry_at_ms);
            }
            if (!want.backoff and (state == .off or state == .unsupported)) {
                try std.testing.expectEqualDeep(before, line);
            }
        }
    }
}

test "EXR-119 coverage: every state and event tag has a row" {
    for (std.meta.tags(State)) |state| {
        var covered = false;
        for (all_states) |listed| covered = covered or listed == state;
        try std.testing.expect(covered);
    }
    for (std.meta.tags(std.meta.Tag(Event))) |tag| {
        var covered = false;
        for (events) |event| covered = covered or std.meta.activeTag(event) == tag;
        try std.testing.expect(covered);
    }
}

test "EXR-72 a reconnect is delayed by backoff with jitter, never zero, and a stable stream restarts at one second" {
    var seed: u64 = 0x9E37;
    var line: Line = .{};
    var now: u64 = 0;
    var failures: u32 = 0;
    for (0..40) |_| {
        seed = seed *% 6364136223846793005 +% 1442695040888963407;
        _ = line.begin(now);
        _ = line.step(.dropped, now, seed);
        failures += 1;
        const base = @min(@as(u64, 1_000) << @intCast(@min(failures, 32) - 1), 300_000);
        const delay = line.retry_at_ms - now;
        try std.testing.expect(delay > 0);
        try std.testing.expect(delay >= base);
        try std.testing.expect(delay <= base + @min(base / 10, 30_000));
        try std.testing.expectEqual(failures, line.failures);
        now = line.retry_at_ms;
    }

    var acked: Line = .{ .state = .open, .opens = 3, .failures = 9, .acked_at_ms = 0 };
    _ = acked.step(.dropped, stable_ms, 5);
    try expectBackoff(&acked, stable_ms, 1);

    var unstable: Line = .{ .state = .open, .opens = 3, .failures = 9, .acked_at_ms = 0 };
    _ = unstable.step(.dropped, stable_ms - 1, 5);
    try std.testing.expectEqual(@as(u32, 10), unstable.failures);
}

test "EXR-73 an unsupported listen stream stays off until reprobe, then may open again" {
    var line: Line = .{ .state = .unsupported, .opens = 4, .failures = 6, .retry_at_ms = 77 };
    for ([_]u64{ 0, 77, std.math.maxInt(u64) }) |now| {
        try std.testing.expect(!line.due(now));
        try std.testing.expectEqual(@as(?u64, null), line.wakeAt());
    }
    try std.testing.expect(!line.holdsStream());

    line.reprobe();
    try std.testing.expectEqual(State.off, line.state);
    try std.testing.expectEqual(@as(u32, 0), line.failures);
    try std.testing.expect(line.due(0));
    try std.testing.expectEqual(@as(?u64, 0), line.wakeAt());

    for (all_states) |state| {
        var other = lineIn(state);
        other.failures = 3;
        other.retry_at_ms = 500;
        const before = other;
        other.reprobe();
        if (state != .unsupported) try std.testing.expectEqualDeep(before, other);
        const once = other;
        other.reprobe();
        try std.testing.expectEqualDeep(once, other);
    }
}

test "EXR-74 a closed line's wakeAt is its reopen time, and it is due only then" {
    var line: Line = .{};
    try std.testing.expectEqual(@as(?u64, 0), line.wakeAt());
    try std.testing.expect(line.due(0));
    _ = line.begin(0);
    try std.testing.expect(!line.due(std.math.maxInt(u64)));
    _ = line.step(.dropped, 1_000, 2);
    const at = line.retry_at_ms;
    try std.testing.expectEqual(@as(?u64, at), line.wakeAt());
    try std.testing.expect(!line.due(at - 1));
    try std.testing.expect(line.due(at));
}

test "EXR-75 a notice naming another subscription on an open stream changes nothing, and an unnamed one counts" {
    var line: Line = .{ .state = .open, .opens = 2, .acked_at_ms = 0 };
    try std.testing.expectEqual(false, line.step(.{ .tools_changed = 1 }, 5, 1));
    try std.testing.expectEqual(false, line.step(.{ .ended = 1 }, 5, 1));
    try std.testing.expectEqual(State.open, line.state);
    try std.testing.expectEqual(true, line.step(.{ .tools_changed = null }, 5, 1));
    try std.testing.expectEqual(true, line.step(.{ .tools_changed = 2 }, 5, 1));
}

test "EXR-79 every backoff cell counts one failure or restarts at one, and its retry lies within the jitter bounds" {
    const cells = [_]struct { event: Event, opening: bool }{
        .{ .event = .dropped, .opening = true },
        .{ .event = .{ .ended = 1 }, .opening = true },
        .{ .event = .{ .refused = .{ .status = 401, .rpc_code = null } }, .opening = true },
        .{ .event = .{ .refused = .{ .status = 503, .rpc_code = null } }, .opening = true },
        .{ .event = .{ .refused = .{ .status = null, .rpc_code = -32000 } }, .opening = true },
        .{ .event = .timed_out, .opening = true },
        .{ .event = .{ .acknowledged = .{ .subscription = 9, .tools = true } }, .opening = true },
        .{ .event = .dropped, .opening = false },
        .{ .event = .{ .ended = 1 }, .opening = false },
        .{ .event = .{ .refused = .{ .status = 401, .rpc_code = null } }, .opening = false },
        .{ .event = .{ .refused = .{ .status = 503, .rpc_code = null } }, .opening = false },
        .{ .event = .{ .refused = .{ .status = null, .rpc_code = -32000 } }, .opening = false },
    };
    const starts = [_]struct { state: State, acked_at_ms: u64, at_ms: u64 }{
        .{ .state = .opening, .acked_at_ms = 0, .at_ms = 1_000 },
        .{ .state = .open, .acked_at_ms = 0, .at_ms = stable_ms - 1 },
        .{ .state = .open, .acked_at_ms = 0, .at_ms = stable_ms },
    };
    for (cells) |cell| for (starts, 0..) |start, index| {
        if (cell.opening and start.state == .open) continue;
        if (!cell.opening and start.state == .opening) continue;
        for ([_]u32{ 0, 3 }) |before| {
            var line: Line = .{ .state = start.state, .opens = 1, .acked_at_ms = start.acked_at_ms, .failures = before };
            const stable = start.state == .open and start.at_ms -| start.acked_at_ms >= stable_ms;
            errdefer std.debug.print("cell {s} start {d} failures {d}\n", .{ @tagName(cell.event), index, before });
            try std.testing.expect(!line.step(cell.event, start.at_ms, 11));
            try std.testing.expectEqual(State.off, line.state);
            const want: u32 = if (stable) 1 else before + 1;
            try expectBackoff(&line, start.at_ms, want);
        }
    };
}

test "EXR-80 an opening line times out at its ack deadline and backs off, and wakeAt reports that deadline" {
    var line: Line = .{};
    _ = line.begin(1_000);
    try std.testing.expectEqual(@as(?u64, 1_000 + ack_deadline_ms), line.wakeAt());
    try std.testing.expect(!line.due(1_000 + ack_deadline_ms));

    try std.testing.expect(!line.step(.timed_out, 1_000 + ack_deadline_ms - 1, 3));
    try std.testing.expectEqual(State.opening, line.state);

    try std.testing.expect(!line.step(.timed_out, 1_000 + ack_deadline_ms, 3));
    try std.testing.expectEqual(State.off, line.state);
    try expectBackoff(&line, 1_000 + ack_deadline_ms, 1);
    try std.testing.expectEqual(@as(?u64, line.retry_at_ms), line.wakeAt());

    var acked: Line = .{};
    _ = acked.begin(0);
    try std.testing.expect(acked.step(.{ .acknowledged = .{ .subscription = 1, .tools = true } }, ack_deadline_ms - 1, 3));
    try std.testing.expectEqual(@as(?u64, null), acked.wakeAt());
}

test "EXR-81 a listen line holds its stream exactly while it is opening or open" {
    const holds = [_]bool{ false, true, true, false };
    for (all_states, holds) |state, want| {
        const line = lineIn(state);
        try std.testing.expectEqual(want, line.holdsStream());
    }
}
