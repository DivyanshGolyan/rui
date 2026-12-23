const std = @import("std");
const rsql = @import("../rsql.zig");
const action_read = @import("action_read.zig");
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
    not_next,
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

const open_call = rsql.Read(.{
    .sql = "SELECT action.action_id,action.parent_operation_id,operation.turn_id," ++ rsql.session_head_columns ++ ",action.background_position IS NOT NULL AS background " ++
        "FROM action_operation action @index(action_operation_open) JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
        "JOIN session s ON s.session_ref=action.session_ref LEFT JOIN session_state s_state ON s_state.session_ref=s.session_ref " ++
        "JOIN model_output_item tool_call ON tool_call.operation_id=action.parent_operation_id AND tool_call.call_ordinal=action.call_ordinal " ++
        content_domain.Field.joinStored("call_id", "tool_call.call_id_content_id") ++ action_domain.callOfferJoinsSql("operation") ++
        "WHERE action.resolved_at=0 AND action.session_ref=?1 AND action.authorized=1 AND " ++ action_read.unstarted("action") ++ " " ++
        "AND call_id.digest=?2 AND call_id.byte_length=?3 AND call_id.private=0 AND " ++
        action_domain.offered_name_sql ++ " AND " ++ tool_record.sql.runnerTest("tool.owner", "tool.name", .imported) ++ " ORDER BY action.action_id LIMIT 1",
    .Args = struct { session: []const u8, digest: [32]u8, length: u64 },
    .Row = struct { action_id: rsql.Positive, parent_operation_id: rsql.Positive, turn_id: rsql.Positive, session: rsql.SessionHead, background: bool },
    .cardinality = .optional,
});

pub const ResolveImported = struct {
    pub const client_operation = .import_resolve;
    pub const path: transition.Path = .edge;
    pub const rounds = transition.rounds(.{ .facts = .{.always}, .parts = .{.paged} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub fn fromClient(_: *const ResolveImported) bool {
        return true;
    }
    pub fn owner(t: *const ResolveImported) transition.Owner {
        return transition.ownerOf(t.input.session);
    }
    pub const begin: ?rounds.At = .facts;
    pub const Input = struct {
        session: []const u8,
        step: *const history_import.Step,
        call_id: []const u8,
        outcome: Outcome,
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
        const saved = switch (try input.saving.step(r, input.io, r.faults())) {
            .round => return .{ .round = .parts },
            .saved => |saved| saved,
        };
        const content_id = saved.content_id;
        const binding: action_domain.ActionAttemptBinding = .{ .session = found.session.ref, .action_id = found.action_id.get(), .parent_operation_id = found.parent_operation_id.get(), .turn_id = found.turn_id.get() };
        try action_domain.queueResolution(r, binding, found.session, code(input.outcome), content_id, saved.sized(), .call_line, found.background);
        input.step.queueAdvance(r, found.session, .{ .operation = binding.parent_operation_id, .lost_calls = @intFromBool(input.outcome == .lost) });
        return .commit;
    }

    pub fn committed(_: *const ResolveImported) Answer {
        return .resolved;
    }
};
