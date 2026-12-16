const std = @import("std");

pub const Mode = enum { read, survey, write, settlement, single };
pub fn capacity(mode: Mode) u8 {
    return switch (mode) {
        .read, .single => 8,
        .survey => 24,
        .write => 12,
        .settlement => 20,
    };
}
pub fn flushBefore(queued: u8, cap: u8, prepared_already_queued: bool, fits: bool) bool {
    return prepared_already_queued or !fits or queued == cap;
}
pub const Expect = union(enum) { exact: u64, at_most: u64, counted };
const Verdict = enum { ok, otherwise, corrupt };
fn verdict(expect: Expect, changed: u64, stated: u64) Verdict {
    return switch (expect) {
        .exact => |rows| if (changed == rows) .ok else .otherwise,
        .at_most => |rows| if (changed <= rows) .ok else .corrupt,
        .counted => if (changed == stated) .ok else .otherwise,
    };
}
pub const Outcome = enum { ok, refuse, corrupt, fence };
pub const Check = struct { expect: Expect, stated: u64 = 0 };
pub fn lateHolds(check: Check, changed: u64) bool {
    return verdict(check.expect, changed, check.stated) == .ok;
}
pub fn writeOutcome(expect: Expect, changed: u64, stated: u64, commit_ran: bool) Outcome {
    return outcome(verdict(expect, changed, stated), commit_ran);
}
fn outcome(v: Verdict, commit_ran: bool) Outcome {
    if (v == .ok) return .ok;
    if (commit_ran) return .fence;
    return if (v == .corrupt) .corrupt else .refuse;
}
pub const Class = enum { none, ordinary, fencing };
pub const Source = enum { statement, finish, reset };
pub fn fences(err: anyerror) bool {
    return err == error.StoreConnectionLost or err == error.CommitOutcomeUnknown or err == error.OwnershipLost or err == error.GroupRolledBack or err == error.FailedAfterCommit;
}
pub fn afterSettle(comptime E: type, failure: ?E, settle: E!void) ?E {
    settle catch |err| return err;
    const err = failure orelse return null;
    return if (err == error.CommitOutcomeUnknown) null else err;
}
pub fn surviving(statement: Class, tail_failed: bool, finish: Class, reset: Class) ?Source {
    var result: ?Source = if (statement == .none) null else .statement;
    if (finish == .fencing or (finish == .ordinary and result == null and !tail_failed)) result = .finish;
    if (reset == .fencing or (reset == .ordinary and result == null)) result = .reset;
    return result;
}

test "SH-95 a pass is sent when it is full, repeats a statement or would not fit" {
    const modes = [_]struct { mode: Mode, cap: u8 }{
        .{ .mode = .read, .cap = 8 },   .{ .mode = .survey, .cap = 24 },
        .{ .mode = .write, .cap = 12 }, .{ .mode = .settlement, .cap = 20 },
        .{ .mode = .single, .cap = 8 },
    };
    const expected = [2][2][2]bool{ .{ .{ true, false }, .{ true, true } }, .{ .{ true, true }, .{ true, true } } };
    for (modes) |row| {
        try std.testing.expectEqual(row.cap, capacity(row.mode));
        for (0..row.cap + 1) |count| for ([_]bool{ false, true }) |repeat| for ([_]bool{ false, true }) |fits| {
            try std.testing.expectEqual(expected[@intFromBool(count == row.cap)][@intFromBool(repeat)][@intFromBool(fits)], flushBefore(@intCast(count), row.cap, repeat, fits));
        };
    }
}

