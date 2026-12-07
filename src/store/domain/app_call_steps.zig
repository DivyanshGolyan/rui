//! The steps that resolve an app call's Action (its wait ending) and hand one to an app (the claim).
//! They sit above the Action domain; the row itself is `app_call.zig`'s.

const std = @import("std");
const rsql = @import("../rsql.zig");
const app_call = @import("app_call.zig");
const transition = @import("../transition.zig");
const store_core = @import("../Store.zig");
const action = @import("action.zig");
const content = @import("content.zig");
const sourced_input = @import("sourced_input.zig");
const tool_set = @import("tool_set.zig");
const turn_domain = @import("turn.zig");
const Bounded = @import("../../bounded.zig").Bounded;
const tool_record = @import("../../tool_record.zig");
const rules = @import("../rules/rule.zig");
const ActionAttemptBinding = @import("../../attempt.zig").ActionAttemptBinding;

const oldest_due = rsql.Read(.{
    .sql = "SELECT action_id FROM app_call WHERE wait_until IS NOT NULL AND wait_until<=?1 ORDER BY wait_until,action_id LIMIT 1",
    .Args = struct { now_ms: u64 },
    .Row = struct { action_id: rsql.Positive },
    .cardinality = .optional,
});

const oldest_waiting = rsql.Read(.{
    .sql = "SELECT waiting.action_id,waiting.wait_ms,action.parent_operation_id,operation.turn_id,action.background_position IS NOT NULL AS background," ++
        "action.attempt_ordinal<>0 AS claimed," ++ rules.render(action.directStop("action")) ++ " AS direct_stop," ++
        "s.session_ref,s.workspace_key,s.next_position " ++
        "FROM app_call waiting JOIN action_operation action ON action.action_id=waiting.action_id " ++
        "JOIN model_operation operation ON operation.operation_id=action.parent_operation_id JOIN session s ON s.session_ref=action.session_ref " ++
        "WHERE waiting.wait_until IS NOT NULL AND waiting.wait_until<=?1 AND action.resolution_code IS NULL " ++
        "ORDER BY waiting.wait_until,waiting.action_id LIMIT 1",
    .Args = struct { now_ms: u64 },
    .Row = struct { action_id: rsql.Positive, wait_ms: u64, parent_operation_id: rsql.Positive, turn_id: rsql.Positive, background: bool, claimed: bool, direct_stop: bool, session: rsql.SessionHead },
    .cardinality = .optional,
});

