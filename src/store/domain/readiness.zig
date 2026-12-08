//! The Host's ready set: which Sessions have dispatch work, kept from the Sessions each commit touched instead of
//! scanning every open agent. Plain reads of a batch of Sessions' own rows give the facts `readiness_rule` decides
//! from; the `readiness` statement derives the same answer in SQL, rebuilds the set over every Session with open work
//! when the touched record cannot be trusted, and is the rule's test oracle.
const std = @import("std");
const rsql = @import("../rsql.zig");
const change_ring = @import("../../change_ring.zig");
const connection = @import("../../connection.zig");
const connection_pause = @import("../../connection_pause.zig");
const provider_route = @import("../../provider_route.zig");
const ready_set = @import("../../ready_set.zig");
const Bounded = @import("../../bounded.zig").Bounded;
const session_id = @import("../../session_id.zig");
const model_admission = @import("model_admission.zig");
const action_domain = @import("action.zig");
const sourced_input = @import("sourced_input.zig");
const tool_fulfillment = @import("tool_fulfillment.zig");
const readiness_rule = @import("../../readiness_rule.zig");
const tool_defs = @import("../../tool_record.zig");
const turn_policy = @import("../../turn_policy.zig");
const rules = @import("../rules/rule.zig");
const store_schema = @import("../schema.zig");

fn columnsSql(comptime session: []const u8) []const u8 {
    return "s.session_ref,s.provider," ++
        model_admission.readyMessageSql(session) ++ " AS message," ++
        model_admission.openTurnMessageSql(session) ++ " AS open_turn_message," ++
        model_admission.readyContinuationSql(session) ++ " AS continuation," ++
        action_domain.readyDeclineSql(session) ++ " AS declined," ++
        action_domain.readyCallSql(session, .core) ++ " AS core," ++
        action_domain.readyCallSql(session, .local) ++ " AS local," ++
        action_domain.readyCallSql(session, .mcp) ++ " AS mcp," ++
        action_domain.readyCallSql(session, .bash) ++ " AS bash," ++
        model_admission.retryingSql(session) ++ " AS retrying," ++
        model_admission.retryWaitingSql(session) ++ " AS retry_waiting";
}

const Row = struct {
    session_ref: Bounded(session_id.bytes),
    provider: connection.Name,
    message: ?rsql.Positive,
    open_turn_message: ?rsql.Positive,
    continuation: ?rsql.Positive,
    declined: ?rsql.Positive,
    core: ?rsql.Positive,
    local: ?rsql.Positive,
    mcp: ?rsql.Positive,
    bash: ?rsql.Positive,
    retrying: bool,
    retry_waiting: bool,
};

/// Sessions from `from` on, in Session order: every one when `every`, else those that can have dispatch work (an
/// open Turn, a queued input or an unresolved Action). The rebuild reads every Session with work; test builds read one
/// Session (its own ref, every, one row) to check the plain reads against it.
const readiness = rsql.Read(.{
    .sql = "SELECT " ++ columnsSql("s.session_ref") ++ " FROM session s WHERE s.session_ref>=?1 AND (?2=1 OR s.session_ref IN (" ++
        "SELECT session_ref FROM turn WHERE outcome_code IS NULL UNION " ++
        "SELECT session_ref FROM session_admission WHERE turn_id IS NULL UNION " ++
        "SELECT session_ref FROM action_operation WHERE resolution_code IS NULL)) ORDER BY s.session_ref LIMIT ?3",
    .Args = struct { from: []const u8, every: bool, limit: u64 },
    .Row = Row,
    .cardinality = .each,
    .compound = true,
});

/// Queues a read of every Session with dispatch work into `visitor`.
fn readOpen(reader: anytype, visitor: anytype) void {
    reader.readEach(readiness, .{ .from = "", .every = false, .limit = std.math.maxInt(u63) }, std.math.maxInt(u64), visitor);
}

/// How many Sessions one set of plain reads names: a commit's touched Sessions are read this many at a time.
pub const batch = 8;

const Ref = Bounded(session_id.bytes);
comptime {
    std.debug.assert(session_id.bytes == change_ring.id_bytes);
}

/// The batch's Sessions, `session1` to `session8`; an unused place repeats the last Session.
const Named = blk: {
    var names: [batch][]const u8 = undefined;
    for (&names, 1..) |*name, n| name.* = std.fmt.comptimePrint("session{d}", .{n});
    break :blk @Struct(.auto, null, &names, &@as([batch]type, @splat(Ref)), &@splat(.{}));
};

fn named(ids: []const change_ring.Id) Named {
    std.debug.assert(ids.len != 0 and ids.len <= batch);
    var out: Named = undefined;
    inline for (@typeInfo(Named).@"struct".field_names, 0..) |name, index| {
        @field(out, name) = .{ .bytes = ids[@min(index, ids.len - 1)], .len = session_id.bytes };
    }
    return out;
}

