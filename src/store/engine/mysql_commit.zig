const std = @import("std");

pub const Owner = struct { epoch: u64, commit_seq: u64 };

pub const Failure = enum { connection_lost, commit_outcome_unknown, ownership_lost, other };

pub const Lost = enum { connection_lost, commit_outcome_unknown };
pub const LostDecision = struct { failure: Lost, rerunnable: bool };

pub fn lost(committing: bool, armed: bool) LostDecision {
    return .{ .failure = if (committing) .commit_outcome_unknown else .connection_lost, .rerunnable = armed };
}

pub const Settled = enum { saved, not_saved, ownership_lost };

pub fn settle(ours: Owner, theirs: Owner) Settled {
    if (theirs.epoch != ours.epoch) return .ownership_lost;
    if (theirs.commit_seq == ours.commit_seq + 1) return .saved;
    if (theirs.commit_seq == ours.commit_seq) return .not_saved;
    return .ownership_lost;
}

pub const Facts = struct { armed: bool, rerunnable: bool, login: bool, failure: ?Failure };

pub fn defers(f: Facts) bool {
    return f.armed and f.rerunnable and f.login and f.failure == .connection_lost;
}

pub const Recover = enum { no, reconnect, rerun };

pub fn recover(f: Facts, replaced: bool) Recover {
    if (!f.rerunnable or !f.login or f.failure != .connection_lost) return .no;
    return if (replaced) .rerun else .reconnect;
}

/// Whether a lost connection can be reconnected and its unsaved transaction given up instead of
/// fencing the Store: any loss whose outcome is known to be "nothing landed past what we last
/// saw", with a login to reconnect with. The Host then redoes the lost work from the Store.
/// An unknown COMMIT outcome is settled first (`settle`), so it reaches here only as not saved.
pub fn rewinds(f: Facts) bool {
    return f.login and f.failure == .connection_lost;
}

pub fn rerunAfter(ours: Owner, theirs: Owner) bool {
    return theirs.epoch == ours.epoch and theirs.commit_seq == ours.commit_seq;
}

