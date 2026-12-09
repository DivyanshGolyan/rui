//! A server task (MCP `io.modelcontextprotocol/tasks`) that holds an attempted Action.
//! The handle is written once, when the server answers `tools/call` with a task. From then
//! on the server, not the Host, holds the work: recovery leaves the Action alone, and the
//! Host settles it from the task's status.

const std = @import("std");
const Bounded = @import("../../bounded.zig").Bounded;
const action_receipt = @import("../../action_receipt.zig");
const tool_defs = @import("../../tool_record.zig");
const limits = @import("../../mcp_task_limits.zig");
const attempt = @import("../../attempt.zig");
const rsql = @import("../rsql.zig");
const rules = @import("../rules/rule.zig");
const transition = @import("../transition.zig");
const store_core = @import("../Store.zig");
const action = @import("action.zig");
const action_control = @import("action_control.zig");
const content = @import("content.zig");

pub const max_task_id_bytes = limits.max_task_id_bytes;

/// What the server said about the task when it handed it over. `task_id` is the escaped
/// JSON string contents, sent back unchanged.
pub const Handle = struct {
    server: []const u8,
    task_id: []const u8,
    ttl_ms: ?u64,
    poll_interval_ms: ?u64,
};

const attempted_sql = std.fmt.comptimePrint("action.attempt_ordinal={d}", .{attempt.action_attempt_ordinal});

const hand_facts = rsql.Read(.{
    .sql = "SELECT s.session_ref,s.workspace_key,s.next_position,s.head,operation.turn_id,action.background_position IS NOT NULL AS background," ++
        rules.render(action.actionStopped("action", "operation")) ++ " AS stopped " ++
        "FROM action_operation action JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
        "JOIN session s ON s.session_ref=action.session_ref " ++
        "WHERE action.action_id=?1 AND action.parent_operation_id=?2 AND " ++ attempted_sql ++ " AND action.resolution_code IS NULL " ++
        "AND action.task_handed_at IS NULL",
    .Args = struct { action_id: u64, parent_operation_id: u64 },
    .Row = struct { session: rsql.SessionHead, turn_id: rsql.Positive, background: bool, stopped: bool },
    .cardinality = .optional,
});

const insert = rsql.Write(.{
    .sql = "UPDATE action_operation SET task_server=?2,task_id=?3,task_ttl_ms=?4,task_poll_interval_ms=?5,task_handed_at=@now " ++
        "WHERE action_id=?1 AND session_ref=@session(?6) AND task_handed_at IS NULL",
    .Args = struct { action_id: u64, server: []const u8, task_id: []const u8, ttl_ms: ?u64, poll_interval_ms: ?u64, session: rsql.SessionHead },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.StaleActionAttemptBinding } },
});

pub fn validHandle(handle: Handle) bool {
    return handle.server.len != 0 and handle.server.len <= tool_defs.max_server_bytes and handle.task_id.len != 0 and handle.task_id.len <= max_task_id_bytes;
}

/// Commit the handle before anything else happens to the Action. The Action is backgrounded
/// in the same commit unless it already was, so the model gets its receipt and its Turn
/// goes on. A stopped Action is refused: its stop wins and the Host cancels the task.
pub const HandToServer = struct {
    pub const rounds = transition.rounds(.{ .facts = .{.always} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub const begin: ?rounds.At = .facts;
    pub const Input = struct { binding: action.ActionAttemptBinding, handle: Handle };
    pub const Result = void;
    pub const Ordinary = store_core.Ordinary.action_attempt || error{SupersededByControl};
    pub const Guards = Ordinary || error{ActionSelectionChanged};
    pub const Declined = error{};

    input: Input,
    facts: hand_facts.Result = undefined,
    receipt: content.Import = undefined,
    receipt_bytes: action_receipt.Bytes = undefined,
    text: []const u8 = &.{},

    pub fn step(t: *HandToServer, r: *transition.Round(HandToServer), ran: ?rounds.At) !transition.Next(HandToServer) {
        const binding = t.input.binding;
        if (ran == null) {
            r.read(hand_facts, .{ .action_id = binding.action_id, .parent_operation_id = binding.parent_operation_id }, &t.facts);
            t.text = action_receipt.format(binding.action_id, &t.receipt_bytes);
            t.receipt = .ofBytes(t.text, false);
            content.lookup(r, &t.receipt);
            return .{ .round = .facts };
        }
        const found = t.facts orelse return error.StaleActionAttemptBinding;
        if (found.turn_id.get() != binding.turn_id) return error.StaleActionAttemptBinding;
        if (found.stopped) return error.SupersededByControl;
        const handle = t.input.handle;
        r.write(insert, .{ .action_id = binding.action_id, .server = handle.server, .task_id = handle.task_id, .ttl_ms = handle.ttl_ms, .poll_interval_ms = handle.poll_interval_ms, .session = found.session });
        if (!found.background) _ = try action_control.background(r, .{ .action_id = binding.action_id, .operation_id = binding.parent_operation_id, .turn_id = binding.turn_id, .session = found.session }, &t.receipt, t.text);
        return .commit;
    }

    pub fn committed(_: *const HandToServer) void {}
};

/// An unresolved Action a server holds, as the Host needs it to poll and settle the task.
pub const Open = struct {
    binding: action.ActionAttemptBinding,
    server: Bounded(tool_defs.max_server_bytes),
    task_id: Bounded(max_task_id_bytes),
    ttl_ms: ?u64,
    poll_interval_ms: ?u64,
    handed_at: u64,
};

const open_tasks = rsql.Read(.{
    .sql = "SELECT action.action_id,action.parent_operation_id,operation.turn_id,action.task_server AS server,action.task_id,action.task_ttl_ms AS ttl_ms," ++
        "action.task_poll_interval_ms AS poll_interval_ms,action.task_handed_at AS handed_at " ++
        "FROM action_operation action JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
        "WHERE action.action_id>?1 AND action.task_handed_at IS NOT NULL AND action.resolution_code IS NULL AND " ++ attempted_sql ++ " ORDER BY action.action_id",
    .Args = struct { after: u64 },
    .Row = struct {
        action_id: rsql.Positive,
        parent_operation_id: rsql.Positive,
        turn_id: rsql.Positive,
        server: Bounded(tool_defs.max_server_bytes),
        task_id: Bounded(max_task_id_bytes),
        ttl_ms: ?u64,
        poll_interval_ms: ?u64,
        handed_at: rsql.Positive,
    },
    .cardinality = .each,
});

const Page = struct {
    out: []Open,
    count: usize = 0,

    pub fn visit(page: *Page, row: *const open_tasks.Row) bool {
        page.out[page.count] = .{
            .binding = .{ .turn_id = row.turn_id.get(), .parent_operation_id = row.parent_operation_id.get(), .action_id = row.action_id.get() },
            .server = row.server,
            .task_id = row.task_id,
            .ttl_ms = row.ttl_ms,
            .poll_interval_ms = row.poll_interval_ms,
            .handed_at = row.handed_at.get(),
        };
        page.count += 1;
        return page.count < page.out.len;
    }
};

/// Fill `out` with the open tasks after Action `after`, oldest first; returns how many.
/// A full page means more may follow: ask again after the last one's Action id.
pub fn readOpen(a: anytype, after: u64, out: []Open) !usize {
    std.debug.assert(out.len > 0);
    var page: Page = .{ .out = out };
    a.readEach(open_tasks, .{ .after = after }, out.len, &page);
    try a.run();
    return page.count;
}
