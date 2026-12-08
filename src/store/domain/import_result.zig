//! An imported tool result (#2081): it resolves one call an imported assistant item recorded, so
//! the call's Turn can continue. The call was recorded authorized and never attempted, and nothing
//! runs it; its result is the source's, or the imported runner's indeterminate text when the
//! source stopped before the call returned, which the import counts as a lost call.
//!
//! A result lands at its assistant item's step, and the result of the item's last unresolved call
//! counts the item. So at step k every unresolved imported call is item k's: an earlier item was
//! counted only once its calls resolved. An item re-sent after a crash finds each result that
//! already landed refused `unknown_call`, which the importer skips (see import_open.zig).

const std = @import("std");
const rsql = @import("../rsql.zig");
const transition = @import("../transition.zig");
const store_core = @import("../Store.zig");
const content_string = @import("../../content_string.zig");
const import_transcript = @import("../../import_transcript.zig");
const tool_record = @import("../../tool_record.zig");
const action_domain = @import("action.zig");
const content_domain = @import("content.zig");
const content_parts = @import("content_parts.zig");
const history_import = @import("history_import.zig");

pub const Outcome = import_transcript.Outcome;

pub const Refusal = enum {
    /// The item is not the next one of the Session's unsealed import.
    not_next,
    /// The Session holds no unresolved imported call with this id, as when its result already landed.
    unknown_call,
};

pub const Answer = union(enum) {
    resolved,
    refused: Refusal,
};

fn code(outcome: Outcome) action_domain.ActionResolutionCode {
    return switch (outcome) {
        .succeeded => .succeeded,
        .failed => .failed,
        .lost => .indeterminate,
    };
}

/// The Session's unresolved imported call with the id whose content has `digest` and `length`, and
/// whether it is its Operation's last unresolved call. An imported call is authorized and never
/// attempted, so the executable index holds it.
const open_call = rsql.Read(.{
    .sql = "SELECT action.action_id,action.parent_operation_id,operation.turn_id,s.session_ref,s.workspace_key,s.next_position," ++
        "NOT EXISTS(SELECT 1 FROM action_operation other WHERE other.parent_operation_id=action.parent_operation_id AND other.action_id<>action.action_id AND other.resolution_code IS NULL) AS last_call " ++
        "FROM action_operation action @index(action_operation_executable) JOIN model_operation operation ON operation.operation_id=action.parent_operation_id " ++
        "JOIN session s ON s.session_ref=action.session_ref " ++
        "JOIN model_tool_call tool_call ON tool_call.operation_id=action.parent_operation_id AND tool_call.call_ordinal=action.call_ordinal " ++
        content_domain.Field.joinStored("call_id", "tool_call.call_id_content_id") ++ action_domain.callOfferJoinsSql("operation") ++
        "WHERE action.session_ref=?1 AND action.authorized=1 AND action.resolution_code IS NULL AND action.attempt_ordinal=0 " ++
        "AND call_id.digest=?2 AND call_id.byte_length=?3 AND call_id.private=0 AND " ++
        action_domain.offered_name_sql ++ " AND " ++ tool_record.sql.runnerTest("tool.owner", "tool.name", .imported) ++ " ORDER BY action.action_id LIMIT 1",
    .Args = struct { session: []const u8, digest: [32]u8, length: u64 },
    .Row = struct { action_id: rsql.Positive, parent_operation_id: rsql.Positive, turn_id: rsql.Positive, session: rsql.SessionHead, last_call: bool },
    .cardinality = .optional,
});

/// Resolve the imported call `call_id` with the result the import's next item recorded for it,
/// and count the item once this was its last unresolved call.
pub const ResolveImported = struct {
    pub const rounds = transition.rounds(.{ .facts = .{.always}, .parts = .{.paged} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub const begin: ?rounds.At = .facts;
    pub const Input = struct {
        session: []const u8,
        step: *const history_import.Step,
        call_id: []const u8,
        outcome: Outcome,
        /// The source's result; for a lost call this holds the imported runner's text instead.
        saving: *content_parts.Saving,
        io: std.Io,
    };
    pub const Result = Answer;
    pub const Ordinary = store_core.Ordinary.none;
    pub const Guards = error{};
    pub const Declined = error{};

    input: Input,
    next: history_import.Step.Next = .{ .fits = false },
    call: open_call.Result = null,

    pub fn step(t: *ResolveImported, r: *transition.Round(ResolveImported), ran: ?rounds.At) !transition.Next(ResolveImported) {
        const input = t.input;
        if (ran == null) {
            if (input.outcome == .lost) {
                input.saving.* = try .init(.{ .text = .{ .slice = tool_record.Runner.imported.indeterminateText() } });
            } else input.saving.restart();
            input.step.queueNext(r, input.session, &t.next);
            r.read(open_call, .{ .session = input.session, .digest = content_string.digest(input.call_id), .length = input.call_id.len }, &t.call);
            if (try input.saving.step(r, input.io, r.faults()) != .round) return error.ContentChanged;
            return .{ .round = .facts };
        }
        if (!t.next.fits) return .{ .done = .{ .refused = .not_next } };
        const found = t.call orelse return .{ .done = .{ .refused = .unknown_call } };
        const content_id = switch (try input.saving.step(r, input.io, r.faults())) {
            .round => return .{ .round = .parts },
            .saved => |saved| saved.content_id,
        };
        const binding: action_domain.ActionAttemptBinding = .{ .action_id = found.action_id.get(), .parent_operation_id = found.parent_operation_id.get(), .turn_id = found.turn_id.get() };
        try action_domain.queueResolution(r, binding, found.session, code(input.outcome), content_id, .call_line);
        input.step.queueAdvance(r, found.session, .{ .finishes = found.last_call, .lost_calls = @intFromBool(input.outcome == .lost) });
        return .commit;
    }

    pub fn committed(_: *const ResolveImported) Answer {
        return .resolved;
    }
};
