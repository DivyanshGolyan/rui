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

const chat_joins = "JOIN session s ON s.session_ref=action.session_ref JOIN session_state s_state ON s_state.session_ref=s.session_ref ";

const oldest_due = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT action.action_id,action.app_wait_until AS wait_until," ++ rsql.session_head_columns ++ " FROM action_operation action " ++ chat_joins ++
        "WHERE action.app_wait_until IS NOT NULL AND action.app_wait_until<=?1 AND (?2 IS NULL OR action.action_id=?2) ORDER BY action.app_wait_until,action.action_id LIMIT 1",
    .Args = struct { now_ms: u64, action_id: ?u64 = null },
    .Row = struct { action_id: rsql.Positive, wait_until: u64, session: rsql.SessionHead },
    .cardinality = .optional,
});

const oldest_waiting = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT action.action_id,action.app_wait_ms AS wait_ms,action.parent_operation_id,operation.turn_id,action.background_position IS NOT NULL AS background," ++
        "action.attempt_ordinal<>0 AS claimed," ++ rules.render(action.directStop("action")) ++ " AS direct_stop," ++
        rsql.session_head_columns ++ " " ++
        "FROM action_operation action " ++
        "JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++ chat_joins ++
        "WHERE action.app_wait_until IS NOT NULL AND action.app_wait_until<=?1 AND (?2 IS NULL OR action.action_id=?2) AND action.resolution_code IS NULL " ++
        "ORDER BY action.app_wait_until,action.action_id LIMIT 1",
    .Args = struct { now_ms: u64, action_id: ?u64 = null },
    .Row = struct { action_id: rsql.Positive, wait_ms: u64, parent_operation_id: rsql.Positive, turn_id: rsql.Positive, background: bool, claimed: bool, direct_stop: bool, session: rsql.SessionHead },
    .cardinality = .optional,
});

pub const Deadline = struct { action_id: u64, wait_until: u64 };

pub const HomeWait = struct {
    const waiting = rsql.Read(.{
        .loop_debt = true,
        .sql = "SELECT action.action_id,action.session_ref AS session,action.app_wait_until AS wait_until FROM action_operation action " ++ chat_joins ++ "WHERE action.app_wait_until IS NOT NULL ORDER BY action.app_wait_until,action.action_id",
        .Args = struct {},
        .Row = struct { action_id: rsql.Positive, session: Bounded(@import("../../change_ring.zig").id_bytes), wait_until: u64 },
        .cardinality = .each,
    });
    home: @import("../../store_slice.zig").Home,
    due: ?Deadline = null,

    pub fn queue(scan: *HomeWait, reader: anytype) void {
        reader.readEach(waiting, .{}, std.math.maxInt(u64), scan);
    }

    pub fn visit(scan: *HomeWait, row: *const waiting.Row) bool {
        if (!scan.home.owns(&row.session.bytes)) return true;
        scan.due = .{ .action_id = row.action_id.get(), .wait_until = row.wait_until };
        return false;
    }
};

const max_expired_text_bytes = 96;

const Stage = enum { unclaimed, claimed };