test "SH-96 a write must change the rows it states, and a fencing failure outranks an ordinary one" {
    const exact = [4][4]Verdict{
        .{ .ok, .otherwise, .otherwise, .otherwise }, .{ .otherwise, .ok, .otherwise, .otherwise },
        .{ .otherwise, .otherwise, .ok, .otherwise }, .{ .otherwise, .otherwise, .otherwise, .ok },
    };
    const at_most = [4][4]Verdict{
        .{ .ok, .corrupt, .corrupt, .corrupt }, .{ .ok, .ok, .corrupt, .corrupt },
        .{ .ok, .ok, .ok, .corrupt },           .{ .ok, .ok, .ok, .ok },
    };
    for (0..4) |rows| for (0..4) |changed| for (0..4) |stated| {
        try std.testing.expectEqual(exact[rows][changed], verdict(.{ .exact = rows }, changed, stated));
        try std.testing.expectEqual(at_most[rows][changed], verdict(.{ .at_most = rows }, changed, stated));
        try std.testing.expectEqual(exact[stated][changed], verdict(.counted, changed, stated));
    };
    const N: ?Source = null;
    const S: ?Source = .statement;
    const F: ?Source = .finish;
    const R: ?Source = .reset;
    const without_tail = [3][3][3]?Source{
        .{ .{ N, R, R }, .{ F, F, R }, .{ F, F, R } },
        .{ .{ S, S, R }, .{ S, S, R }, .{ F, F, R } },
        .{ .{ S, S, R }, .{ S, S, R }, .{ F, F, R } },
    };
    const with_tail = [3][3]?Source{
        .{ N, R, R }, .{ N, R, R }, .{ F, F, R },
    };
    const classes = [_]Class{ .none, .ordinary, .fencing };
    var admitted: usize = 0;
    var excluded: usize = 0;
    for ([_]bool{ false, true }) |tail| for (classes, 0..) |statement, s| for (classes, 0..) |finish, f| for (classes, 0..) |reset, r| {
        if (tail and statement != .none) {
            excluded += 1;
            continue;
        }
        admitted += 1;
        try std.testing.expectEqual(if (tail) with_tail[f][r] else without_tail[s][f][r], surviving(statement, tail, finish, reset));
    };
    try std.testing.expectEqual(@as(usize, 36), admitted);
    try std.testing.expectEqual(@as(usize, 18), excluded);
    try std.testing.expect(fences(error.StoreConnectionLost));
    try std.testing.expect(fences(error.CommitOutcomeUnknown));
    try std.testing.expect(fences(error.OwnershipLost));
    try std.testing.expect(fences(error.FailedAfterCommit));
    try std.testing.expect(!fences(error.StatementFailed));
}

test "a wrong row count refuses or reads as corrupt before COMMIT runs, and fences once it has" {
    const verdicts = [_]Verdict{ .ok, .otherwise, .corrupt };
    const before = [_]Outcome{ .ok, .refuse, .corrupt };
    const after = [_]Outcome{ .ok, .fence, .fence };
    for (verdicts, before, after) |v, not_ran, ran| {
        try std.testing.expectEqual(not_ran, outcome(v, false));
        try std.testing.expectEqual(ran, outcome(v, true));
    }
}

test "a settled COMMIT clears its unknown outcome, and a failure to settle replaces the batch's failure" {
    const E = error{ CommitOutcomeUnknown, StoreConnectionLost, OwnershipLost, StatementFailed };
    const failures = [_]?E{ null, error.CommitOutcomeUnknown, error.StatementFailed, error.StoreConnectionLost };
    const kept = [_]?E{ null, null, error.StatementFailed, error.StoreConnectionLost };
    for (failures, kept) |failure, expected| {
        try std.testing.expectEqual(expected, afterSettle(E, failure, {}));
        for ([_]E{ error.CommitOutcomeUnknown, error.StoreConnectionLost, error.OwnershipLost, error.StatementFailed }) |settle| {
            try std.testing.expectEqual(@as(?E, settle), afterSettle(E, failure, settle));
        }
    }
}

test "a carried write's late check holds only when its rows match what an unhurried write would accept" {
    const cases = [_]struct { check: Check, changed: u64, holds: bool }{
        .{ .check = .{ .expect = .{ .exact = 1 } }, .changed = 1, .holds = true },
        .{ .check = .{ .expect = .{ .exact = 1 } }, .changed = 0, .holds = false },
        .{ .check = .{ .expect = .{ .exact = 1 } }, .changed = 2, .holds = false },
        .{ .check = .{ .expect = .{ .at_most = 3 } }, .changed = 3, .holds = true },
        .{ .check = .{ .expect = .{ .at_most = 3 } }, .changed = 4, .holds = false },
        .{ .check = .{ .expect = .counted, .stated = 5 }, .changed = 5, .holds = true },
        .{ .check = .{ .expect = .counted, .stated = 5 }, .changed = 4, .holds = false },
    };
    for (cases) |case| try std.testing.expectEqual(case.holds, lateHolds(case.check, case.changed));
}
