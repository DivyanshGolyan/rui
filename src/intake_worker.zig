const std = @import("std");
const intake_transitions = @import("intake_transitions.zig");

const Exchange = intake_transitions.Exchange;

pub const Job = enum { receive, prepare, fill, cleanup };

pub const Finished = struct {
    state: Exchange.State,
    job: Job,
    failure: ?anyerror,
    outcome: Exchange.Event,
    now_ns: i128,
    deadline: i128,

    pub const Collected = union(enum) {
        refuse: anyerror,
        fill_failed: anyerror,
        settle: Settled,
    };

    pub const Settled = struct { state: ?Exchange.State, job: Job, deadline: i128 };

    pub fn collect(finished: Finished) Collected {
        if (finished.failure) |err| {
            if (finished.job != .fill) return .{ .refuse = err };
            return .{ .fill_failed = err };
        }
        const reached = Exchange.next(finished.state, finished.outcome);
        var settled: Settled = .{ .state = reached, .job = finished.job, .deadline = finished.deadline };
        if (finished.job != .receive) return .{ .settle = settled };
        switch (reached orelse return .{ .settle = settled }) {
            .ready => settled.job = .prepare,
            .body => settled.deadline = finished.now_ns + Exchange.body_inactivity_ns,
            .header, .working, .parked, .returned, .reply, .retired, .closed => {},
        }
        return .{ .settle = settled };
    }
};

pub const Claim = struct {
    control: bool,
    state: Exchange.State,
    cleanup_retry_at: i128,
    atomic_only: bool,

    pub fn claimable(claim: Claim, control_lane: bool, now_ns: i128) bool {
        if (claim.control != control_lane) return false;
        return switch (claim.state) {
            .retired => now_ns >= claim.cleanup_retry_at,
            .ready => !claim.atomic_only,
            .returned => true,
            .header, .body, .working, .parked, .reply, .closed => false,
        };
    }
};

test "a finished worker refuses a failed exchange, hands a failed fill back to retire, settles its outcome, and moves a received body on" {
    const Collected = Finished.Collected;
    const now: i128 = 1_000;
    const held: i128 = 77;
    const Row = struct { state: Exchange.State = .working, job: Job, failure: ?anyerror = null, outcome: Exchange.Event = .worked, want: Collected };
    for ([_]Row{
        .{ .job = .receive, .failure = error.ReadFailed, .want = .{ .refuse = error.ReadFailed } },
        .{ .job = .prepare, .failure = error.OutOfMemory, .want = .{ .refuse = error.OutOfMemory } },
        .{ .job = .cleanup, .failure = error.CanonicalStoreFailure, .want = .{ .refuse = error.CanonicalStoreFailure } },
        .{ .job = .fill, .failure = error.ReadFailed, .want = .{ .fill_failed = error.ReadFailed } },
        .{ .job = .fill, .failure = error.CanonicalStoreFailure, .outcome = .retire, .want = .{ .fill_failed = error.CanonicalStoreFailure } },
        .{ .job = .receive, .outcome = .body_complete, .want = .{ .settle = .{ .state = .ready, .job = .prepare, .deadline = held } } },
        .{ .job = .receive, .outcome = .body_partial, .want = .{ .settle = .{ .state = .body, .job = .receive, .deadline = now + Exchange.body_inactivity_ns } } },
        .{ .job = .receive, .outcome = .retire, .want = .{ .settle = .{ .state = .retired, .job = .receive, .deadline = held } } },
        .{ .state = .closed, .job = .receive, .outcome = .body_complete, .want = .{ .settle = .{ .state = null, .job = .receive, .deadline = held } } },
        .{ .job = .prepare, .outcome = .park, .want = .{ .settle = .{ .state = .parked, .job = .prepare, .deadline = held } } },
        .{ .job = .prepare, .outcome = .worked, .want = .{ .settle = .{ .state = .reply, .job = .prepare, .deadline = held } } },
        .{ .job = .fill, .outcome = .worked, .want = .{ .settle = .{ .state = .reply, .job = .fill, .deadline = held } } },
        .{ .job = .cleanup, .outcome = .cleaned, .want = .{ .settle = .{ .state = .closed, .job = .cleanup, .deadline = held } } },
        .{ .job = .cleanup, .outcome = .retire, .want = .{ .settle = .{ .state = .retired, .job = .cleanup, .deadline = held } } },
    }) |row| {
        const finished: Finished = .{ .state = row.state, .job = row.job, .failure = row.failure, .outcome = row.outcome, .now_ns = now, .deadline = held };
        const got = finished.collect();
        try std.testing.expectEqual(std.meta.activeTag(row.want), std.meta.activeTag(got));
        switch (row.want) {
            .refuse => |err| try std.testing.expectEqual(err, got.refuse),
            .fill_failed => |err| try std.testing.expectEqual(err, got.fill_failed),
            .settle => |settled| {
                try std.testing.expectEqual(settled.state, got.settle.state);
                try std.testing.expectEqual(settled.job, got.settle.job);
                try std.testing.expectEqual(settled.deadline, got.settle.deadline);
            },
        }
    }
}

test "a worker claims only its own lane's exchanges: a retired one once its cleanup retry is due, or a ready one whose route is not atomic-only" {
    const Row = struct { control: bool = false, lane: bool = false, state: Exchange.State, retry_at: i128 = 0, atomic_only: bool = false, want: bool };
    const now: i128 = 500;
    for ([_]Row{
        .{ .state = .ready, .want = true },
        .{ .control = true, .lane = true, .state = .ready, .want = true },
        .{ .control = true, .state = .ready, .want = false },
        .{ .lane = true, .state = .ready, .want = false },
        .{ .state = .ready, .atomic_only = true, .want = false },
        .{ .state = .retired, .retry_at = now, .want = true },
        .{ .state = .retired, .retry_at = now + 1, .want = false },
        .{ .control = true, .state = .retired, .want = false },
        .{ .state = .retired, .atomic_only = true, .want = true },
        .{ .state = .header, .want = false },
        .{ .state = .body, .want = false },
        .{ .state = .working, .want = false },
        .{ .state = .parked, .want = false },
        .{ .state = .returned, .want = true },
        .{ .state = .reply, .want = false },
        .{ .state = .closed, .want = false },
    }) |row| {
        const claim: Claim = .{ .control = row.control, .state = row.state, .cleanup_retry_at = row.retry_at, .atomic_only = row.atomic_only };
        try std.testing.expectEqual(row.want, claim.claimable(row.lane, now));
    }
}
