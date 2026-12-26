const std = @import("std");

pub const Owner = struct { epoch: u64, commit_seq: u64 };

pub const Lost = enum { connection_lost, commit_outcome_unknown, after_commit };
pub const Commit = enum { open, sent, stood };

pub fn lost(commit: Commit) Lost {
    return switch (commit) {
        .open => .connection_lost,
        .sent => .commit_outcome_unknown,
        .stood => .after_commit,
    };
}

const Settled = enum { saved, not_saved, ownership_lost };

fn settle(ours: Owner, theirs: Owner) Settled {
    if (theirs.epoch != ours.epoch) return .ownership_lost;
    if (theirs.commit_seq -| ours.commit_seq == 1) return .saved;
    if (theirs.commit_seq == ours.commit_seq) return .not_saved;
    return .ownership_lost;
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
    for ([_]Commit{ .open, .sent, .stood }, [_]Lost{ .connection_lost, .commit_outcome_unknown, .after_commit }) |commit, want| {
        try std.testing.expectEqual(want, lost(commit));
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
