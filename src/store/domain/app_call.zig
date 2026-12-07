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
const tool_set = @import("tool_set.zig");
const turn_domain = @import("turn.zig");
const Bounded = @import("../../bounded.zig").Bounded;
const tool_record = @import("../../tool_record.zig");
const rules = @import("../rules/rule.zig");
const ActionAttemptBinding = @import("../../attempt.zig").ActionAttemptBinding;

pub const handle_bytes = 32;

/// A range of claim handles, `low` inclusive and `high` exclusive.
pub const Range = struct { low: [handle_bytes]u8, high: [handle_bytes]u8 };

/// A Host instance's claimant number: the first four bytes of its instance id.
pub fn instanceNumber(instance: [16]u8) u32 {
    return std.mem.readInt(u32, instance[0..4], .big);
}

/// The claimant line a handle names, from its second 8 hex digits.
pub fn lineOf(handle: []const u8) ?u32 {
    if (handle.len != handle_bytes) return null;
    return std.fmt.parseInt(u32, handle[8..16], 16) catch null;
}

/// Whether a claimant line of this Host is still open; the Host owns the answer.
pub const OpenLine = struct {
    context: *const anyopaque,
    contains: *const fn (context: *const anyopaque, line: u64) bool,
};

/// Who holds a claimed call. Its handle is the attempt's `sender_handle`: 8 hex digits of the Host
/// instance, 8 of the claimant line, then 16 of the claim. So the settle guard checks a claimant like
/// any attempt's sender, and a line's or an instance's claims are one prefix range of the handle index.
pub const Claimant = struct {
    instance: u32,
    line: u32,

    pub fn handle(self: Claimant, claim: u64) [handle_bytes]u8 {
        var out: [handle_bytes]u8 = undefined;
        _ = std.fmt.bufPrint(&out, "{x:0>8}{x:0>8}{x:0>16}", .{ self.instance, self.line, claim }) catch unreachable;
        return out;
    }

    /// Every claim any line of this Host instance made.
    pub fn instanceRange(instance: u32) Range {
        var prefix: [8]u8 = undefined;
        _ = std.fmt.bufPrint(&prefix, "{x:0>8}", .{instance}) catch unreachable;
        return prefixRange(&prefix);
    }

    fn prefixRange(prefix: []const u8) Range {
        var range: Range = .{ .low = @splat('0'), .high = @splat('0') };
        @memcpy(range.low[0..prefix.len], prefix);
        @memcpy(range.high[0..prefix.len], prefix);
        // 'g' sorts after every hex digit, so the range holds exactly the handles with this prefix.
        range.high[prefix.len] = 'g';
        return range;
    }
};

test "a claimant's handles name its line and fall in its instance's range, and no other instance's" {
    const claimant: Claimant = .{ .instance = 0xa1b2c3d4, .line = 7 };
    const handle = claimant.handle(0xffff_ffff_ffff_ffff);
    try std.testing.expectEqualStrings("a1b2c3d400000007ffffffffffffffff", &handle);
    const inside = struct {
        fn check(range: Range, value: []const u8) bool {
            return std.mem.order(u8, &range.low, value) != .gt and std.mem.order(u8, value, &range.high) == .lt;
        }
    }.check;
    try std.testing.expectEqual(@as(?u32, 7), lineOf(&handle));
    try std.testing.expectEqual(@as(?u32, 0xffff_ffff), lineOf(&(Claimant{ .instance = 0, .line = 0xffff_ffff }).handle(0)));
    try std.testing.expectEqual(@as(?u32, null), lineOf("a1b2c3d4"));
    try std.testing.expect(inside(Claimant.instanceRange(0xa1b2c3d4), &handle));
    try std.testing.expect(inside(Claimant.instanceRange(0xa1b2c3d4), &claimant.handle(0)));
    try std.testing.expect(!inside(Claimant.instanceRange(0xa1b2c3d5), &handle));
    try std.testing.expect(!inside(Claimant.instanceRange(0xa1b2c3d3), &handle));
}

/// What the model reads when the line that claimed a call closed before the app answered.
pub const cut_off_text = "The app's connection closed while it held this call. The app may have run it; it was not automatically repeated.";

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

pub const max_expired_text_bytes = 96;

/// Whether an app claimed the call before its wait ended.
pub const Stage = enum { unclaimed, claimed };

/// The result the model reads when no app answered in time. It names the stage and the limit.
pub fn expiredText(stage: Stage, wait_ms: u64, buffer: *[max_expired_text_bytes]u8) []const u8 {
    const lead = switch (stage) {
        .unclaimed => "No app claimed this call within",
        .claimed => "The app claimed this call but did not answer within",
    };
    const Unit = struct { ms: u64, name: []const u8 };
    const units = [_]Unit{ .{ .ms = 3_600_000, .name = "hour" }, .{ .ms = 60_000, .name = "minute" }, .{ .ms = 1_000, .name = "second" } };
    for (units) |unit| if (wait_ms % unit.ms == 0) {
        const count = wait_ms / unit.ms;
        return std.fmt.bufPrint(buffer, "{s} {d} {s}{s}.", .{ lead, count, unit.name, if (count == 1) "" else "s" }) catch unreachable;
    };
    return std.fmt.bufPrint(buffer, "{s} {d} ms.", .{ lead, wait_ms }) catch unreachable;
}

test "the expiry text names the stage and the wait in its largest whole unit" {
    var buffer: [max_expired_text_bytes]u8 = undefined;
    const cases = [_]struct { Stage, u64, []const u8 }{
        .{ .unclaimed, 900_000, "No app claimed this call within 15 minutes." },
        .{ .unclaimed, 60_000, "No app claimed this call within 1 minute." },
        .{ .unclaimed, 3_600_000, "No app claimed this call within 1 hour." },
        .{ .unclaimed, 7_200_000, "No app claimed this call within 2 hours." },
        .{ .unclaimed, 90_000, "No app claimed this call within 90 seconds." },
        .{ .unclaimed, 1_000, "No app claimed this call within 1 second." },
        .{ .unclaimed, 1_500, "No app claimed this call within 1500 ms." },
        .{ .unclaimed, std.math.maxInt(u64), "No app claimed this call within 18446744073709551615 ms." },
        .{ .claimed, 600_000, "The app claimed this call but did not answer within 10 minutes." },
        .{ .claimed, std.math.maxInt(u64), "The app claimed this call but did not answer within 18446744073709551615 ms." },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case[2], expiredText(case[0], case[1], &buffer));
}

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
        const action_id = waiting.action_id.get();
        if (at == .facts) {
            t.text = if (waiting.claimed and waiting.direct_stop) action.stopped_text else expiredText(if (waiting.claimed) .claimed else .unclaimed, waiting.wait_ms, &t.text_bytes);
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
        noteWaits(r);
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
pub fn heldBy(a: anytype, handle: *const [handle_bytes]u8) !?Claimed {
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
    pub const Input = struct { lane: []const u8, served: []const [32]u8, handle: *const [handle_bytes]u8, now_ms: u64 };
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