const end_wait = rsql.Write(.{
    .sql = "UPDATE app_call SET wait_until=NULL WHERE action_id=?1 AND wait_until IS NOT NULL",
    .Args = struct { action_id: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

/// Ends the oldest passed wait. An unclaimed call settles `failed`; a claimed one ends as held
/// calls do (`action.endHeld`: `indeterminate`, since the app may have run it). A wait whose Action
/// was already resolved, or whose Action row is gone, only ends. Returns whether a wait ended.
pub const ExpireOne = struct {
    pub const rounds = transition.rounds(.{ .facts = .{.always}, .content = .{.branch} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub const begin: ?rounds.At = .facts;
    pub const Input = struct { now_ms: u64 };
    pub const Result = bool;
    pub const Ordinary = store_core.Ordinary.none;
    pub const Guards = error{ActionSelectionChanged};
    pub const Declined = error{};

    input: Input,
    due: oldest_due.Result = null,
    waiting: oldest_waiting.Result = null,
    held: action.held_facts.Result = null,
    completion: turn_domain.stopped_turn.Result = null,
    content: content.Import = undefined,
    text_bytes: [app_call.max_expired_text_bytes]u8 = undefined,
    text: []const u8 = &.{},
    final_input: sourced_input.Final = .{},
    ended: bool = false,

    pub fn step(t: *ExpireOne, r: *transition.Round(ExpireOne), ran: ?rounds.At) !transition.Next(ExpireOne) {
        const at = ran orelse {
            r.read(oldest_due, .{ .now_ms = t.input.now_ms }, &t.due);
            r.read(oldest_waiting, .{ .now_ms = t.input.now_ms }, &t.waiting);
            return .{ .round = .facts };
        };
        const due = t.due orelse return .{ .done = false };
        const waiting = t.waiting orelse {
            r.write(end_wait, .{ .action_id = due.action_id.get() });
            app_call.noteWaits(r);
            t.ended = true;
            return .commit;
        };
        const action_id = waiting.action_id.get();
        if (at == .facts) {
            t.text = if (waiting.claimed and waiting.direct_stop) action.stopped_text else app_call.expiredText(if (waiting.claimed) .claimed else .unclaimed, waiting.wait_ms, &t.text_bytes);
            t.content = .ofBytes(t.text, false);
            content.lookup(r, &t.content);
            if (waiting.claimed) {
                r.read(action.held_facts, .{ .action_id = action_id }, &t.held);
                r.read(turn_domain.stopped_turn, .{ .turn_id = waiting.turn_id.get(), .resolving_action_id = action_id }, &t.completion);
            }
            return .{ .round = .content };
        }
        if (r.faults().content_import) return error.InjectedContentImportFailure;
        const content_id = try content.importBytes(r, &t.content, t.text);
        if (waiting.claimed) {
            const held = &(t.held orelse return error.ActionSelectionChanged);
            try action.endHeld(r, &t.final_input, action_id, held, t.completion, content_id);
        } else {
            try action.queueResolution(r, .{ .action_id = action_id, .parent_operation_id = waiting.parent_operation_id.get(), .turn_id = waiting.turn_id.get() }, waiting.session, .failed, content_id, .call_line);
            try t.final_input.admit(r, &waiting.session, action_id, content_id, .{ .background = waiting.background, .stopped = false });
        }
        r.write(end_wait, .{ .action_id = action_id });
        app_call.noteWaits(r);
        if (r.faults().before_commit) return error.InjectedCommitFailure;
        t.ended = true;
        return .commit;
    }

    pub fn committed(t: *const ExpireOne) Result {
        return t.ended;
    }
};

/// Calls an app may claim in `lane`, oldest first: ready to run as any Action is (`action.ready_sql`:
/// authorized, unattempted, eligible, not stopped) and inside their wait, with the frozen record each
/// was made against.
const offered = rsql.Read(.{
    .sql = "SELECT waiting.action_id,waiting.wait_ms,tool.name,tool.remote_name,tool.owner,tool.server,tool.replay,tool.restart_limit,tool.wait_ms AS record_wait_ms," ++
        "description.digest AS description,input_schema.digest AS input_schema " ++
        "FROM app_call waiting JOIN action_operation action ON action.action_id=waiting.action_id " ++
        "JOIN session s ON s.session_ref=action.session_ref " ++
        "JOIN model_operation operation ON operation.operation_id=action.parent_operation_id JOIN turn active ON active.turn_id=operation.turn_id " ++
        "JOIN model_tool_call tool_call ON tool_call.operation_id=action.parent_operation_id AND tool_call.call_ordinal=action.call_ordinal " ++
        action.callOfferJoinsSql("operation") ++ "AND " ++ action.offered_name_sql ++ " AND tool.owner='app' " ++
        content.Field.join("description", "tool.description_content_id") ++ content.Field.join("input_schema", "tool.input_schema_content_id") ++
        "WHERE s.app_lane=?1 AND waiting.wait_until>?2 AND " ++ action.ready_sql ++ " " ++
        "ORDER BY waiting.action_id",
    .Args = struct { lane: []const u8, now_ms: u64 },
    .Row = struct {
        action_id: rsql.Positive,
        wait_ms: u64,
        name: Bounded(tool_record.max_name_bytes),
        remote_name: Bounded(tool_record.max_name_bytes),
        owner: tool_record.Owner,
        server: Bounded(tool_record.max_server_bytes),
        replay: Bounded(6),
        restart_limit: u64,
        record_wait_ms: u64,
        description: ?[32]u8,
        input_schema: ?[32]u8,
    },
    .cardinality = .each,
});

const claim_facts = rsql.Read(.{
    .sql = "SELECT action.parent_operation_id,operation.turn_id,s.session_ref,s.workspace_key,s.next_position FROM action_operation action " ++
        "JOIN model_operation operation ON operation.operation_id=action.parent_operation_id JOIN turn active ON active.turn_id=operation.turn_id " ++
        "JOIN session s ON s.session_ref=action.session_ref WHERE action.action_id=?1 AND " ++ action.ready_sql,
    .Args = struct { action_id: u64 },
    .Row = struct { parent_operation_id: rsql.Positive, turn_id: rsql.Positive, session: rsql.SessionHead },
    .cardinality = .optional,
});

/// Picks the oldest offered call whose frozen record is one the claimant serves, by record digest,
/// so an app built against one declaration never runs a call made against another.
const OfferedChoice = struct {
    served: []const [32]u8,
    chosen: ?struct { action_id: u64, wait_ms: u64, name: Bounded(tool_record.max_name_bytes) } = null,
    corrupt: bool = false,

    pub fn visit(choice: *OfferedChoice, row: *const offered.Row) bool {
        const policy = (tool_set.storedAppPolicy(row.owner, row.replay.slice(), row.restart_limit, row.record_wait_ms) catch null) orelse {
            choice.corrupt = true;
            return false;
        };
        // A record whose text a database team deleted (#2371) matches no declaration, so no app claims its calls.
        const description = row.description orelse return true;
        const input_schema = row.input_schema orelse return true;
        const identity: tool_record.RecordIdentity = .{
            .name = row.name.slice(),
            .remote_name = row.remote_name.slice(),
            .owner = row.owner,
            .server = row.server.slice(),
            .description = description,
            .input_schema = input_schema,
            .app = policy,
        };
        const digest = identity.digest();
        for (choice.served) |served| if (std.mem.eql(u8, &served, &digest)) {
            choice.chosen = .{ .action_id = row.action_id.get(), .wait_ms = row.wait_ms, .name = row.name };
            return false;
        };
        return true;
    }
};

/// The most record digests one claim may name.
pub const max_served = 64;

/// The call a claim handle already holds, so a claim retried after a lost reply answers the same call.
const held_by_handle = rsql.Read(.{
    .sql = "SELECT action.action_id,action.parent_operation_id,operation.turn_id,s.session_ref,s.workspace_key,s.next_position," ++
        "(" ++ action.offeredCallSelectSql("action", "operation", "tool.name") ++ " LIMIT 1) AS name FROM action_operation action " ++
        "JOIN model_operation operation ON operation.operation_id=action.parent_operation_id JOIN session s ON s.session_ref=action.session_ref " ++
        "WHERE action.sender_handle=?1 AND action.resolution_code IS NULL AND action.attempt_ordinal=1",
    .Args = struct { handle: []const u8 },
    .Row = struct { action_id: rsql.Positive, parent_operation_id: rsql.Positive, turn_id: rsql.Positive, session: rsql.SessionHead, name: ?Bounded(tool_record.max_name_bytes) },
    .cardinality = .optional,
});

/// A claimed call: its Attempt, its Session and its tool's name.
pub const Claimed = struct { binding: ActionAttemptBinding, session: rsql.SessionHead, name: Bounded(tool_record.max_name_bytes) };

fn claimedOf(held: @typeInfo(held_by_handle.Result).optional.child) !Claimed {
    return .{
        .binding = .{ .action_id = held.action_id.get(), .parent_operation_id = held.parent_operation_id.get(), .turn_id = held.turn_id.get() },
        .session = held.session,
        .name = held.name orelse return error.CorruptStore,
    };
}

/// The unanswered call `handle` holds; null once it was answered, cut off, stopped or expired.
pub fn heldBy(a: anytype, handle: *const [app_call.handle_bytes]u8) !?Claimed {
    var row: held_by_handle.Result = null;
    a.read(held_by_handle, .{ .handle = handle }, &row);
    try a.run();
    return if (row) |found| try claimedOf(found) else null;
}

/// The first claim wins: in one transaction it picks the oldest offered call in `lane` that the
/// claimant serves and writes its attempt, with the claimant's handle as the attempt's sender.
/// A handle that already holds a call answers that call. Null when no such call waits.
pub const ClaimNext = struct {
    pub const rounds = transition.rounds(.{ .scan = .{.always}, .facts = .{.branch} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub const begin: ?rounds.At = .scan;
    pub const Input = struct { lane: []const u8, served: []const [32]u8, handle: *const [app_call.handle_bytes]u8, now_ms: u64 };
    pub const Result = ?Claimed;
    pub const Ordinary = store_core.Ordinary.none;
    pub const Guards = error{ActionSelectionChanged};
    pub const Declined = error{};

    input: Input,
    choice: OfferedChoice = undefined,
    held: held_by_handle.Result = null,
    facts: claim_facts.Result = null,
    claimed: ?Claimed = null,

    pub fn step(t: *ClaimNext, r: *transition.Round(ClaimNext), ran: ?rounds.At) !transition.Next(ClaimNext) {
        const at = ran orelse {
            t.choice = .{ .served = t.input.served };
            t.claimed = null;
            r.read(held_by_handle, .{ .handle = t.input.handle }, &t.held);
            r.readEach(offered, .{ .lane = t.input.lane, .now_ms = t.input.now_ms }, std.math.maxInt(u64), &t.choice);
            return .{ .round = .scan };
        };
        if (t.held) |found| {
            t.claimed = try claimedOf(found);
            return .{ .done = t.claimed };
        }
        if (t.choice.corrupt) return error.CorruptStore;
        const chosen = t.choice.chosen orelse return .{ .done = null };
        if (at == .scan) {
            r.read(claim_facts, .{ .action_id = chosen.action_id }, &t.facts);
            return .{ .round = .facts };
        }
        const found = t.facts orelse return error.ActionSelectionChanged;
        r.write(action.attempt_action, .{ .action_id = chosen.action_id, .sender_handle = t.input.handle, .session = found.session, .timeout_ms = chosen.wait_ms });
        t.claimed = .{
            .binding = .{ .action_id = chosen.action_id, .parent_operation_id = found.parent_operation_id.get(), .turn_id = found.turn_id.get() },
            .session = found.session,
            .name = chosen.name,
        };
        return .commit;
    }

    pub fn committed(t: *const ClaimNext) Result {
        return t.claimed;
    }
};