/// ` IN (?1,...,?8)`: the batch's Sessions.
const in_batch = blk: {
    var list: []const u8 = "";
    for (1..batch + 1) |n| list = list ++ (if (n == 1) "" else ",") ++ std.fmt.comptimePrint("?{d}", .{n});
    break :blk " IN (" ++ list ++ ")";
};

/// Per batch Session, rows joined to its open Turn, as `joins` reaches them.
fn openTurnSql(comptime selected: []const u8, comptime joins: []const u8) []const u8 {
    return "SELECT active.session_ref" ++ selected ++ " FROM turn active " ++ joins ++
        "WHERE active.session_ref" ++ in_batch ++ " AND active.outcome_code IS NULL GROUP BY active.session_ref";
}

/// Each named Session with its open Turn, the Turn's current Operation, and the counts over them the rule needs.
const session_facts = rsql.Read(.{
    .sql = "WITH stopped AS (SELECT session_ref,max(admission_cutoff) AS cutoff FROM command WHERE session_ref" ++ in_batch ++ " GROUP BY session_ref)," ++
        "queued AS (SELECT m.session_ref,min(m.admission_id) AS admission_id FROM session_admission m LEFT JOIN stopped ON stopped.session_ref=m.session_ref " ++
        "WHERE m.session_ref" ++ in_batch ++ " AND m.turn_id IS NULL AND (stopped.cutoff IS NULL OR m.admission_id>stopped.cutoff) GROUP BY m.session_ref)," ++
        "owed AS (SELECT child_ref FROM session_stop_owed WHERE child_ref" ++ in_batch ++ " AND settled=0 GROUP BY child_ref)," ++
        "selecting AS (" ++ openTurnSql("", "JOIN command source_stop ON source_stop.session_ref=active.session_ref AND source_stop.selected_turn_id=active.turn_id ") ++ ")," ++
        "responded AS (" ++ openTurnSql("", "JOIN model_operation response ON response.turn_id=active.turn_id AND response.session_ref=active.session_ref AND response.purpose=0 ") ++ ")," ++
        "proposed AS (" ++ openTurnSql(",count(*) AS proposals,sum(CASE WHEN tool_call.rejection_code IS NULL AND " ++ rules.render(tool_fulfillment.actionPosition("action")) ++ " IS NULL THEN 1 ELSE 0 END) AS unanswered", "JOIN model_output_item item ON item.operation_id=active.operation_id AND item.item_ordinal>=0 AND item.session_ref=active.session_ref AND item.item_kind=3 " ++
        "LEFT JOIN model_tool_call tool_call ON tool_call.operation_id=item.operation_id AND tool_call.session_ref=item.session_ref AND tool_call.item_ordinal=item.item_ordinal " ++
        "LEFT JOIN action_operation action ON action.parent_operation_id=tool_call.operation_id AND action.session_ref=tool_call.session_ref AND action.call_ordinal=tool_call.call_ordinal ") ++ ")," ++
        "called AS (" ++ openTurnSql(",count(*) AS calls", "JOIN model_tool_call tool_call ON tool_call.operation_id=active.operation_id AND tool_call.session_ref=active.session_ref ") ++ ") " ++
        "SELECT s.session_ref,s.provider,i.import_id IS NOT NULL AS importing,owed.child_ref IS NOT NULL AS owed,queued.admission_id AS queued," ++
        "active.operation_id AS operation,active.continuation_operation_id IS NOT NULL AND active.continuation_operation_id=active.operation_id AS continues," ++
        "selecting.session_ref IS NOT NULL AS selected,initial.retry_turn_id IS NOT NULL AS retry_start,responded.session_ref IS NOT NULL AS responded," ++
        "current.operation_id IS NOT NULL AND current.session_ref=active.session_ref AS own,current.resolution_code,current.retry_due_at_ms,current.attempt_ordinal," ++
        "coalesce(proposed.proposals,0) AS proposals,coalesce(called.calls,0) AS calls,coalesce(proposed.unanswered,0) AS unanswered " ++
        "FROM session s LEFT JOIN history_import i ON i.session_ref=s.session_ref AND i.sealed_at IS NULL " ++
        "LEFT JOIN turn active ON active.session_ref=s.session_ref AND active.outcome_code IS NULL " ++
        "LEFT JOIN session_admission initial ON initial.admission_id=active.first_admission_id AND initial.session_ref=active.session_ref " ++
        "LEFT JOIN model_operation current ON current.operation_id=active.operation_id " ++
        "LEFT JOIN owed ON owed.child_ref=s.session_ref LEFT JOIN queued ON queued.session_ref=s.session_ref " ++
        "LEFT JOIN selecting ON selecting.session_ref=s.session_ref LEFT JOIN responded ON responded.session_ref=s.session_ref " ++
        "LEFT JOIN proposed ON proposed.session_ref=s.session_ref LEFT JOIN called ON called.session_ref=s.session_ref " ++
        "WHERE s.session_ref" ++ in_batch,
    .Args = Named,
    .Row = SessionRow,
    .cardinality = .each,
});

