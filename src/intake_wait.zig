const std = @import("std");
const poll_timeout = @import("poll_timeout.zig");
const State = @import("intake_transitions.zig").Exchange.State;

pub const Wait = struct {
    pub const never: i128 = std.math.maxInt(i128);
    pub const ns_per_ms: i128 = 1_000_000;
    pub const idle_ns: i128 = 1_000 * ns_per_ms;

    pub const Reply = union(enum) { retire, fill, write: i128, wait: i128 };
    pub const Act = enum { idle, read, write, expire, prepare, reply_done, fill };

    pub const Facts = struct {
        state: State,
        at: i128,
        deadline: i128,
        atomic_only: bool = false,
        reply: ?Reply = null,
    };

    act: Act,
    wake_at: i128 = never,

    pub fn of(facts: Facts) Wait {
        const now = facts.at;
        return switch (facts.state) {
            .header, .body => if (now >= facts.deadline) .{ .act = .expire, .wake_at = now } else .{ .act = .read, .wake_at = facts.deadline },
            .ready => if (facts.atomic_only) .{ .act = .prepare, .wake_at = now } else .{ .act = .idle },
            .reply => switch (facts.reply orelse .retire) {
                .retire => .{ .act = .reply_done, .wake_at = now },
                .fill => .{ .act = .fill },
                .write => |deadline| .{ .act = .write, .wake_at = deadline },
                .wait => |until| .{ .act = .idle, .wake_at = until },
            },
            .working, .parked, .returned, .retired, .closed => .{ .act = .idle },
        };
    }

    pub const Start = struct { listen: bool, wake_at: i128 };

    pub fn start(now: i128, listener_open: bool, accept_retry_at: i128) Start {
        if (!listener_open) return .{ .listen = false, .wake_at = now + idle_ns };
        if (now < accept_retry_at) return .{ .listen = false, .wake_at = @min(now + idle_ns, accept_retry_at) };
        return .{ .listen = true, .wake_at = now + idle_ns };
    }

    pub fn cleanup(state: State, cleanup_retry_at: i128, now: i128) i128 {
        if (state == .working or state == .parked) return never;
        if (cleanup_retry_at > now) return cleanup_retry_at;
        return if (state == .closed) now else never;
    }

    pub fn millis(wake_at: i128, now: i128) i32 {
        return poll_timeout.milliseconds(if (wake_at == never) null else wake_at, now, null) orelse 0;
    }

    pub const After = enum { finish, accept, again };

    pub const Turn = struct {
        listener_open: bool,
        listener_ready: bool,
        exchanges: usize,
        lines: usize,
    };

    pub fn after(turn: Turn) After {
        if (!turn.listener_open) return if (turn.exchanges == 0 and turn.lines == 0) .finish else .again;
        return if (turn.listener_ready) .accept else .again;
    }
};

test "an exchange polls its socket until its deadline, expires past it, prepares an atomic route at once, and follows its reply's next step" {
    const now: i128 = 1_000;
    const Row = struct { state: State, deadline: i128 = 0, atomic_only: bool = false, reply: ?Wait.Reply = null, want: Wait };
    for ([_]Row{
        .{ .state = .header, .deadline = now + 5, .want = .{ .act = .read, .wake_at = now + 5 } },
        .{ .state = .body, .deadline = now + 1, .want = .{ .act = .read, .wake_at = now + 1 } },
        .{ .state = .header, .deadline = now, .want = .{ .act = .expire, .wake_at = now } },
        .{ .state = .body, .deadline = now - 1, .want = .{ .act = .expire, .wake_at = now } },
        .{ .state = .header, .deadline = now - 1, .atomic_only = true, .reply = .fill, .want = .{ .act = .expire, .wake_at = now } },
        .{ .state = .ready, .atomic_only = true, .want = .{ .act = .prepare, .wake_at = now } },
        .{ .state = .ready, .want = .{ .act = .idle } },
        .{ .state = .ready, .reply = .retire, .want = .{ .act = .idle } },
        .{ .state = .reply, .want = .{ .act = .reply_done, .wake_at = now } },
        .{ .state = .reply, .reply = .retire, .want = .{ .act = .reply_done, .wake_at = now } },
        .{ .state = .reply, .reply = .fill, .want = .{ .act = .fill } },
        .{ .state = .reply, .reply = .{ .write = now + 7 }, .want = .{ .act = .write, .wake_at = now + 7 } },
        .{ .state = .reply, .reply = .{ .wait = now + 3 }, .want = .{ .act = .idle, .wake_at = now + 3 } },
        .{ .state = .reply, .atomic_only = true, .deadline = now - 1, .reply = .fill, .want = .{ .act = .fill } },
        .{ .state = .parked, .deadline = now - 1, .want = .{ .act = .idle } },
        .{ .state = .working, .deadline = now - 1, .atomic_only = true, .reply = .retire, .want = .{ .act = .idle } },
        .{ .state = .retired, .deadline = now - 1, .atomic_only = true, .reply = .retire, .want = .{ .act = .idle } },
        .{ .state = .closed, .deadline = now - 1, .atomic_only = true, .reply = .retire, .want = .{ .act = .idle } },
    }) |row| try std.testing.expectEqual(row.want, Wait.of(.{ .state = row.state, .at = now, .deadline = row.deadline, .atomic_only = row.atomic_only, .reply = row.reply }));
}

