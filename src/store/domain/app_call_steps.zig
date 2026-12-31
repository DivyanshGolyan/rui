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

pub const Suspended = struct {
    const limit = 8;
    const eligible = rsql.Read(.{
        .loop_debt = true,
        .sql = "SELECT action.action_id," ++ rsql.session_head_columns ++ " FROM action_operation action @index(action_operation_open) " ++
            "JOIN model_call operation ON operation.operation_id=action.parent_operation_id JOIN turn active ON active.turn_id=operation.turn_id " ++
            chat_joins ++
            "WHERE action.session_ref=?1 AND action.resolved_at IS NULL AND action.action_id<=?2 AND action.app_wait_ms IS NOT NULL " ++
            "AND action.app_wait_until IS NULL AND " ++ action.ready_sql ++ " ORDER BY action.action_id LIMIT " ++ std.fmt.comptimePrint("{d}", .{limit}),
        .Args = struct { session: []const u8, last: u64 },
        .Row = struct { action_id: rsql.Positive, session: rsql.SessionHead },
        .cardinality = .{ .at_most = limit },
    });

    sessions: [rsql.HeadsRead.capacity]@import("../../change_ring.zig").Id = undefined,
    count: usize = 0,
    last: u64 = 0,
    found: eligible.Result = undefined,

    pub fn begin(self: *Suspended, through: u64, sessions: []const @import("../../change_ring.zig").Id) void {
        self.last = through;
        self.count = sessions.len;
        @memcpy(self.sessions[0..sessions.len], sessions);
    }

    pub fn advance(self: *Suspended, a: anytype, read: bool) !bool {
        if (read) {
            for (self.found.slice()) |row| try app_call.allowed(a, row.action_id.get(), row.session);
            if (self.found.len < limit) self.count -= 1;
        }
        if (self.count == 0) return false;
        a.read(eligible, .{ .session = &self.sessions[self.count - 1], .last = self.last }, &self.found);
        return true;
    }
};

const due_call = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT action.action_id,action.app_wait_ms AS wait_ms,action.parent_operation_id,operation.turn_id,action.background_position IS NOT NULL AS background," ++
        "action.resolution_code IS NOT NULL AS resolved,action.attempt_ordinal<>0 AS claimed," ++ rules.render(action.directStop("action")) ++ " AS direct_stop," ++
        rsql.session_head_columns ++ " " ++
        "FROM action_operation action " ++
        "LEFT JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++ chat_joins ++
        "WHERE action.action_id=?2 AND action.app_wait_until IS NOT NULL AND action.app_wait_until<=?1",
    .Args = struct { now_ms: u64, action_id: u64 },
    .Row = struct { action_id: rsql.Positive, wait_ms: u64, parent_operation_id: rsql.Positive, turn_id: ?rsql.Positive, background: bool, resolved: bool, claimed: bool, direct_stop: bool, session: rsql.SessionHead },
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