const SessionRow = struct {
    session_ref: Ref,
    provider: connection.Name,
    importing: bool,
    owed: bool,
    queued: ?rsql.Positive,
    /// Null when the Session has no open Turn.
    operation: ?rsql.Positive,
    continues: bool,
    selected: bool,
    retry_start: bool,
    responded: bool,
    own: bool,
    resolution_code: ?Bounded(96),
    retry_due_at_ms: ?u64,
    /// Null when the open Turn's current Operation has no row.
    attempt_ordinal: ?u64,
    proposals: u64,
    calls: u64,
    unanswered: u64,
};

/// The highest action cutoff of each named Session's stops.
const action_cutoffs_sql = "stopped AS (SELECT session_ref,max(action_cutoff) AS cutoff FROM command WHERE session_ref" ++ in_batch ++ " GROUP BY session_ref)";
const action_stops_selected = "stopped.cutoff,selecting.command_key IS NOT NULL AS selected," ++ rules.render(action_domain.directStop("action")) ++ " AS direct";
const action_stops_joins = "LEFT JOIN stopped ON stopped.session_ref=action.session_ref " ++
    "LEFT JOIN command selecting ON selecting.session_ref=action.session_ref AND selecting.selected_turn_id=operation.turn_id ";

/// The named Sessions' authorized calls not attempted or resolved, once per offered tool their name matches.
const unstarted_calls = rsql.Read(.{
    .sql = "WITH " ++ action_cutoffs_sql ++ " SELECT action.session_ref,action.action_id,arguments.content_id IS NULL AS arguments_gone," ++
        tool_defs.sql.runnerOf("tool.owner", "tool.name") ++ " AS runner,action.background_position IS NOT NULL AS background,active.outcome_code IS NULL AS turn_open," ++
        action_stops_selected ++ ",target.action_id IS NOT NULL AND target.resolution_code IS NULL AS waits " ++
        action_domain.ready_call_from_sql ++ action_stops_joins ++
        "LEFT JOIN action_stop waiting ON waiting.source_action_id=action.action_id LEFT JOIN action_operation target ON target.action_id=waiting.target_action_id " ++
        "WHERE action.session_ref" ++ in_batch ++ " AND action.authorized=1 AND action.attempt_ordinal=0 AND action.resolution_code IS NULL AND " ++ action_domain.offered_name_sql,
    .Args = Named,
    .Row = CallRow,
    .cardinality = .each,
});

const CallRow = struct {
    session_ref: Ref,
    action_id: rsql.Positive,
    arguments_gone: bool,
    runner: tool_defs.Runner,
    background: bool,
    turn_open: bool,
    cutoff: ?u64,
    selected: bool,
    direct: bool,
    waits: bool,
};

/// The named Sessions' approvals not decided, with the position of each Session's newest person or peer Message.
const undecided_approvals = rsql.Read(.{
    .sql = "WITH " ++ action_cutoffs_sql ++ ",said AS (SELECT m.session_ref,max(m.admission_position) AS position FROM message_admission m " ++
        "WHERE m.session_ref" ++ in_batch ++ " AND " ++ rules.render(sourced_input.message("m")) ++ " GROUP BY m.session_ref) " ++
        "SELECT action.session_ref,action.action_id,action.approval_position,action.background_position IS NOT NULL AS background," ++
        "active.outcome_code IS NULL AS turn_open,active.operation_id=operation.operation_id AS current," ++ action_stops_selected ++ ",said.position AS said " ++
        "FROM action_operation action JOIN model_operation operation ON operation.operation_id=action.parent_operation_id JOIN turn active ON active.turn_id=operation.turn_id " ++
        action_stops_joins ++ "LEFT JOIN said ON said.session_ref=action.session_ref " ++
        "WHERE action.session_ref" ++ in_batch ++ " AND action.authorized=0 AND action.resolution_code IS NULL AND action.approval_position IS NOT NULL",
    .Args = Named,
    .Row = ApprovalRow,
    .cardinality = .each,
});

const ApprovalRow = struct {
    session_ref: Ref,
    action_id: rsql.Positive,
    approval_position: rsql.Positive,
    background: bool,
    turn_open: bool,
    current: bool,
    cutoff: ?u64,
    selected: bool,
    direct: bool,
    said: ?rsql.Positive,
};

/// Queues the plain reads of one batch's Sessions into `into`.
fn queueBatch(reader: anytype, into: *Batch) void {
    const args = named(into.sessions);
    for (into.found) |*found| found.* = .{};
    reader.readEach(session_facts, args, batch, into);
    reader.readEach(unstarted_calls, args, std.math.maxInt(u64), into);
    reader.readEach(undecided_approvals, args, std.math.maxInt(u64), into);
}

