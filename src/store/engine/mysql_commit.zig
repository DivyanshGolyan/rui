const std = @import("std");

pub const Owner = struct { epoch: u64, commit_seq: u64 };

pub const Failure = enum { connection_lost, commit_outcome_unknown, ownership_lost, group_rolled_back, other };

pub const Lost = enum { connection_lost, commit_outcome_unknown, after_commit };
pub const LostDecision = struct { failure: Lost, rerunnable: bool };
pub const Commit = enum { open, sent, stood };

pub fn lost(commit: Commit, armed: bool) LostDecision {
    return switch (commit) {
        .open => .{ .failure = .connection_lost, .rerunnable = armed },
        .sent => .{ .failure = .commit_outcome_unknown, .rerunnable = armed },
        .stood => .{ .failure = .after_commit, .rerunnable = false },
    };
}

const Settled = enum { saved, not_saved, ownership_lost };

fn settle(ours: Owner, theirs: Owner) Settled {
    if (theirs.epoch != ours.epoch) return .ownership_lost;
    if (theirs.commit_seq -| ours.commit_seq == 1) return .saved;
    if (theirs.commit_seq == ours.commit_seq) return .not_saved;
    return .ownership_lost;
}

pub const Facts = struct { armed: bool, rerunnable: bool, login: bool, failure: ?Failure };

fn canRerun(f: Facts) bool {
    return f.rerunnable and f.login and f.failure == .connection_lost;
}

pub fn defers(f: Facts) bool {
    return f.armed and canRerun(f);
}

pub const Recover = enum { no, reconnect, rerun };

pub fn recover(f: Facts, replaced: bool) Recover {
    if (!canRerun(f)) return .no;
    return if (replaced) .rerun else .reconnect;
}

pub fn rewind(f: Facts, replaced: bool) Recover {
    if (!f.login) return .no;
    return switch (f.failure orelse return .no) {
        .group_rolled_back => .rerun,
        .connection_lost => if (replaced) .rerun else .reconnect,
        else => .no,
    };
}

pub const Target = enum { open, sent, stood, discarded };
pub const Proof = enum { saved, discard, abandoned };

pub fn prove(commit: Target, ours: Owner, theirs: Owner) ?Proof {
    return switch (settle(ours, theirs)) {
        .ownership_lost => null,
        .saved => if (commit == .sent) .saved else null,
        .not_saved => if (commit == .stood) .saved else .discard,
    };
}

test "lane recovery accepts a successor only for an unanswered COMMIT" {
    const ours: Owner = .{ .epoch = 4, .commit_seq = 8 };
    for ([_]Target{ .open, .sent, .stood, .discarded }, [_]?Proof{ .discard, .discard, .saved, .discard }, [_]?Proof{ null, .saved, null, null }) |phase, same, successor| {
        try std.testing.expectEqual(same, prove(phase, ours, ours));
        try std.testing.expectEqual(successor, prove(phase, ours, .{ .epoch = 4, .commit_seq = 9 }));
        try std.testing.expectEqual(null, prove(phase, ours, .{ .epoch = 5, .commit_seq = 8 }));
        try std.testing.expectEqual(null, prove(phase, ours, .{ .epoch = 4, .commit_seq = 10 }));
    }
}

pub const Tail = enum {
    whole,
    lost,
    dropped,

    pub const Event = enum { sent, lost_after_answer, proved };

    pub fn on(tail: Tail, event: Event, lanes: u8) Tail {
        return switch (event) {
            .sent => .whole,
            .lost_after_answer => if (tailRecovers(lanes)) .lost else tail,
            .proved => if (tail == .lost) .dropped else tail,
        };
    }

    pub fn excuses(tail: Tail, failure: anyerror) bool {
        return tail == .dropped and failure == error.FailedAfterCommit;
    }
};

pub fn tailRecovers(lanes: u8) bool {
    return lanes > 1;
}