fn expiredText(stage: Stage, wait_ms: u64, buffer: *[max_expired_text_bytes]u8) []const u8 {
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

pub const Expiry = struct {
    value: content.Import = undefined,
    text_bytes: [max_expired_text_bytes]u8 = undefined,
    text: []const u8 = &.{},

    pub fn beginIfDue(e: *Expiry, r: anytype, id: u64, held: *const action.held_facts.Row, completion: *turn_domain.stopped_turn.Result) !bool {
        if (held.runner != .app) return false;
        const until = held.wait_until orelse return error.CorruptStore;
        if (try r.milliseconds() < until) return false;
        e.beginHeld(r, id, held.turn_id.get(), held.wait_ms orelse return error.CorruptStore, held.direct_stop, completion);
        return true;
    }

    fn beginHeld(e: *Expiry, r: anytype, id: u64, turn_id: u64, wait_ms: u64, direct_stop: bool, completion: *turn_domain.stopped_turn.Result) void {
        e.lookup(r, if (direct_stop) action.stopped_text else expiredText(.claimed, wait_ms, &e.text_bytes));
        r.read(turn_domain.stopped_turn, .{ .turn_id = turn_id, .resolving_action_id = id }, completion);
    }

    fn lookup(e: *Expiry, r: anytype, text: []const u8) void {
        e.text = text;
        e.value = .ofBytes(text, false);
        content.lookup(r, &e.value);
    }

    fn save(e: *Expiry, r: anytype) !u64 {
        if (r.faults().content_import) return error.InjectedContentImportFailure;
        return content.singleChunk(r, &e.value, e.text);
    }

    pub fn finishHeld(e: *Expiry, r: anytype, final: *sourced_input.Final, id: u64, held: *const action.held_facts.Row, completion: turn_domain.stopped_turn.Result) !void {
        const content_id = try e.save(r);
        try action.endHeld(r, final, id, held, completion, content_id, e.value.sized(), .indeterminate);
        app_call.endWait(r, id, held.session);
        if (r.faults().before_commit) return error.InjectedCommitFailure;
    }
};

pub const ExpireOne = struct {
    pub const rounds = transition.rounds(.{ .facts = .{.always}, .content = .{.branch} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub const scans_sessions: transition.Scan = .routed;
    pub const begin: ?rounds.At = .facts;
    pub const Input = oldest_due.Args;
    pub const Result = transition.Routed(bool);
    pub const Ordinary = store_core.Ordinary.none;
    pub const Guards = error{ActionSelectionChanged};
    pub const Declined = error{};

    input: Input,
    due: oldest_due.Result = null,
    waiting: oldest_waiting.Result = null,
    held: action.held_facts.Result = null,
    completion: turn_domain.stopped_turn.Result = null,
    expiry: Expiry = .{},
    final_input: sourced_input.Final = .{},
    ended: bool = false,

    pub fn step(t: *ExpireOne, r: *transition.Round(ExpireOne), ran: ?rounds.At) !transition.Next(ExpireOne) {
        const at = ran orelse {
            r.read(oldest_due, t.input, &t.due);
            r.read(oldest_waiting, .{ .now_ms = t.input.now_ms, .action_id = t.input.action_id }, &t.waiting);
            return .{ .round = .facts };
        };
        const due = t.due orelse return .{ .done = .{ .done = false } };
        const waiting = t.waiting orelse {
            if (r.discovered(&due.session.ref)) |away| return .{ .done = .{ .routed = away } };
            app_call.endWait(r, due.action_id.get(), due.session);
            t.ended = true;
            return .commit;
        };
        const action_id = waiting.action_id.get();
        if (r.discovered(&waiting.session.ref)) |away| return .{ .done = .{ .routed = away } };
        if (at == .facts) {
            if (waiting.claimed) {
                t.expiry.beginHeld(r, action_id, waiting.turn_id.get(), waiting.wait_ms, waiting.direct_stop, &t.completion);
                r.read(action.held_facts, .{ .action_id = action_id, .session = &t.waiting.?.session.ref }, &t.held);
            } else {
                t.expiry.lookup(r, expiredText(.unclaimed, waiting.wait_ms, &t.expiry.text_bytes));
            }
            return .{ .round = .content };
        }
        if (waiting.claimed) {
            const held = &(t.held orelse return error.ActionSelectionChanged);
            try t.expiry.finishHeld(r, &t.final_input, action_id, held, t.completion);
        } else {
            const content_id = try t.expiry.save(r);
            try action.queueLocalResolution(r, .{
                .session = waiting.session.ref,
                .action_id = action_id,
                .parent_operation_id = waiting.parent_operation_id.get(),
                .turn_id = waiting.turn_id.get(),
            }, waiting.session, .refused(content_id, t.expiry.value.sized()), waiting.background, null);
            try t.final_input.admit(r, &waiting.session, action_id, content_id, t.expiry.value.sized(), .{ .background = waiting.background, .stopped = false });
            app_call.endWait(r, action_id, waiting.session);
            if (r.faults().before_commit) return error.InjectedCommitFailure;
        }
        t.ended = true;
        return .commit;
    }

    pub fn committed(t: *const ExpireOne) Result {
        return .{ .done = t.ended };
    }
};

const offered = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT @ordered action.action_id,action.app_wait_ms AS wait_ms,tool.name,tool.remote_name,tool.owner,tool.server,tool.replay,tool.restart_limit,tool.wait_ms AS record_wait_ms," ++
        "description.digest AS description,input_schema.digest AS input_schema " ++
        "FROM session s @sqlite_index(app_lane) CROSS JOIN action_operation action @index(action_operation_open) ON action.session_ref=s.session_ref " ++
        "JOIN model_call operation ON operation.operation_id=action.parent_operation_id JOIN turn active ON active.turn_id=operation.turn_id " ++
        "JOIN model_output_item tool_call ON tool_call.operation_id=action.parent_operation_id AND tool_call.call_ordinal=action.call_ordinal " ++
        action.callOfferJoinsSql("operation") ++ "AND " ++ action.offered_name_sql ++ " AND tool.owner='app' " ++
        content.Field.join("description", "tool.description_content_id") ++ content.Field.join("input_schema", "tool.input_schema_content_id") ++
        "JOIN session_state state ON state.session_ref=s.session_ref WHERE s.app_lane=?1 " ++
        "AND action.app_wait_until>?2 AND " ++ action.ready_sql ++ " " ++
        "ORDER BY action.action_id",
    .Args = struct { lane: []const u8, now_ms: u64 },
    .Row = struct {
        action_id: rsql.Positive,
        wait_ms: u64,
        name: Bounded(tool_record.max_name_bytes),
        remote_name: Bounded(tool_record.max_remote_bytes),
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
    .loop_debt = true,
    .sql = "SELECT action.parent_operation_id,operation.turn_id," ++ rsql.session_head_columns ++ " FROM action_operation action " ++
        "JOIN model_call operation ON operation.operation_id=action.parent_operation_id JOIN turn active ON active.turn_id=operation.turn_id " ++
        "JOIN session s ON s.session_ref=action.session_ref JOIN session_state s_state ON s_state.session_ref=s.session_ref WHERE action.action_id=?1 AND " ++ action.ready_sql,
    .Args = struct { action_id: u64 },
    .Row = struct { parent_operation_id: rsql.Positive, turn_id: rsql.Positive, session: rsql.SessionHead },
    .cardinality = .optional,
});

const OfferedChoice = struct {
    served: []const [32]u8,
    chosen: ?struct { action_id: u64, wait_ms: u64, name: Bounded(tool_record.max_name_bytes) } = null,
    corrupt: bool = false,

    pub fn visit(choice: *OfferedChoice, row: *const offered.Row) bool {
        const policy = (tool_set.storedAppPolicy(row.owner, row.replay.slice(), row.restart_limit, row.record_wait_ms) catch null) orelse {
            choice.corrupt = true;
            return false;
        };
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

pub const max_served = 64;

const held_by_handle = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT action.action_id,action.parent_operation_id,operation.turn_id," ++ rsql.session_head_columns ++ "," ++
        "(" ++ action.offeredCallSelectSql("action", "operation", "tool.name") ++ " LIMIT 1) AS name FROM action_operation action " ++
        "JOIN model_call operation ON operation.operation_id=action.parent_operation_id JOIN session s ON s.session_ref=action.session_ref JOIN session_state s_state ON s_state.session_ref=s.session_ref " ++
        "WHERE action.sender_handle=?1 AND action.resolution_code IS NULL AND action.attempt_ordinal=1",
    .Args = struct { handle: []const u8 },
    .Row = struct { action_id: rsql.Positive, parent_operation_id: rsql.Positive, turn_id: rsql.Positive, session: rsql.SessionHead, name: ?Bounded(tool_record.max_name_bytes) },
    .cardinality = .optional,
});

pub const Claimed = struct { binding: ActionAttemptBinding, session: rsql.SessionHead, name: Bounded(tool_record.max_name_bytes) };

fn claimedOf(held: @typeInfo(held_by_handle.Result).optional.child) !Claimed {
    return .{
        .binding = .{ .session = held.session.ref, .action_id = held.action_id.get(), .parent_operation_id = held.parent_operation_id.get(), .turn_id = held.turn_id.get() },
        .session = held.session,
        .name = held.name orelse return error.CorruptStore,
    };
}

pub const Held = struct {
    handle: *const [app_call.handle_bytes]u8,
    row: held_by_handle.Result = null,

    pub fn queue(t: *Held, r: anytype) void {
        r.read(held_by_handle, .{ .handle = t.handle }, &t.row);
    }

    pub fn result(t: *const Held) !?Claimed {
        return if (t.row) |found| try claimedOf(found) else null;
    }
};

pub fn heldBy(a: anytype, handle: *const [app_call.handle_bytes]u8) !?Claimed {
    var lookup: Held = .{ .handle = handle };
    lookup.queue(a);
    try a.run();
    return lookup.result();
}

pub const ClaimNext = struct {
    pub const client_operation = .app_claim;
    pub const rounds = transition.rounds(.{ .scan = .{.always}, .facts = .{.branch} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub const scans_sessions: transition.Scan = .routed;
    pub const begin: ?rounds.At = .scan;
    pub const Input = struct {
        lane: []const u8,
        served: []const [32]u8,
        handle: *const [app_call.handle_bytes]u8,
        clock: Clock,
        open: ?app_call.OpenLine = null,
        ordering: Ordering = .direct,
    };
    pub const Clock = union(enum) {
        at: u64,
        real: std.Io,

        fn millis(clock: Clock) u64 {
            return switch (clock) {
                .at => |at| at,
                .real => |io| @intCast(@max(std.Io.Clock.real.now(io).toMilliseconds(), 0)),
            };
        }
    };
    pub const Ordering = union(enum) {
        direct,
        discovery,
        session: @import("../access.zig").Id,

        fn covers(ordering: Ordering, session: *const @import("../access.zig").Id) bool {
            return switch (ordering) {
                .direct => true,
                .discovery => false,
                .session => |queued| std.mem.eql(u8, &queued, session),
            };
        }
    };
    pub const Result = transition.Routed(?Claimed);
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
            r.readEach(offered, .{ .lane = t.input.lane, .now_ms = t.input.clock.millis() }, std.math.maxInt(u64), &t.choice);
            return .{ .round = .scan };
        };
        if (t.held) |found| {
            if (t.redirect(r, &found.session.ref)) |away| return .{ .done = .{ .routed = away } };
            t.claimed = try claimedOf(found);
            return .{ .done = .{ .done = t.claimed } };
        }
        if (t.choice.corrupt) return error.CorruptStore;
        const chosen = t.choice.chosen orelse return .{ .done = .{ .done = null } };
        if (at == .scan) {
            r.read(claim_facts, .{ .action_id = chosen.action_id }, &t.facts);
            return .{ .round = .facts };
        }
        const found = t.facts orelse return error.ActionSelectionChanged;
        if (t.redirect(r, &found.session.ref)) |away| return .{ .done = .{ .routed = away } };
        if (t.input.open) |open| if (!open.holds(t.input.handle)) return .{ .done = .{ .done = null } };
        try action.queueAttempt(r, .{ .action_id = chosen.action_id, .sender_handle = t.input.handle, .session = found.session, .timeout_ms = chosen.wait_ms });
        t.claimed = .{
            .binding = .{ .session = found.session.ref, .action_id = chosen.action_id, .parent_operation_id = found.parent_operation_id.get(), .turn_id = found.turn_id.get() },
            .session = found.session,
            .name = chosen.name,
        };
        return .commit;
    }

    fn redirect(t: *const ClaimNext, r: *transition.Round(ClaimNext), session: *const @import("../access.zig").Id) ?@import("../access.zig").Id {
        if (!t.input.ordering.covers(session)) return session.*;
        return r.discovered(session);
    }

    pub fn committed(t: *const ClaimNext) Result {
        return .{ .done = t.claimed };
    }
};