/// What one Session's plain reads found, parsed into the rule's values as each row lands: the Session's own facts,
/// if it has a row, with its provider by name until `served` places it, and its Actions folded.
const Found = struct {
    provider: connection.Name = undefined,
    session: ?readiness_rule.Session = null,
    work: readiness_rule.Work = .{},

    fn readiness(found: *const Found, served: *const provider_route.Served) ?ready_set.Readiness {
        var session = found.session orelse return null;
        session.provider = bucketOf(served, found.provider.slice());
        return readiness_rule.readiness(session, found.work);
    }

    fn sessionOf(row: *const SessionRow) readiness_rule.Session {
        return .{
            .provider = null,
            .importing = row.importing,
            .owed = row.owed,
            .queued = key(row.queued),
            .turn = if (row.operation) |operation| .{
                .operation = operation.get(),
                .continues = row.continues,
                .selected = row.selected,
                .retry_start = row.retry_start,
                .responded = row.responded,
                .current = if (row.attempt_ordinal) |attempt_ordinal| .{
                    .own = row.own,
                    .resolution = if (row.resolution_code) |code| .{ .resolved = turn_policy.Resolution.parse(code.slice()) } else .unresolved,
                    .retry_due_at_ms = row.retry_due_at_ms,
                    .attempt_ordinal = attempt_ordinal,
                    .proposals = row.proposals,
                    .calls = row.calls,
                    .unanswered = row.unanswered,
                } else null,
            } else null,
        };
    }
};

/// One batch's Sessions and where their rows land.
const Batch = struct {
    sessions: []const change_ring.Id,
    found: []Found,

    pub fn visit(into: *Batch, row: anytype) bool {
        const found = for (into.sessions, into.found) |*session, *place| {
            if (std.mem.eql(u8, session, row.session_ref.slice())) break place;
        } else return true;
        switch (@TypeOf(row.*)) {
            SessionRow => {
                found.provider = row.provider;
                found.session = Found.sessionOf(row);
            },
            CallRow => found.work.addCall(.{
                .action = row.action_id.get(),
                .arguments_gone = row.arguments_gone,
                .runner = row.runner,
                .background = row.background,
                .turn_open = row.turn_open,
                .stops = .{ .cutoff = row.cutoff, .selected = row.selected, .direct = row.direct },
                .waits = row.waits,
            }),
            ApprovalRow => found.work.addApproval(.{
                .action = row.action_id.get(),
                .approval_position = row.approval_position.get(),
                .background = row.background,
                .turn_open = row.turn_open,
                .current = row.current,
                .stops = .{ .cutoff = row.cutoff, .selected = row.selected, .direct = row.direct },
                .said = key(row.said),
            }),
            else => @compileError("a batch reads no " ++ @typeName(@TypeOf(row.*))),
        }
        return true;
    }
};

/// Whether any open Turn waits to retry its Operation, and whether one such retry is scheduled: what the survey read
/// before the ready set answered it, kept for the test oracle.
const retrying_attempt = rsql.Read(.{
    .sql = "SELECT 1 AS retrying,EXISTS(SELECT 1 FROM model_operation waiting @index(model_operation_retry_due) " ++
        "JOIN turn waiting_turn ON waiting_turn.operation_id=waiting.operation_id AND waiting_turn.outcome_code IS NULL " ++
        "WHERE waiting.resolution_code IS NULL AND " ++ rules.render(store_schema.retryAllowanceOpen("waiting")) ++ " AND waiting.retry_due_at_ms>0) AS waiting " ++
        "FROM turn active JOIN model_operation current ON current.operation_id=active.operation_id " ++
        "WHERE active.outcome_code IS NULL AND current.resolution_code IS NULL AND current.retry_due_at_ms IS NOT NULL LIMIT 1",
    .Args = struct {},
    .Row = struct { retrying: u64, waiting: bool },
    .cardinality = .optional,
});

/// Sessions owed a stop by a parent and not yet stopped: their work ended in a commit that touched only the parent.
const owed_children = rsql.Read(.{
    .sql = "SELECT child_ref FROM session_stop_owed WHERE settled=0",
    .Args = struct {},
    .Row = struct { child_ref: Bounded(session_id.bytes) },
    .cardinality = .each,
});

pub const failures = .{
    .{ readiness, error.TurnReadFailed },
};

fn idOf(row: *const Row) ?change_ring.Id {
    const bytes = row.session_ref.slice();
    if (bytes.len != change_ring.id_bytes) return null;
    return bytes[0..change_ring.id_bytes].*;
}

fn key(value: ?rsql.Positive) ?u64 {
    return if (value) |positive| positive.get() else null;
}

fn call(value: ?rsql.Positive) ?ready_set.Action {
    const packed_call = key(value) orelse return null;
    return .{ .key = packed_call >> 1, .gone = packed_call & 1 == 1 };
}

fn bucketOf(served: *const provider_route.Served, name: []const u8) ?ready_set.Bucket {
    for (served.items(), 0..) |entry, position| if (std.mem.eql(u8, entry.name.slice(), name)) return @intCast(position);
    return null;
}

fn readinessOf(row: *const Row, served: *const provider_route.Served) ready_set.Readiness {
    var out: ready_set.Readiness = .{
        .provider = bucketOf(served, row.provider.slice()),
        .message = key(row.message),
        .open_turn_message = key(row.open_turn_message),
        .continuation = key(row.continuation),
        .declined = key(row.declined),
        .retrying = row.retrying,
        .retry_waiting = row.retry_waiting,
    };
    out.actions.set(.core, call(row.core));
    out.actions.set(.local, call(row.local));
    out.actions.set(.mcp, call(row.mcp));
    out.actions.set(.bash, call(row.bash));
    return out;
}

