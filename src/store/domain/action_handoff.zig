const std = @import("std");
const rsql = @import("../rsql.zig");
const transition = @import("../transition.zig");
const rules = @import("../rules/rule.zig");
const actions = @import("action.zig");
const action_read = @import("action_read.zig");
const attempt = @import("../../attempt.zig");

pub const attempted_sql = std.fmt.comptimePrint("action.attempt_ordinal={d}", .{attempt.action_attempt_ordinal});

pub const pending = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT " ++ rsql.session_head_columns ++ ",action.background_position IS NOT NULL AS background," ++
        rules.render(actions.actionStopped("action", "operation")) ++ " AS stopped," ++
        "action.authorized=1 AND action.handed_off=0 AND action.sender_handle IS NOT NULL AND action.app_wait_ms IS NULL " ++
        "AND (active.outcome_code IS NULL OR action.background_position IS NOT NULL) AND " ++ action_read.orderedSql("action") ++ " AS pending " ++
        "FROM action_operation action JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
        "JOIN turn active ON active.turn_id=operation.turn_id " ++
        "JOIN session s ON s.session_ref=action.session_ref JOIN session_state s_state ON s_state.session_ref=s.session_ref " ++
        "WHERE action.action_id=?1 AND action.parent_operation_id=?2 AND action.session_ref=?3 AND operation.turn_id=?4 AND " ++ attempted_sql ++
        " AND action.resolution_code IS NULL AND action.task_handed_at IS NULL",
    .Args = struct { action_id: u64, parent_operation_id: u64, session: []const u8, turn_id: u64 },
    .Row = struct { session: rsql.SessionHead, background: bool, stopped: bool, pending: bool },
    .cardinality = .optional,
});

pub fn read(r: anytype, binding: *const attempt.ActionAttemptBinding, found: *pending.Result) void {
    r.read(pending, .{ .action_id = binding.action_id, .parent_operation_id = binding.parent_operation_id, .session = &binding.session, .turn_id = binding.turn_id }, found);
}

const accept = rsql.Write(.{
    .sql = "UPDATE action_operation SET handed_off=1 WHERE action_id=?1 AND session_ref=@session(?2) AND handed_off=0",
    .Args = struct { action_id: u64, session: rsql.SessionHead },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.ActionSelectionChanged } },
});

pub const Acknowledge = struct {
    pub const rounds = transition.rounds(.{ .attempt = .{.always} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub const begin: ?rounds.At = .attempt;
    pub const Input = struct { binding: attempt.ActionAttemptBinding };
    pub const Result = void;
    pub const Ordinary = error{InjectedCommitFailure};
    pub const Guards = error{ActionSelectionChanged};
    pub const Declined = error{};

    input: Input,
    found: pending.Result = undefined,

    pub fn owner(t: *const Acknowledge) transition.Owner {
        return .{ .session = t.input.binding.session };
    }

    pub fn step(t: *Acknowledge, r: anytype, ran: ?rounds.At) Ordinary!transition.Next(Acknowledge) {
        const binding = &t.input.binding;
        if (ran == null) {
            read(r, binding, &t.found);
            return .{ .round = .attempt };
        }
        const row = t.found orelse return .{ .done = {} };
        if (row.stopped or !row.pending) return .{ .done = {} };
        r.write(accept, .{ .action_id = binding.action_id, .session = row.session });
        if (r.faults().before_commit) return error.InjectedCommitFailure;
        return .commit;
    }

    pub fn committed(_: *const Acknowledge) Result {}
};