test "SH-101 a lost COMMIT is saved, not saved or no longer ours by the owner row alone" {
    for ([_]Commit{ .open, .sent, .stood }) |commit| {
        for ([_]bool{ false, true }) |armed| {
            const got = lost(commit, armed);
            const want: Lost = switch (commit) {
                .open => .connection_lost,
                .sent => .commit_outcome_unknown,
                .stood => .after_commit,
            };
            try std.testing.expectEqual(want, got.failure);
            try std.testing.expectEqual(armed and commit != .stood, got.rerunnable);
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

test "SH-101 commit sequences stop at the maximum without wrapping" {
    const last: Owner = .{ .epoch = 5, .commit_seq = std.math.maxInt(u64) };
    const previous: Owner = .{ .epoch = 5, .commit_seq = last.commit_seq - 1 };
    const zero: Owner = .{ .epoch = 5, .commit_seq = 0 };
    try std.testing.expectEqual(Settled.saved, settle(previous, last));
    try std.testing.expectEqual(Settled.not_saved, settle(last, last));
    try std.testing.expectEqual(Settled.ownership_lost, settle(last, zero));
}

test "SH-102 a lost batch runs again only while unsaved and still ours, and once" {
    const failures = [_]?Failure{ null, .connection_lost, .commit_outcome_unknown, .ownership_lost, .group_rolled_back, .other };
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
                                    .reconnect => prove(.open, ours, theirs) == .discard,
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

    const first = lost(.open, true);
    try std.testing.expectEqual(Lost.connection_lost, first.failure);
    try std.testing.expect(first.rerunnable);
    var facts: Facts = .{ .armed = false, .rerunnable = first.rerunnable, .login = true, .failure = .connection_lost };
    try std.testing.expect(!defers(facts));
    try std.testing.expectEqual(Recover.reconnect, recover(facts, false));
    try std.testing.expect(prove(.open, ours, ours) == .discard);

    const second = lost(.open, false);
    facts = .{ .armed = false, .rerunnable = second.rerunnable, .login = true, .failure = .connection_lost };
    try std.testing.expect(!second.rerunnable);
    try std.testing.expectEqual(Recover.no, recover(facts, false));
    try std.testing.expectEqual(Recover.no, recover(facts, true));
}

test "SH-203 a lost connection or a group rolled back is given up and redone exactly when nothing past our last COMMIT can have landed, on the same connection only after a rollback or a replacement" {
    const failures = [_]?Failure{ null, .connection_lost, .commit_outcome_unknown, .ownership_lost, .group_rolled_back, .other };
    var rewound: usize = 0;
    for ([_]bool{ false, true }) |armed| for ([_]bool{ false, true }) |rerunnable| for ([_]bool{ false, true }) |login| for (failures) |failure| {
        const facts: Facts = .{ .armed = armed, .rerunnable = rerunnable, .login = login, .failure = failure };
        const want = login and (failure == .connection_lost or failure == .group_rolled_back);
        if (want) rewound += 1;
        if (defers(facts)) try std.testing.expect(rewind(facts, false) == .reconnect);
        for ([_]bool{ false, true }) |replaced| {
            const expected: Recover = if (!want) .no else if (replaced or failure == .group_rolled_back) .rerun else .reconnect;
            try std.testing.expectEqual(expected, rewind(facts, replaced));
        }
    };
    try std.testing.expectEqual(@as(usize, 8), rewound);
    const ours: Owner = .{ .epoch = 5, .commit_seq = 9 };
    try std.testing.expect(prove(.open, ours, ours) == .discard);
    try std.testing.expect(prove(.open, ours, .{ .epoch = 5, .commit_seq = 10 }) == null);
    try std.testing.expect(prove(.open, ours, .{ .epoch = 6, .commit_seq = 9 }) == null);
}

test "SH-204 a lost tail is recovered only when another lane shares the store" {
    for ([_]u8{ 1, 2, 4 }) |lanes| {
        for ([_]Tail{ .whole, .lost, .dropped }) |tail| {
            try std.testing.expectEqual(Tail.whole, tail.on(.sent, lanes));
            const after_loss: Tail = if (lanes > 1) .lost else tail;
            try std.testing.expectEqual(after_loss, tail.on(.lost_after_answer, lanes));
            const proved: Tail = if (tail == .lost) .dropped else tail;
            try std.testing.expectEqual(proved, tail.on(.proved, lanes));
        }
    }
}

test "SH-205 a dropped tail excuses only the recovered loss" {
    const failures = [_]anyerror{ error.FailedAfterCommit, error.CorruptStore, error.StoreConnectionLost };
    const expected = [3][3]bool{ .{ false, false, false }, .{ false, false, false }, .{ true, false, false } };
    for ([_]Tail{ .whole, .lost, .dropped }, expected) |tail, row| {
        for (failures, row) |failure, want| try std.testing.expectEqual(want, tail.excuses(failure));
    }
}