/// The providers model admission may send to now: served, routed and not paused.
pub fn admitted(gate: connection_pause.Gate) ready_set.Providers {
    var out: ready_set.Providers = .empty;
    for (gate.served.items(), 0..) |entry, position| if (gate.admits(entry.name.slice())) out.set(position);
    return out;
}

/// The lanes a call may start in now, from the loop's capacity.
pub fn openLanes(capacity: action_domain.Capacity) ready_set.Lanes {
    const work = capacity.workInput();
    var out: ready_set.Lanes = .empty;
    if (!work.hasCredit()) return out;
    out.insert(.core);
    out.insert(.local);
    if (work.mcp_open) out.insert(.mcp);
    if (work.bash_open) out.insert(.bash);
    return out;
}

/// The ready set and the record of which commits it has applied.
pub const Ready = struct {
    set: ready_set.ReadySet = .empty,
    /// The newest recorded generation whose touched Sessions the set has applied; null until a rebuild.
    through: ?u64 = null,
    reading: Reading = .{},
    rebuilds: u64 = 0,

    const allocator = if (@import("builtin").is_test) std.testing.allocator else std.heap.smp_allocator;

    /// Where reads queued with a survey or a commit's tail land, applied by `settle` once they ran.
    const Reading = struct {
        sessions: [scope_room]change_ring.Id = undefined,
        found: [scope_room]Found = undefined,
        batches: [scope_room / batch]Batch = undefined,
        filling: Filling = undefined,
    };

    /// What a queue call read, handed back to `settle`: the first `len` Sessions of the read room, or every Session
    /// with open work; `through` is the newest recorded generation the reads cover.
    pub const Queued = union(enum) {
        sessions: struct { len: usize, through: u64 },
        everything: u64,
    };

    pub const scope_room = 256;
    comptime {
        std.debug.assert(scope_room % batch == 0);
    }

    pub fn deinit(ready: *Ready) void {
        ready.set.deinit(allocator);
        ready.* = .{};
    }

    pub fn trusted(ready: *const Ready) bool {
        return ready.through != null;
    }

    /// Forgets the set: the next survey rebuilds it from the Store.
    pub fn distrust(ready: *Ready) void {
        ready.through = null;
    }

    /// Queues what brings the set up to the newest commit `changes` recorded: a read of each Session recorded since
    /// the set last applied, and of `touched` when a commit's tail reads its own Sessions. When those cannot be told
    /// (the set is not trusted, the ring forgot, or they overflow the read room), a survey rebuilds the set and a
    /// commit's tail forgets it, for the next survey to rebuild.
    pub fn catchUp(ready: *Ready, reader: anytype, served: *const provider_route.Served, changes: *const change_ring.Ring, touched: ?*const change_ring.Touched) ?Queued {
        if (ready.scope(changes, touched)) |sessions| return ready.queue(reader, sessions, changes.newest);
        if (touched != null) {
            ready.distrust();
            return null;
        }
        return ready.queueRebuild(reader, served, changes.newest);
    }

    fn scope(ready: *Ready, changes: *const change_ring.Ring, touched: ?*const change_ring.Touched) ?[]const change_ring.Id {
        const since = ready.through orelse return null;
        if (!changes.covers(since)) return null;
        var sessions: model_admission.IdleScope.Collector = .{ .room = &ready.reading.sessions };
        var newer = changes.newer(since);
        while (newer.next()) |visit| if (!sessions.add(&visit.session)) return null;
        if (touched) |commit| {
            if (commit.everything) return null;
            for (commit.entries[0..commit.count]) |*entry| if (!sessions.add(&entry.session)) return null;
        }
        return sessions.room[0..sessions.len];
    }

    fn queue(ready: *Ready, reader: anytype, scope_sessions: []const change_ring.Id, through: u64) Queued {
        std.debug.assert(scope_sessions.len <= scope_room and (scope_sessions.len == 0 or scope_sessions.ptr == &ready.reading.sessions));
        const reading = &ready.reading;
        var start: usize = 0;
        while (start < scope_sessions.len) : (start += batch) {
            const end = @min(start + batch, scope_sessions.len);
            const into = &reading.batches[start / batch];
            into.* = .{ .sessions = reading.sessions[start..end], .found = reading.found[start..end] };
            queueBatch(reader, into);
        }
        return .{ .sessions = .{ .len = scope_sessions.len, .through = through } };
    }

    /// Queues a read of one Session the set holds stale work for, to apply without moving `through`.
    pub fn queueStale(ready: *Ready, reader: anytype, session: change_ring.Id) Queued {
        ready.reading.sessions[0] = session;
        return ready.queue(reader, ready.reading.sessions[0..1], ready.through.?);
    }

    /// The Sessions whose message (among those an open Turn takes, while `paused`) and continuation admission
    /// should take next, by the providers `gate` admits; the oldest call in the lanes `capacity` opens (none when
    /// null) and the oldest declined approval; and whether an open Turn waits to retry. Only meaningful while the
    /// set is trusted.
    pub fn answers(ready: *const Ready, gate: connection_pause.Gate, paused: bool, capacity: ?action_domain.Capacity) Answers {
        return .{
            .call = if (capacity) |open| ready.set.pickAction(openLanes(open)) else null,
            .declined = ready.set.pickDeclined(),
            .message = if (ready.set.pickModel(if (paused) .open_turn_message else .message, admitted(gate))) |pick| pick.session else null,
            .continuation = if (ready.set.pickModel(.continuation, admitted(gate))) |pick| pick.session else null,
            .retry = ready.set.retrying(),
            .retry_waiting = ready.set.retryWaiting(),
        };
    }

    pub const Answers = struct {
        call: ?ready_set.ActionPick,
        declined: ?ready_set.Pick,
        message: ?change_ring.Id,
        continuation: ?change_ring.Id,
        retry: bool,
        retry_waiting: bool,

        pub fn kept(found_now: Answers) model_admission.Kept {
            const oldest = found_now.call;
            const core_call = if (oldest) |pick| pick.gone or pick.lane == .core else false;
            return .{
                .message = found_now.message != null,
                .continuation = found_now.continuation != null,
                .retry = found_now.retry,
                .retry_waiting = found_now.retry_waiting,
                .core_call = core_call or found_now.declined != null,
                .mcp = if (oldest) |pick| !core_call and (pick.lane == .local or pick.lane == .mcp) else false,
                .bash = if (oldest) |pick| !core_call and pick.lane == .bash else false,
            };
        }
    };

    /// Queues a read of every Session with open work into an emptied set; `through` is the newest recorded generation it covers.
    fn queueRebuild(ready: *Ready, reader: anytype, served: *const provider_route.Served, through: u64) Queued {
        ready.set.clear();
        ready.through = null;
        ready.reading.filling = .{ .set = &ready.set, .served = served };
        readOpen(reader, &ready.reading.filling);
        return .{ .everything = through };
    }

    /// Applies what the queued reads found, once they ran and any commit they rode with landed. A Session that has
    /// no row any more leaves the set.
    pub fn settle(ready: *Ready, queued: ?Queued, served: *const provider_route.Served) void {
        const reading = &ready.reading;
        switch (queued orelse return) {
            .sessions => |read| {
                for (reading.sessions[0..read.len], reading.found[0..read.len]) |id, *found| {
                    ready.set.apply(allocator, id, found.readiness(served)) catch return ready.distrust();
                }
                ready.through = read.through;
            },
            .everything => |through| {
                if (reading.filling.failed) return;
                ready.through = through;
                ready.rebuilds += 1;
            },
        }
    }

    const Filling = struct {
        set: *ready_set.ReadySet,
        served: *const provider_route.Served,
        failed: bool = false,

        pub fn visit(filling: *Filling, row: *const Row) bool {
            const id = idOf(row) orelse return true;
            filling.set.apply(allocator, id, readinessOf(row, filling.served)) catch {
                filling.failed = true;
                return false;
            };
            return true;
        }
    };
};