test "intake waits at most a second, polls its listener unless closed or backing off, and wakes for a cleanup retry or a closed exchange" {
    const now: i128 = 10 * Wait.idle_ns;
    const second = Wait.idle_ns;
    const StartRow = struct { open: bool, retry_at: i128, want: Wait.Start };
    for ([_]StartRow{
        .{ .open = true, .retry_at = 0, .want = .{ .listen = true, .wake_at = now + second } },
        .{ .open = true, .retry_at = now, .want = .{ .listen = true, .wake_at = now + second } },
        .{ .open = true, .retry_at = now + 100, .want = .{ .listen = false, .wake_at = now + 100 } },
        .{ .open = true, .retry_at = now + 2 * second, .want = .{ .listen = false, .wake_at = now + second } },
        .{ .open = false, .retry_at = now + 100, .want = .{ .listen = false, .wake_at = now + second } },
        .{ .open = false, .retry_at = 0, .want = .{ .listen = false, .wake_at = now + second } },
    }) |row| try std.testing.expectEqual(row.want, Wait.start(now, row.open, row.retry_at));

    const CleanupRow = struct { state: State, retry_at: i128, want: i128 };
    for ([_]CleanupRow{
        .{ .state = .parked, .retry_at = now + 5, .want = Wait.never },
        .{ .state = .working, .retry_at = now + 5, .want = Wait.never },
        .{ .state = .retired, .retry_at = now + 5, .want = now + 5 },
        .{ .state = .closed, .retry_at = now + 5, .want = now + 5 },
        .{ .state = .closed, .retry_at = now, .want = now },
        .{ .state = .closed, .retry_at = 0, .want = now },
        .{ .state = .retired, .retry_at = now, .want = Wait.never },
        .{ .state = .header, .retry_at = 0, .want = Wait.never },
        .{ .state = .reply, .retry_at = now + 1, .want = now + 1 },
    }) |row| try std.testing.expectEqual(row.want, Wait.cleanup(row.state, row.retry_at, now));

    const MillisRow = struct { wake_at: i128, want: i32 };
    for ([_]MillisRow{
        .{ .wake_at = now - second, .want = 0 },
        .{ .wake_at = now, .want = 0 },
        .{ .wake_at = now + 1, .want = 1 },
        .{ .wake_at = now + Wait.ns_per_ms, .want = 1 },
        .{ .wake_at = now + Wait.ns_per_ms + 1, .want = 2 },
        .{ .wake_at = now + second, .want = 1000 },
        .{ .wake_at = Wait.never, .want = -1 },
    }) |row| try std.testing.expectEqual(row.want, Wait.millis(row.wake_at, now));
}

test "intake finishes once its listener is closed and no exchange or line is left, and accepts only on a ready open listener" {
    const Row = struct { open: bool, ready: bool = false, exchanges: usize = 0, lines: usize = 0, want: Wait.After };
    for ([_]Row{
        .{ .open = false, .want = .finish },
        .{ .open = false, .ready = true, .want = .finish },
        .{ .open = false, .exchanges = 1, .want = .again },
        .{ .open = false, .lines = 1, .want = .again },
        .{ .open = false, .ready = true, .exchanges = 2, .lines = 3, .want = .again },
        .{ .open = true, .want = .again },
        .{ .open = true, .ready = true, .want = .accept },
        .{ .open = true, .ready = true, .exchanges = 4, .lines = 1, .want = .accept },
        .{ .open = true, .exchanges = 4, .want = .again },
    }) |row| try std.testing.expectEqual(row.want, Wait.after(.{ .listener_open = row.open, .listener_ready = row.ready, .exchanges = row.exchanges, .lines = row.lines }));
}
