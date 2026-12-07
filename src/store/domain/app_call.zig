//! App calls: Actions whose runner is the app. A call waits as a row in `app_call`, so it holds
//! no custody record and no Active Capacity credit. Its wait limit (the frozen record's
//! `wait_ms`) runs from when it is ready: when it was written authorized, or when ask mode
//! allowed it. A call nobody answers by then settles `failed` with text naming the wait.
//! Every other path (stop, deny, background) resolves the Action as for any runner; the row's
//! deadline then passes harmlessly and the expiry clears it.

const std = @import("std");
const rsql = @import("../rsql.zig");
const transition = @import("../transition.zig");
const store_core = @import("../Store.zig");
const action = @import("action.zig");
const content = @import("content.zig");
const sourced_input = @import("sourced_input.zig");

const insert = rsql.Write(.{
    .sql = "INSERT INTO app_call(action_id,wait_ms,wait_until) SELECT ?1,tool.wait_ms,CASE WHEN ?4 THEN @now*1000+tool.wait_ms END " ++
        "FROM model_operation operation JOIN tool_set_member member ON member.tool_set_id=operation.tool_set_id " ++
        "JOIN tool_record tool ON tool.tool_record_id=member.tool_record_id WHERE operation.operation_id=?2 AND tool.name=?3 AND tool.owner='app'",
    .Args = struct { action_id: u64, operation_id: u64, name: []const u8, ready: bool },
    .expect = .{ .counted = .{ .otherwise = error.CorruptStore } },
});

/// Writes the row beside its Action, in the transaction that writes the Action. The wait limit is the
/// frozen offer's record's, so a later declaration never changes a call already made.
pub fn record(a: anytype, action_id: u64, operation_id: u64, name: []const u8, ready: bool) void {
    a.writeCount(insert, .{ .action_id = action_id, .operation_id = operation_id, .name = name, .ready = ready }, 1);
    if (ready) noteWaits(a);
}

/// Tells the Host's deadline reader that this transaction changed a wait. A transaction that rolls
/// back only costs the Host one more read.
fn noteWaits(a: anytype) void {
    const T = @typeInfo(@TypeOf(a)).pointer.child;
    if (comptime @hasDecl(T, "noteAppCallWaits")) a.noteAppCallWaits() else a.store.noteAppCallWaits();
}

const next_due = rsql.Read(.{
    .sql = "SELECT wait_until FROM app_call WHERE wait_until IS NOT NULL ORDER BY wait_until LIMIT 1",
    .Args = struct {},
    .Row = struct { wait_until: u64 },
    .cardinality = .optional,
});

/// When the earliest wait ends, in Unix milliseconds; null when no call waits.
pub fn nextDue(a: anytype) !?u64 {
    var row: next_due.Result = null;
    a.read(next_due, .{}, &row);
    try a.run();
    return if (row) |found| found.wait_until else null;
}

const start_wait = rsql.Write(.{
    .sql = "UPDATE app_call SET wait_until=@now*1000+wait_ms WHERE action_id=?1 AND wait_until IS NULL",
    .Args = struct { action_id: u64 },
    .expect = .{ .at_most = 1 },
});

/// An allowed Action starts its wait now when it is an app call; any other Action has no row.
pub fn allowed(a: anytype, action_id: u64) void {
    a.write(start_wait, .{ .action_id = action_id });
    noteWaits(a);
}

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

pub const max_expired_text_bytes = 64;

/// The result the model reads when no app answered in time. It names the stage and the limit.
pub fn expiredText(wait_ms: u64, buffer: *[max_expired_text_bytes]u8) []const u8 {
    const Unit = struct { ms: u64, name: []const u8 };
    const units = [_]Unit{ .{ .ms = 3_600_000, .name = "hour" }, .{ .ms = 60_000, .name = "minute" }, .{ .ms = 1_000, .name = "second" } };
    for (units) |unit| if (wait_ms % unit.ms == 0) {
        const count = wait_ms / unit.ms;
        return std.fmt.bufPrint(buffer, "No app claimed this call within {d} {s}{s}.", .{ count, unit.name, if (count == 1) "" else "s" }) catch unreachable;
    };
    return std.fmt.bufPrint(buffer, "No app claimed this call within {d} ms.", .{wait_ms}) catch unreachable;
}

test "the expiry text names the wait in its largest whole unit" {
    var buffer: [max_expired_text_bytes]u8 = undefined;
    const cases = [_]struct { u64, []const u8 }{
        .{ 900_000, "No app claimed this call within 15 minutes." },
        .{ 60_000, "No app claimed this call within 1 minute." },
        .{ 3_600_000, "No app claimed this call within 1 hour." },
        .{ 7_200_000, "No app claimed this call within 2 hours." },
        .{ 90_000, "No app claimed this call within 90 seconds." },
        .{ 1_000, "No app claimed this call within 1 second." },
        .{ 1_500, "No app claimed this call within 1500 ms." },
        .{ std.math.maxInt(u64), "No app claimed this call within 18446744073709551615 ms." },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case[1], expiredText(case[0], &buffer));
}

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
    text_bytes: [max_expired_text_bytes]u8 = undefined,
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
            noteWaits(r);
            t.ended = true;
            return .commit;
        };
        if (at == .facts) {
            t.text = expiredText(waiting.wait_ms, &t.text_bytes);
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
        noteWaits(r);
        if (r.faults().before_commit) return error.InjectedCommitFailure;
        t.ended = true;
        return .commit;
    }

    pub fn committed(t: *const ExpireOne) Result {
        return t.ended;
    }
};
