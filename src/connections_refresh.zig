const std = @import("std");

pub const refresh_seconds = 5;

pub const State = struct {
    asked_at: ?u64 = null,

    pub fn deadline(self: State, now: u64) ?u64 {
        const asked = self.asked_at orelse return null;
        if (now < asked) return now;
        if (asked > std.math.maxInt(u64) - refresh_seconds) return null;
        return asked + refresh_seconds;
    }
};

pub const Event = union(enum) {
    opened: u64,
    tick: u64,
};

pub const Step = struct { state: State, ask: bool };

pub fn step(state: State, event: Event) Step {
    switch (event) {
        .opened => |now| return .{ .state = .{ .asked_at = now }, .ask = true },
        .tick => |now| {
            const due = state.deadline(now) orelse return .{ .state = state, .ask = false };
            if (now < due) return .{ .state = state, .ask = false };
            return .{ .state = .{ .asked_at = now }, .ask = true };
        },
    }
}

pub fn redraw(drawn: ?u64, held: ?u64) bool {
    return drawn != held;
}

test "SUI-188 the open Connections reference asks on opening and every five seconds after, never before opening, and redraws exactly when its reading changes" {
    const opened_at = [_]?u64{ null, 0, 1, 4, 5, 6, 10, 100, std.math.maxInt(u64) - 3, std.math.maxInt(u64) };
    const clocks = [_]u64{ 0, 1, 3, 4, 5, 6, 9, 10, 11, 15, 100, 104, 105, 106, std.math.maxInt(u64) - 1, std.math.maxInt(u64) };
    for (opened_at) |asked| for (clocks) |now| {
        const state: State = .{ .asked_at = asked };
        const opened = step(state, .{ .opened = now });
        try std.testing.expect(opened.ask);
        try std.testing.expectEqual(State{ .asked_at = now }, opened.state);
        const due = if (asked) |value| now < value or now - value >= 5 else false;
        const ticked = step(state, .{ .tick = now });
        try std.testing.expectEqual(due, ticked.ask);
        try std.testing.expectEqual(if (due) State{ .asked_at = now } else state, ticked.state);
    };
    var state: State = step(.{}, .{ .opened = 10 }).state;
    for ([_]struct { u64, bool }{ .{ 14, false }, .{ 15, true }, .{ 19, false }, .{ 20, true } }) |tick| {
        const next = step(state, .{ .tick = tick[0] });
        try std.testing.expectEqual(tick[1], next.ask);
        state = next.state;
    }
    const readings = [_]?u64{ null, 0, 5, 6 };
    for (readings) |drawn| for (readings) |held| try std.testing.expectEqual(drawn != held, redraw(drawn, held));
}