test "SH-101 a lost COMMIT is saved, not saved or no longer ours by the owner row alone" {
    for ([_]bool{ false, true }) |committing| {
        for ([_]bool{ false, true }) |armed| {
            const got = lost(committing, armed);
            try std.testing.expectEqual(if (committing) Lost.commit_outcome_unknown else Lost.connection_lost, got.failure);
            try std.testing.expectEqual(armed, got.rerunnable);
        }
    }

    const other_epoch: [4]Settled = @splat(.ownership_lost);
    const same_epoch = [4]Settled{ .ownership_lost, .not_saved, .saved, .ownership_lost };
    const expected = [4][4]Settled{ other_epoch, same_epoch, other_epoch, other_epoch };
    var tally: [3]usize = @splat(0);
    for (0..4) |ours_epoch| {
        for (0..4) |ours_seq| {
            const ours: Owner = .{ .epoch = 4 + ours_epoch, .commit_seq = 8 + ours_seq };
            for (0..4) |epoch_offset| {
                for (0..4) |seq_offset| {
                    const theirs: Owner = .{ .epoch = ours.epoch + epoch_offset - 1, .commit_seq = ours.commit_seq + seq_offset - 1 };
                    const got = settle(ours, theirs);
                    try std.testing.expectEqual(expected[epoch_offset][seq_offset], got);
                    tally[@backingInt(got)] += 1;
                }
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 16), tally[@backingInt(Settled.saved)]);
    try std.testing.expectEqual(@as(usize, 16), tally[@backingInt(Settled.not_saved)]);
    try std.testing.expectEqual(@as(usize, 224), tally[@backingInt(Settled.ownership_lost)]);
}

test "SH-102 a lost batch runs again only while unsaved and still ours, and once" {
    const failures = [_]?Failure{ null, .connection_lost, .commit_outcome_unknown, .ownership_lost, .other };
    const ours: Owner = .{ .epoch = 5, .commit_seq = 9 };

    var deferred: usize = 0;
    var runs_again: usize = 0;
    for ([_]bool{ false, true }) |armed| {
        for ([_]bool{ false, true }) |rerunnable| {
            for ([_]bool{ false, true }) |login| {
                for (failures) |failure| {
                    for ([_]bool{ false, true }) |replaced| {
                        const facts: Facts = .{ .armed = armed, .rerunnable = rerunnable, .login = login, .failure = failure };
                        const want_defer = armed and rerunnable and login and failure == .connection_lost;
                        try std.testing.expectEqual(want_defer, defers(facts));
                        if (want_defer) deferred += 1;

                        const want: Recover = if (!rerunnable or !login or failure != .connection_lost) .no else if (replaced) .rerun else .reconnect;
                        try std.testing.expectEqual(want, recover(facts, replaced));

                        for (0..4) |epoch_offset| {
                            for (0..4) |seq_offset| {
                                const theirs: Owner = .{ .epoch = 4 + epoch_offset, .commit_seq = 8 + seq_offset };
                                const same = theirs.epoch == ours.epoch and theirs.commit_seq == ours.commit_seq;
                                const want_runs = switch (want) {
                                    .no => false,
                                    .rerun => true,
                                    .reconnect => same,
                                };
                                const got = switch (recover(facts, replaced)) {
                                    .no => false,
                                    .rerun => true,
                                    .reconnect => rerunAfter(ours, theirs),
                                };
                                try std.testing.expectEqual(want_runs, got);
                                if (got) runs_again += 1;
                            }
                        }
                    }
                }
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 2), deferred);
    try std.testing.expectEqual(@as(usize, 34), runs_again);

    const first = lost(false, true);
    try std.testing.expectEqual(Lost.connection_lost, first.failure);
    try std.testing.expect(first.rerunnable);
    var facts: Facts = .{ .armed = false, .rerunnable = first.rerunnable, .login = true, .failure = .connection_lost };
    try std.testing.expect(!defers(facts));
    try std.testing.expectEqual(Recover.reconnect, recover(facts, false));
    try std.testing.expect(rerunAfter(ours, ours));

    const second = lost(false, false);
    facts = .{ .armed = false, .rerunnable = second.rerunnable, .login = true, .failure = .connection_lost };
    try std.testing.expect(!second.rerunnable);
    try std.testing.expectEqual(Recover.no, recover(facts, false));
    try std.testing.expectEqual(Recover.no, recover(facts, true));
}

test "SH-203 a lost connection is given up and redone exactly when nothing past our last COMMIT can have landed" {
    const failures = [_]?Failure{ null, .connection_lost, .commit_outcome_unknown, .ownership_lost, .other };
    var rewound: usize = 0;
    for ([_]bool{ false, true }) |armed| for ([_]bool{ false, true }) |rerunnable| for ([_]bool{ false, true }) |login| for (failures) |failure| {
        const facts: Facts = .{ .armed = armed, .rerunnable = rerunnable, .login = login, .failure = failure };
        const want = login and failure == .connection_lost;
        try std.testing.expectEqual(want, rewinds(facts));
        if (want) rewound += 1;
        // A batch the queue can run again is run again, which a rewind never contradicts: both
        // need a lost connection and a login, and the rerun is decided first.
        if (defers(facts)) try std.testing.expect(rewinds(facts));
    };
    try std.testing.expectEqual(@as(usize, 4), rewound);
    // Only an owner row unchanged since our last COMMIT lets the rewound transaction be redone.
    const ours: Owner = .{ .epoch = 5, .commit_seq = 9 };
    try std.testing.expect(rerunAfter(ours, ours));
    try std.testing.expect(!rerunAfter(ours, .{ .epoch = 5, .commit_seq = 10 }));
    try std.testing.expect(!rerunAfter(ours, .{ .epoch = 6, .commit_seq = 9 }));
}