pub const ExpireOne = struct {
    pub const rounds = transition.rounds(.{ .facts = .{.always}, .content = .{.branch} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub const scans_sessions: transition.Scan = .routed;
    pub const begin: ?rounds.At = .facts;
    pub const Input = due_call.Args;
    pub const Result = transition.Routed(bool);
    pub const Ordinary = store_core.Ordinary.none;
    pub const Guards = error{ActionSelectionChanged};
    pub const Declined = error{};

    input: Input,
    waiting: due_call.Result = null,
    held: action.held_facts.Result = null,
    completion: turn_domain.stopped_turn.Result = null,
    expiry: action.AppExpiry = .{},
    final_input: sourced_input.Final = .{},
    ended: bool = false,

    pub fn step(t: *ExpireOne, r: *transition.Round(ExpireOne), ran: ?rounds.At) !transition.Next(ExpireOne) {
        const at = ran orelse {
            r.read(due_call, t.input, &t.waiting);
            return .{ .round = .facts };
        };
        const waiting = t.waiting orelse return .{ .done = .{ .done = false } };
        const action_id = waiting.action_id.get();
        if (r.discovered(&waiting.session.ref)) |away| return .{ .done = .{ .routed = away } };
        if (waiting.resolved or waiting.turn_id == null) {
            app_call.endWait(r, action_id, waiting.session);
            t.ended = true;
            return .commit;
        }
        if (at == .facts) {
            if (waiting.claimed) {
                t.expiry.beginHeld(r, action_id, waiting.turn_id.?.get(), waiting.wait_ms, waiting.direct_stop, &t.completion);
                r.read(action.held_facts, .{ .action_id = action_id, .session = &t.waiting.?.session.ref }, &t.held);
            } else {
                t.expiry.beginUnclaimed(r, waiting.wait_ms);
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
                .turn_id = waiting.turn_id.?.get(),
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
        "AND action.app_wait_until>?2 AND " ++ action.claimable_app_sql ++ " " ++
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
        "JOIN session s ON s.session_ref=action.session_ref JOIN session_state s_state ON s_state.session_ref=s.session_ref WHERE action.action_id=?1 AND " ++ action.claimable_app_sql,
    .Args = struct { action_id: u64 },
    .Row = struct { parent_operation_id: rsql.Positive, turn_id: rsql.Positive, session: rsql.SessionHead },
    .cardinality = .optional,
});

const OfferedChoice = struct {
    served: []const tool_record.app_tools.Served,
    result: union(enum) {
        idle,
        mismatch: Bounded(tool_record.max_name_bytes),
        chosen: struct { action_id: u64, wait_ms: u64, name: Bounded(tool_record.max_name_bytes) },
        corrupt,
    } = .idle,

    pub fn visit(choice: *OfferedChoice, row: *const offered.Row) bool {
        const policy = (tool_set.storedAppPolicy(row.owner, row.replay.slice(), row.restart_limit, row.record_wait_ms) catch null) orelse {
            choice.result = .corrupt;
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
        for (choice.served) |*served| {
            if (!served.name.eql(row.name.slice())) continue;
            if (std.mem.eql(u8, &served.digest, &digest)) {
                choice.result = .{ .chosen = .{ .action_id = row.action_id.get(), .wait_ms = row.wait_ms, .name = row.name } };
                return false;
            }
            if (choice.result == .idle) choice.result = .{ .mismatch = row.name };
        }
        return true;
    }
};

pub const max_served = tool_record.app_tools.Served.max_count;

const claim_by_handle = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT action.action_id,action.parent_operation_id,operation.turn_id,action.resolution_code IS NOT NULL AS resolved,action.app_wait_until AS wait_until," ++ rsql.session_head_columns ++ "," ++
        "(" ++ action.offeredCallSelectSql("action", "operation", "tool.name") ++ " LIMIT 1) AS name FROM action_operation action " ++
        "JOIN model_call operation ON operation.operation_id=action.parent_operation_id JOIN session s ON s.session_ref=action.session_ref JOIN session_state s_state ON s_state.session_ref=s.session_ref " ++
        "WHERE action.sender_handle=?1 AND action.attempt_ordinal=1",
    .Args = struct { handle: []const u8 },
    .Row = struct { action_id: rsql.Positive, parent_operation_id: rsql.Positive, turn_id: rsql.Positive, resolved: bool, wait_until: ?u64, session: rsql.SessionHead, name: ?Bounded(tool_record.max_name_bytes) },
    .cardinality = .optional,
});

pub const Claimed = struct { binding: ActionAttemptBinding, session: rsql.SessionHead, name: Bounded(tool_record.max_name_bytes) };

fn activeClaim(held: claim_by_handle.Row) !?Claimed {
    if (held.resolved) return null;
    return .{
        .binding = .{ .session = held.session.ref, .action_id = held.action_id.get(), .parent_operation_id = held.parent_operation_id.get(), .turn_id = held.turn_id.get() },
        .session = held.session,
        .name = held.name orelse return error.CorruptStore,
    };
}

pub const Held = struct {
    handle: *const [app_call.handle_bytes]u8,
    row: claim_by_handle.Result = null,

    pub fn queue(t: *Held, r: anytype) void {
        r.read(claim_by_handle, .{ .handle = t.handle }, &t.row);
    }

    pub fn result(t: *const Held) !?Claimed {
        return if (t.row) |found| try activeClaim(found) else null;
    }
};

pub fn heldBy(a: anytype, handle: *const [app_call.handle_bytes]u8) !?Claimed {
    var lookup: Held = .{ .handle = handle };
    lookup.queue(a);
    try a.run();
    return lookup.result();
}

pub const ClaimResult = union(enum) {
    idle,
    claimed: Claimed,
    mismatch: Bounded(tool_record.max_name_bytes),
};

pub const ClaimNext = struct {
    pub const client_operation = .app_claim;
    pub const rounds = transition.rounds(.{ .scan = .{.always}, .facts = .{.branch} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub const scans_sessions: transition.Scan = .routed;
    pub const begin: ?rounds.At = .scan;
    pub const Input = struct {
        lane: []const u8,
        served: []const tool_record.app_tools.Served,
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
    pub const Result = transition.Routed(ClaimResult);
    pub const Ordinary = store_core.Ordinary.none;
    pub const Guards = error{ActionSelectionChanged};
    pub const Declined = error{};

    input: Input,
    choice: OfferedChoice = undefined,
    held: claim_by_handle.Result = null,
    facts: claim_facts.Result = null,
    claimed: Claimed = undefined,

    pub fn step(t: *ClaimNext, r: *transition.Round(ClaimNext), ran: ?rounds.At) !transition.Next(ClaimNext) {
        const at = ran orelse {
            t.choice = .{ .served = t.input.served };
            r.read(claim_by_handle, .{ .handle = t.input.handle }, &t.held);
            r.readEach(offered, .{ .lane = t.input.lane, .now_ms = t.input.clock.millis() }, std.math.maxInt(u64), &t.choice);
            return .{ .round = .scan };
        };
        if (t.held) |found| {
            if (t.redirect(r, &found.session.ref)) |away| return .{ .done = .{ .routed = away } };
            const held = try activeClaim(found) orelse return .{ .done = .{ .done = .idle } };
            if (found.wait_until) |until| {
                if (action.AppExpiry.due(until, t.input.clock.millis())) return .{ .done = .{ .done = .idle } };
            }
            return .{ .done = .{ .done = .{ .claimed = held } } };
        }
        const chosen = switch (t.choice.result) {
            .corrupt => return error.CorruptStore,
            .idle => return .{ .done = .{ .done = .idle } },
            .mismatch => |name| return .{ .done = .{ .done = .{ .mismatch = name } } },
            .chosen => |call| call,
        };
        if (at == .scan) {
            r.read(claim_facts, .{ .action_id = chosen.action_id }, &t.facts);
            return .{ .round = .facts };
        }
        const found = t.facts orelse return error.ActionSelectionChanged;
        if (t.redirect(r, &found.session.ref)) |away| return .{ .done = .{ .routed = away } };
        if (t.input.open) |open| if (!open.holds(t.input.handle)) return .{ .done = .{ .done = .idle } };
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
        return .{ .done = .{ .claimed = t.claimed } };
    }
};