/// Test builds: up to a batch of Sessions' readiness found two ways, by the plain reads and the rule and by the
/// `readiness` statement, for a test to check that they agree.
pub const Probe = if (@import("builtin").is_test) struct {
    ids: [batch]change_ring.Id = undefined,
    found: [batch]Found = undefined,
    plain: Batch = undefined,
    statement: [batch]StatementRow = undefined,

    /// Each Session's answers, plain and from the statement; null when the Session has no row.
    pub const Answers = struct { plain: ?ready_set.Readiness, statement: ?ready_set.Readiness };

    pub fn queue(probe: *Probe, reader: anytype, sessions: []const change_ring.Id) void {
        @memcpy(probe.ids[0..sessions.len], sessions);
        probe.plain = .{ .sessions = probe.ids[0..sessions.len], .found = probe.found[0..sessions.len] };
        queueBatch(reader, &probe.plain);
        for (probe.plain.sessions, probe.statement[0..sessions.len]) |*id, *row| {
            row.* = .{ .session = id.* };
            reader.readEach(readiness, .{ .from = id, .every = true, .limit = 1 }, 1, row);
        }
    }

    pub fn answers(probe: *const Probe, at: usize, served: *const provider_route.Served) Answers {
        return .{
            .plain = probe.found[at].readiness(served),
            .statement = if (probe.statement[at].row) |*row| readinessOf(row, served) else null,
        };
    }

    /// One Session's `readiness` row, if its read found the Session itself (it starts at the Session's ref, so it
    /// may find a later one).
    const StatementRow = struct {
        session: change_ring.Id,
        row: ?Row = null,

        pub fn visit(found: *StatementRow, row: *const Row) bool {
            if (idOf(row)) |id| if (std.mem.eql(u8, &id, &found.session)) {
                found.row = row.*;
            };
            return false;
        }
    };
} else struct {};

