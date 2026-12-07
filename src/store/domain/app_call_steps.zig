//! The steps that resolve an app call's Action (its wait ending) and, later, hand one to an app. They
//! sit above the Action domain; the row itself is `app_call.zig`'s.

const rsql = @import("../rsql.zig");
const transition = @import("../transition.zig");
const store_core = @import("../Store.zig");
const action = @import("action.zig");
const app_call = @import("app_call.zig");
const content = @import("content.zig");
const sourced_input = @import("sourced_input.zig");

const oldest_due = rsql.Read(.{
    .sql = "SELECT action_id FROM app_call WHERE wait_until IS NOT NULL AND wait_until<=?1 ORDER BY wait_until,action_id LIMIT 1",
    .Args = struct { now_ms: u64 },
    .Row = struct { action_id: rsql.Positive },
    .cardinality = .optional,
});

const oldest_waiting = rsql.Read(.{
    .sql = "SELECT waiting.action_id,waiting.wait_ms,action.parent_operation_id,operation.turn_id,action.background_position IS NOT NULL AS background," ++
        "s.session_ref,s.workspace_key,s.next_position " ++
        "FROM app_call waiting JOIN action_operation action ON action.action_id=waiting.action_id " ++
        "JOIN model_operation operation ON operation.operation_id=action.parent_operation_id JOIN session s ON s.session_ref=action.session_ref " ++
        "WHERE waiting.wait_until IS NOT NULL AND waiting.wait_until<=?1 AND action.resolution_code IS NULL AND action.attempt_ordinal=0 " ++
        "ORDER BY waiting.wait_until,waiting.action_id LIMIT 1",
    .Args = struct { now_ms: u64 },
    .Row = struct { action_id: rsql.Positive, wait_ms: u64, parent_operation_id: rsql.Positive, turn_id: rsql.Positive, background: bool, session: rsql.SessionHead },
    .cardinality = .optional,
});

const end_wait = rsql.Write(.{
    .sql = "UPDATE app_call SET wait_until=NULL WHERE action_id=?1 AND wait_until IS NOT NULL",
    .Args = struct { action_id: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

/// Ends the oldest passed wait. An unanswered call settles `failed`; a wait whose Action was
/// already resolved, or whose Action row is gone, only ends. Returns whether a wait ended.
pub const ExpireOne = struct {
    pub const rounds = transition.rounds(.{ .facts = .{.always}, .content = .{.branch} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub const begin: ?rounds.At = .facts;
    pub const Input = struct { now_ms: u64 };
    pub const Result = bool;
    pub const Ordinary = store_core.Ordinary.none;
    pub const Guards = error{};
    pub const Declined = error{};

    input: Input,
    due: oldest_due.Result = null,
    waiting: oldest_waiting.Result = null,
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
        if (at == .facts) {
            t.text = app_call.expiredText(waiting.wait_ms, &t.text_bytes);
            t.content = .ofBytes(t.text, false);
            content.lookup(r, &t.content);
            return .{ .round = .content };
        }
        if (r.faults().content_import) return error.InjectedContentImportFailure;
        const content_id = try content.importBytes(r, &t.content, t.text);
        const action_id = waiting.action_id.get();
        try action.queueResolution(r, .{ .action_id = action_id, .parent_operation_id = waiting.parent_operation_id.get(), .turn_id = waiting.turn_id.get() }, waiting.session, .failed, content_id, .call_line);
        try t.final_input.admit(r, &waiting.session, action_id, content_id, .{ .background = waiting.background, .stopped = false });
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