/// Test builds: a test's raw SQL between entries stands for a database team's hand edit, which no commit recorded and
/// the ready set sees only when it is next rebuilt.
pub const HandEdits = if (@import("builtin").is_test) struct {
    /// The engine's change count when the Store last left an entry.
    seen: i64 = 0,

    pub fn left(edits: *HandEdits, total: i64) void {
        edits.seen = total;
    }

    /// Forgets the set when rows changed since the Store last left an entry.
    pub fn entering(edits: *const HandEdits, total: i64, ready: *Ready) void {
        if (total != edits.seen) ready.distrust();
    }
} else struct {};

/// Test oracle: a set rebuilt from the Store this round answers what the full survey statements answered, and the
/// set kept from touched Sessions equals it, except that a Session owed a stop by its parent may keep work the
/// parent's commit ended without touching it; admission drops that entry.
pub const Oracle = if (@import("builtin").is_test) struct {
    fresh: ready_set.ReadySet = .empty,
    filling: Ready.Filling = undefined,
    owed: Owed = .{},
    continuation: model_admission.tool_continuation_selection.Result = null,
    message: model_admission.runnable_selection.Result = null,
    paused: bool = false,
    calls: action_domain.CoreSelection = .{},
    retry: retrying_attempt.Result = null,

    const Owed = struct {
        ids: [64]change_ring.Id = undefined,
        len: usize = 0,

        pub fn visit(owed: *Owed, row: *const owed_children.Row) bool {
            const bytes = row.child_ref.slice();
            if (bytes.len != change_ring.id_bytes or owed.len == owed.ids.len) return true;
            owed.ids[owed.len] = bytes[0..change_ring.id_bytes].*;
            owed.len += 1;
            return true;
        }
    };

    pub fn queue(oracle: *Oracle, reader: anytype, served: *const provider_route.Served, paused: bool, capacity: action_domain.Capacity) void {
        oracle.paused = paused;
        oracle.calls.queue(reader, capacity, null);
        if (paused) reader.read(model_admission.open_turn_selection, .{}, &oracle.message) else reader.read(model_admission.runnable_selection, .{}, &oracle.message);
        oracle.filling = .{ .set = &oracle.fresh, .served = served };
        readOpen(reader, &oracle.filling);
        reader.readEach(owed_children, .{}, std.math.maxInt(u64), &oracle.owed);
        reader.read(model_admission.tool_continuation_selection, .{}, &oracle.continuation);
        reader.read(retrying_attempt, .{}, &oracle.retry);
    }

    /// The survey's retry answer is what the full retry read finds.
    fn expectRetry(oracle: *const Oracle, retry: bool, retry_waiting: bool) !void {
        try std.testing.expectEqual(oracle.retry != null, retry);
        try std.testing.expectEqual(if (oracle.retry) |found| found.waiting else false, retry_waiting);
        try std.testing.expectEqual(oracle.fresh.retrying(), retry);
    }

    /// The full message selection agrees with the fresh set, Session and oldest message, and the survey's answer is
    /// the kept set's.
    fn expectMessage(oracle: *const Oracle, kept: *const ready_set.ReadySet, providers: ready_set.Providers, answered: bool) !void {
        const kind: ready_set.ModelKind = if (oracle.paused) .open_turn_message else .message;
        try expectPick(oracle.fresh.pickModel(kind, providers), if (oracle.message) |found| .{ found.session.ref, found.first_admission.get() } else null);
        try std.testing.expectEqual(kept.pickModel(kind, providers) != null, answered);
    }

    /// The full continuation selection agrees with the fresh set, and the survey's answer is the kept set's.
    fn expectContinuation(oracle: *const Oracle, kept: *const ready_set.ReadySet, providers: ready_set.Providers, answered: bool) !void {
        const fresh = oracle.fresh.pickModel(.continuation, providers);
        try std.testing.expectEqual(oracle.continuation != null, fresh != null);
        if (oracle.continuation) |found| try std.testing.expectEqualSlices(u8, &found.session.ref, &fresh.?.session);
        try std.testing.expectEqual(kept.pickModel(.continuation, providers) != null, answered);
    }

    fn expectKept(oracle: *const Oracle, kept: *const ready_set.ReadySet) !void {
        try std.testing.expect(kept.matches(&oracle.fresh, oracle.owed.ids[0..oracle.owed.len]));
    }

    pub fn deinit(oracle: *Oracle) void {
        oracle.fresh.deinit(Ready.allocator);
    }

    /// The full call and decline reads agree with the fresh set, and the survey's answer is the kept set's.
    fn expectCalls(oracle: *const Oracle, ready: *const Ready, gate: connection_pause.Gate, paused: bool, capacity: action_domain.Capacity, answered: model_admission.Kept) !void {
        const fresh = &oracle.fresh;
        const picked = fresh.pickAction(openLanes(capacity));
        try std.testing.expectEqual(oracle.calls.ready != null, picked != null);
        if (oracle.calls.ready) |found| {
            try std.testing.expectEqual(found.action_id.get(), picked.?.key);
            try std.testing.expectEqualSlices(u8, &found.session.ref, &picked.?.session);
            try std.testing.expectEqual(found.arguments_gone, picked.?.gone);
        }
        try std.testing.expectEqual(oracle.calls.declined != null, fresh.pickDeclined() != null);
        if (oracle.calls.declined) |found| try std.testing.expectEqual(found.action_id.get(), fresh.pickDeclined().?.key);
        const kept = ready.answers(gate, paused, capacity).kept();
        try std.testing.expectEqual(kept.core_call, answered.core_call);
        try std.testing.expectEqual(kept.mcp, answered.mcp);
        try std.testing.expectEqual(kept.bash, answered.bash);
    }

    pub fn expect(oracle: *const Oracle, ready: *const Ready, answered: model_admission.Kept, gate: connection_pause.Gate, capacity: action_domain.Capacity) !void {
        try std.testing.expect(!oracle.filling.failed);
        const providers = admitted(gate);
        try oracle.expectMessage(&ready.set, providers, answered.message);
        try oracle.expectContinuation(&ready.set, providers, answered.continuation);
        try oracle.expectCalls(ready, gate, oracle.paused, capacity, answered);
        try oracle.expectRetry(answered.retry, answered.retry and answered.retry_waiting);
        try oracle.expectKept(&ready.set);
    }

    /// The survey's answer, checked through the work it reported: the links it read itself only add core work.
    pub fn expectWork(oracle: *const Oracle, ready: *const Ready, work: model_admission.DispatchWork, gate: connection_pause.Gate, capacity: action_domain.Capacity) !void {
        try std.testing.expect(!oracle.filling.failed);
        const providers = admitted(gate);
        try oracle.expectMessage(&ready.set, providers, work.message);
        try oracle.expectContinuation(&ready.set, providers, work.tool_continuation);
        const kept = ready.answers(gate, oracle.paused, capacity).kept();
        try oracle.expectCalls(ready, gate, oracle.paused, capacity, .{
            .message = kept.message,
            .continuation = kept.continuation,
            .retry = kept.retry,
            .retry_waiting = kept.retry_waiting,
            .core_call = kept.core_call,
            .mcp = work.mcp,
            .bash = work.bash,
        });
        if (kept.core_call) try std.testing.expect(work.core);
        try oracle.expectRetry(work.retry, work.retry_waiting);
        try oracle.expectKept(&ready.set);
    }

    /// Prints what each side read, so a disagreement names its readings instead of one mismatched number.
    pub fn report(oracle: *const Oracle, ready: *const Ready, gate: connection_pause.Gate, capacity: action_domain.Capacity) void {
        const print = std.debug.print;
        const work = capacity.workInput();
        print("ready set disagreement: paused={} credit={s} mcp_open={} bash_open={}\n", .{ oracle.paused, @tagName(work.free_credit), work.mcp_open, work.bash_open });
        if (oracle.calls.ready) |found| {
            print("  read call: action {d} session {s} runner {s} gone={}\n", .{ found.action_id.get(), &found.session.ref, @tagName(found.runner), found.arguments_gone });
        } else print("  read call: none\n", .{});
        if (oracle.message) |found| print("  read message: session {s} admission {d}\n", .{ &found.session.ref, found.first_admission.get() }) else print("  read message: none\n", .{});
        if (oracle.continuation) |found| print("  read continuation: session {s}\n", .{&found.session.ref}) else print("  read continuation: none\n", .{});
        print("  read retry: {}\n", .{oracle.retry != null});
        for ([_]struct { []const u8, *const ready_set.ReadySet }{ .{ "fresh", &oracle.fresh }, .{ "kept", &ready.set } }) |side| {
            for (std.enums.values(ready_set.Lane)) |lane| {
                if (side[1].pickAction(.initOne(lane))) |pick| print("  {s} {s} lane: action {d} session {s} gone={}\n", .{ side[0], @tagName(lane), pick.key, &pick.session, pick.gone });
            }
            if (side[1].pickAction(openLanes(capacity))) |pick| print("  {s} pick: action {d} session {s} lane {s}\n", .{ side[0], pick.key, &pick.session, @tagName(pick.lane) }) else print("  {s} pick: none\n", .{side[0]});
            const kind: ready_set.ModelKind = if (oracle.paused) .open_turn_message else .message;
            if (side[1].pickModel(kind, admitted(gate))) |pick| print("  {s} message: session {s} key {d}\n", .{ side[0], &pick.session, pick.key }) else print("  {s} message: none\n", .{side[0]});
            print("  {s} sessions {d} retrying={} waiting={}\n", .{ side[0], side[1].len(), side[1].retrying(), side[1].retryWaiting() });
        }
    }

    fn expectPick(pick: ?ready_set.Pick, expected: ?struct { change_ring.Id, u64 }) !void {
        try std.testing.expectEqual(expected != null, pick != null);
        const want = expected orelse return;
        try std.testing.expectEqualSlices(u8, &want[0], &pick.?.session);
        try std.testing.expectEqual(want[1], pick.?.key);
    }
} else struct {};
