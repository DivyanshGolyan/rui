const std = @import("std");
const session_inbox = @import("session_inbox.zig");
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
const readiness_rule = @import("../../readiness_rule.zig");
const tool_defs = @import("../../tool_record.zig");
const rules = @import("../rules/rule.zig");
const store_schema = @import("../schema.zig");
const plain = @import("session_facts.zig");
const session_state = @import("../../session_state.zig");
pub const batch = plain.batch;
const Ref = plain.Ref;
const Named = plain.Named;
const named = plain.named;
const in_batch = plain.in_batch;
const session_heads = plain.session_heads;
const HeadRow = plain.HeadRow;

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

const readiness = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT " ++ columnsSql("s.session_ref") ++ " FROM session s WHERE s.session_ref>=?1 AND (?2=1 OR s.session_ref IN (" ++
        "SELECT session_ref FROM turn WHERE outcome_at=0 UNION " ++
        "SELECT session_ref FROM admission WHERE turn_id IS NULL UNION " ++
        "SELECT session_ref FROM action_operation WHERE resolved_at=0)) ORDER BY s.session_ref LIMIT ?3",
    .Args = struct { from: []const u8, every: bool, limit: u64 },
    .Row = Row,
    .cardinality = .each,
    .compound = true,
});

fn readOpen(reader: anytype, visitor: anytype) void {
    reader.readEach(readiness, .{ .from = "", .every = false, .limit = std.math.maxInt(u63) }, std.math.maxInt(u64), visitor);
}

const action_stops_selected = "selecting.command_key IS NOT NULL AS selected," ++ rules.render(action_domain.directStop("action")) ++ " AS direct";
const action_stops_joins = "LEFT JOIN command selecting ON selecting.session_ref=action.session_ref AND selecting.selected_turn_id=operation.turn_id ";

const unstarted_calls = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT action.session_ref,action.action_id,arguments.content_id IS NULL AS arguments_gone," ++
        tool_defs.sql.runnerOf("tool.owner", "tool.name") ++ " AS runner,action.background_position IS NOT NULL AS background,active.outcome_code IS NULL AS turn_open," ++
        action_stops_selected ++ ",target.action_id IS NOT NULL AND target.resolution_code IS NULL AS waits " ++
        action_domain.ready_call_from_sql ++ action_stops_joins ++
        "LEFT JOIN action_stop waiting ON waiting.source_action_id=action.action_id LEFT JOIN action_operation target ON target.action_id=waiting.target_action_id " ++
        "WHERE action.session_ref" ++ in_batch ++ " AND action.resolved_at=0 AND action.authorized=1 AND action.attempt_ordinal=0 AND " ++ action_domain.offered_name_sql,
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
    selected: bool,
    direct: bool,
    waits: bool,
};

const undecided_approvals = rsql.Read(.{
    .loop_debt = true,
    .sql = "WITH said AS (SELECT m.session_ref,max(m.admission_position) AS position FROM admission m " ++
        "WHERE m.session_ref" ++ in_batch ++ " AND " ++ rules.render(sourced_input.message("m")) ++ " GROUP BY m.session_ref) " ++
        "SELECT action.session_ref,action.action_id,action.approval_position,action.background_position IS NOT NULL AS background," ++
        "active.outcome_code IS NULL AS turn_open,active.operation_id=operation.operation_id AS current," ++ action_stops_selected ++ ",said.position AS said " ++
        "FROM action_operation action JOIN model_call operation ON operation.operation_id=action.parent_operation_id JOIN turn active ON active.turn_id=operation.turn_id " ++
        action_stops_joins ++ "LEFT JOIN said ON said.session_ref=action.session_ref " ++
        "WHERE action.session_ref" ++ in_batch ++ " AND action.resolved_at=0 AND action.authorized=0 AND action.approval_position IS NOT NULL",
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
    selected: bool,
    direct: bool,
    said: ?rsql.Positive,
};

fn queueBatch(reader: anytype, into: *Batch, heads: bool, actions: bool) void {
    const args = named(into.sessions);
    if (heads) {
        for (into.found) |*found| found.* = .{};
        reader.readEach(session_heads, args, batch, into);
    }
    if (!actions) return;
    reader.readEach(unstarted_calls, args, std.math.maxInt(u64), into);
    reader.readEach(undecided_approvals, args, std.math.maxInt(u64), into);
}

fn mayHaveActions(known: []const change_ring.Actions) bool {
    for (known) |actions| if (actions != .none) return true;
    return false;
}

const Found = struct {
    provider: connection.Name = undefined,
    session: ?readiness_rule.Session = null,
    work: readiness_rule.Work = .{},
    damaged: bool = false,

    fn consistent(found: *const Found) bool {
        if (found.damaged) return false;
        const session = found.session orelse return true;
        return readiness_rule.consistent(session.turn orelse return true);
    }

    fn readiness(found: *const Found, served: *const provider_route.Served) ?ready_set.Readiness {
        var session = found.session orelse return null;
        session.provider = bucketOf(served, found.provider.slice());
        return readiness_rule.readiness(session, found.work);
    }
};

const Batch = struct {
    sessions: []const change_ring.Id,
    found: []Found,

    pub fn visit(into: *Batch, row: anytype) bool {
        const found = for (into.sessions, into.found) |*session, *place| {
            if (std.mem.eql(u8, session, row.session_ref.slice())) break place;
        } else return true;
        switch (@TypeOf(row.*)) {
            HeadRow => {
                found.provider = row.provider;
                const head = row.stored() orelse {
                    found.damaged = true;
                    return true;
                };
                found.session = row.session(head);
            },
            CallRow => found.work.addCall(.{
                .action = row.action_id.get(),
                .arguments_gone = row.arguments_gone,
                .runner = row.runner,
                .background = row.background,
                .turn_open = row.turn_open,
                .stops = .{ .selected = row.selected, .direct = row.direct },
                .waits = row.waits,
            }),
            ApprovalRow => found.work.addApproval(.{
                .action = row.action_id.get(),
                .approval_position = row.approval_position.get(),
                .background = row.background,
                .turn_open = row.turn_open,
                .current = row.current,
                .stops = .{ .selected = row.selected, .direct = row.direct },
                .said = key(row.said),
            }),
            else => @compileError("a batch reads no " ++ @typeName(@TypeOf(row.*))),
        }
        return true;
    }
};

const retrying_attempt = rsql.Read(.{
    .sql = "SELECT 1 AS retrying,EXISTS(SELECT 1 FROM model_call waiting @index(model_call_retry) " ++
        "JOIN turn waiting_turn ON waiting_turn.operation_id=waiting.operation_id AND waiting_turn.outcome_at=0 " ++
        "WHERE waiting.resolved_at=0 AND " ++ rules.render(store_schema.retryAllowanceOpen("waiting")) ++ " AND waiting.retry_due_at_ms>0) AS waiting " ++
        "FROM turn active JOIN model_call current ON current.operation_id=active.operation_id " ++
        "WHERE active.outcome_at=0 AND current.resolution_code IS NULL AND current.retry_due_at_ms IS NOT NULL LIMIT 1",
    .Args = struct {},
    .Row = struct { retrying: u64, waiting: bool },
    .cardinality = .optional,
});

const owed_children = rsql.Read(.{
    .sql = "SELECT target_ref AS child_ref FROM session_inbox @index(session_inbox_open) WHERE " ++ session_inbox.openStop(""),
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
    return action_domain.unpackCall(key(value) orelse return null);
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

pub fn admitted(gate: connection_pause.Gate) ready_set.Providers {
    var out: ready_set.Providers = .empty;
    for (gate.served.items(), 0..) |entry, position| if (gate.admits(entry.name.slice())) out.set(position);
    return out;
}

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

pub const Ready = struct {
    retry_ids: model_admission.AdmitRetry.Page = .{},
    retry_prefix: ?struct { generation: u64, providers: ready_set.Providers, cursor: model_admission.AdmitRetry.Cursor } = null,
    set: ready_set.ReadySet = .empty,
    through: ?u64 = null,
    reading: Reading = .{},
    rebuilds: u64 = 0,
    covered: ?change_ring.Touched = null,

    const allocator = if (@import("builtin").is_test) std.testing.allocator else std.heap.smp_allocator;

    const Reading = struct {
        sessions: [scope_room]change_ring.Id = undefined,
        actions: [scope_room]change_ring.Actions = undefined,
        found: [scope_room]Found = undefined,
        batches: [scope_room / batch]Batch = undefined,
        head_batches: [scope_room / batch]Batch = undefined,
        filling: Filling = undefined,

        committed_check: if (@import("builtin").is_test) CommittedCheck else void = if (@import("builtin").is_test) .{} else {},

        const CommittedCheck = struct {
            found: [batch]Found = undefined,
            into: Batch = .{ .sessions = &.{}, .found = &.{} },
        };

        fn checkCommitted(reading: *Reading, reader: anytype, known: usize) void {
            const check = &reading.committed_check;
            const len = @min(known, batch);
            check.into = .{ .sessions = reading.sessions[0..len], .found = check.found[0..len] };
            for (check.into.found) |*found| found.* = .{};
            if (len != 0) queueBatch(reader, &check.into, true, true);
        }

        fn expectCommitted(reading: *const Reading) void {
            const check = &reading.committed_check;
            for (check.into.sessions, check.into.found, reading.found[0..check.into.found.len]) |*id, *read, *given| {
                if (read.session != null and std.meta.eql(read.session, given.session) and std.mem.eql(u8, read.provider.slice(), given.provider.slice()) and std.meta.eql(read.work, given.work)) continue;
                std.debug.print("Session {s}: read {any} {any}, committed {any} {any} from {s}\n", .{ id, read.session, read.work, given.session, given.work, given.provider.slice() });
                @panic("the State or Work a commit handed the ready set differs from what the Store holds");
            }
        }

        fn takeCommitted(reading: *Reading, len: usize, committed: *const rsql.HeadsRead) usize {
            var known: usize = 0;
            for (0..len) |at| {
                const head = committed.committed(&reading.sessions[at]) orelse continue;
                std.mem.swap(change_ring.Id, &reading.sessions[known], &reading.sessions[at]);
                std.mem.swap(change_ring.Actions, &reading.actions[known], &reading.actions[at]);
                reading.found[known] = .{ .provider = head.provider.?, .session = plain.readinessOf(head.importing, head.state.?), .work = head.handed orelse .{} };
                if (head.handed != null) reading.actions[known] = .none;
                known += 1;
            }
            return known;
        }
    };

    pub const Queued = union(enum) {
        sessions: struct { len: usize, through: u64, covers: ?change_ring.Touched = null },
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

    pub fn reserveNotice(ready: *Ready) !void {
        try ready.set.replay.ensureUnusedCapacity(allocator, 1);
    }

    pub fn trusted(ready: *const Ready) bool {
        return ready.through != null;
    }

    pub fn takeRetryPrefix(ready: *Ready, generation: u64, providers: ready_set.Providers) ?model_admission.AdmitRetry.Cursor {
        const prefix = ready.retry_prefix orelse return null;
        ready.retry_prefix = null;
        if (!ready.trusted() or prefix.generation != generation or !providers.eql(prefix.providers)) return null;
        return prefix.cursor;
    }

    pub fn distrust(ready: *Ready) void {
        ready.retry_prefix = null;
        ready.through = null;
        ready.covered = null;
    }

    pub fn entering(ready: *Ready) void {
        ready.covered = null;
    }

    pub fn recorded(ready: *Ready, generation: u64, touched: *const change_ring.Touched) void {
        const covered = ready.covered orelse return;
        ready.covered = null;
        if (ready.through == generation - 1 and covered.same(touched)) ready.through = generation;
    }

    pub fn catchUp(ready: *Ready, reader: anytype, served: *const provider_route.Served, changes: *const change_ring.Ring, touched: ?*const change_ring.Touched, committed: ?*const rsql.HeadsRead) ?Queued {
        if (ready.scope(changes, touched)) |sessions| {
            var queued = ready.queue(reader, sessions, changes.newest, committed);
            queued.sessions.covers = if (touched) |commit| commit.* else null;
            return queued;
        }
        if (touched != null) {
            ready.distrust();
            return null;
        }
        return ready.queueRebuild(reader, served, changes.newest);
    }

    fn scope(ready: *Ready, changes: *const change_ring.Ring, touched: ?*const change_ring.Touched) ?[]const change_ring.Id {
        const since = ready.through orelse return null;
        var newer = switch (changes.walk(since)) {
            .forgotten => return null,
            .entries => |entries| entries,
        };
        var sessions: Collector = .{ .room = &ready.reading.sessions, .actions = &ready.reading.actions };
        while (newer.next()) |visit| if (visit.moved and !sessions.add(&visit.session, visit.actions, .older)) return null;
        if (touched) |commit| {
            if (commit.everything) return null;
            for (commit.listed()) |*entry| if (entry.moved and !sessions.add(&entry.session, entry.actions, .newest)) return null;
        }
        return sessions.room[0..sessions.len];
    }

    const Collector = struct {
        room: []change_ring.Id,
        actions: []change_ring.Actions,
        len: usize = 0,

        const Age = enum { older, newest };

        fn add(self: *Collector, id: *const change_ring.Id, actions: change_ring.Actions, age: Age) bool {
            for (self.room[0..self.len], self.actions[0..self.len]) |*kept, *known| if (std.mem.eql(u8, kept, id)) {
                if (age == .newest) known.* = actions;
                return true;
            };
            if (self.len == self.room.len) return false;
            self.room[self.len] = id.*;
            self.actions[self.len] = actions;
            self.len += 1;
            return true;
        }
    };

    fn queue(ready: *Ready, reader: anytype, scope_sessions: []const change_ring.Id, through: u64, committed: ?*const rsql.HeadsRead) Queued {
        std.debug.assert(scope_sessions.len <= scope_room and (scope_sessions.len == 0 or scope_sessions.ptr == &ready.reading.sessions));
        const reading = &ready.reading;
        const known = if (committed) |heads| reading.takeCommitted(scope_sessions.len, heads) else 0;
        if (@import("builtin").is_test) reading.checkCommitted(reader, known);
        var start = known;
        while (start < scope_sessions.len) : (start += batch) {
            const end = @min(start + batch, scope_sessions.len);
            const into = &reading.head_batches[(start - known) / batch];
            into.* = .{ .sessions = reading.sessions[start..end], .found = reading.found[start..end] };
            queueBatch(reader, into, true, false);
        }
        start = 0;
        while (start < scope_sessions.len) : (start += batch) {
            const end = @min(start + batch, scope_sessions.len);
            if (!mayHaveActions(reading.actions[start..end])) continue;
            const into = &reading.batches[start / batch];
            into.* = .{ .sessions = reading.sessions[start..end], .found = reading.found[start..end] };
            queueBatch(reader, into, false, true);
        }
        return .{ .sessions = .{ .len = scope_sessions.len, .through = through } };
    }

    pub fn rebuildForPick(ready: *Ready, reader: anytype, served: *const provider_route.Served, generation: u64) !void {
        std.debug.assert(!ready.trusted());
        const queued = ready.queueRebuild(reader, served, generation);
        try @import("../access.zig").runNamed(reader, .{}, error.TurnReadFailed);
        if (ready.reading.filling.failure) |err| return err;
        try ready.settle(queued, served);
    }

    pub fn queueStale(ready: *Ready, reader: anytype, session: change_ring.Id) Queued {
        ready.reading.sessions[0] = session;
        ready.reading.actions[0] = .unknown;
        return ready.queue(reader, ready.reading.sessions[0..1], ready.through.?, null);
    }

    pub fn canStartBash(ready: *const Ready, generation: u64, capacity: action_domain.Capacity) bool {
        return ready.through == generation and capacity.workInput().bash_open and ready.set.pickAction(openLanes(capacity)) == null;
    }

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

    fn queueRebuild(ready: *Ready, reader: anytype, served: *const provider_route.Served, through: u64) Queued {
        ready.set.clear();
        ready.through = null;
        ready.reading.filling = .{ .set = &ready.set, .served = served };
        readOpen(reader, &ready.reading.filling);
        return .{ .everything = through };
    }

    pub fn settle(ready: *Ready, queued: ?Queued, served: *const provider_route.Served) error{CorruptStore}!void {
        const reading = &ready.reading;
        switch (queued orelse return) {
            .sessions => |read| {
                if (@import("builtin").is_test) reading.expectCommitted();
                for (reading.found[0..read.len]) |*found| if (!found.consistent()) {
                    ready.distrust();
                    return error.CorruptStore;
                };
                for (reading.sessions[0..read.len], reading.found[0..read.len]) |id, *found| {
                    ready.set.apply(allocator, id, found.readiness(served)) catch return ready.distrust();
                }
                ready.through = read.through;
                ready.covered = read.covers;
            },
            .everything => |through| {
                ready.covered = null;
                if (reading.filling.failure != null) return;
                ready.through = through;
                ready.rebuilds += 1;
            },
        }
    }

    const Filling = struct {
        set: *ready_set.ReadySet,
        served: *const provider_route.Served,
        failure: ?std.mem.Allocator.Error = null,

        pub fn visit(filling: *Filling, row: *const Row) bool {
            const id = idOf(row) orelse return true;
            filling.set.apply(allocator, id, readinessOf(row, filling.served)) catch |err| {
                filling.failure = err;
                return false;
            };
            return true;
        }
    };
};

pub const Probe = if (@import("builtin").is_test) struct {
    ids: [batch]change_ring.Id = undefined,
    found: [batch]Found = undefined,
    plain: Batch = undefined,
    statement: [batch]StatementRow = undefined,
    checks: [batch]model_admission.ScopedIdleCheck = undefined,

    pub const Answers = struct {
        plain: ?ready_set.Readiness,
        statement: ?ready_set.Readiness,
        consistent: struct { plain: bool, statement: bool },
    };

    pub fn queue(probe: *Probe, reader: anytype, sessions: []const change_ring.Id) void {
        @memcpy(probe.ids[0..sessions.len], sessions);
        probe.plain = .{ .sessions = probe.ids[0..sessions.len], .found = probe.found[0..sessions.len] };
        queueBatch(reader, &probe.plain, true, true);
        for (probe.plain.sessions, probe.statement[0..sessions.len]) |*id, *row| {
            row.* = .{ .session = id.* };
            reader.readEach(readiness, .{ .from = id, .every = true, .limit = 1 }, 1, row);
        }
        for (probe.plain.sessions, probe.checks[0..sessions.len]) |*id, *check| check.queue(reader, id);
    }

    pub fn answers(probe: *const Probe, at: usize, served: *const provider_route.Served) Answers {
        return .{
            .plain = probe.found[at].readiness(served),
            .statement = if (probe.statement[at].row) |*row| readinessOf(row, served) else null,
            .consistent = .{ .plain = probe.found[at].consistent(), .statement = probe.checks[at].consistent() },
        };
    }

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

pub const HandEdits = if (@import("builtin").is_test) struct {
    seen: i64 = 0,

    pub fn left(edits: *HandEdits, total: i64) void {
        edits.seen = total;
    }

    pub fn entering(edits: *const HandEdits, total: i64, ready: *Ready) void {
        if (total != edits.seen) ready.distrust();
    }
} else struct {};

pub const Oracle = if (@import("builtin").is_test) struct {
    fresh: ready_set.ReadySet = .empty,
    filling: Ready.Filling = undefined,
    owed: Owed = .{},
    continuation: model_admission.tool_continuation_selection.Result = null,
    message: model_admission.runnable_selection.Result = null,
    paused: bool = false,
    calls: action_domain.CoreSelection = .{},
    retry: retrying_attempt.Result = null,
    checks: [Ready.scope_room]model_admission.ScopedIdleCheck = undefined,
    checked: usize = 0,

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

    pub fn queueChecks(oracle: *Oracle, reader: anytype, ready: *const Ready, queued: ?Ready.Queued) void {
        const read = switch (queued orelse return) {
            .sessions => |read| read,
            .everything => return,
        };
        for (ready.reading.sessions[0..read.len], oracle.checks[0..read.len]) |*id, *check| check.queue(reader, id);
        oracle.checked = read.len;
    }

    pub fn expectConsistent(oracle: *const Oracle, ready: *const Ready) !void {
        for (ready.reading.sessions[0..oracle.checked], ready.reading.found[0..oracle.checked], oracle.checks[0..oracle.checked]) |*id, *found, *check| {
            std.testing.expectEqual(check.consistent(), found.consistent()) catch |err| {
                std.debug.print("Session {s}: statements {}, facts {}\n", .{ id, check.consistent(), found.consistent() });
                return err;
            };
        }
    }

    fn expectRetry(oracle: *const Oracle, kept: *const ready_set.ReadySet, retry: bool, retry_waiting: bool) !void {
        try std.testing.expectEqual(oracle.retry != null, oracle.fresh.retrying());
        try std.testing.expectEqual(if (oracle.retry) |found| found.waiting else false, oracle.fresh.retryWaiting());
        try std.testing.expectEqual(kept.retrying(), retry);
        try std.testing.expectEqual(kept.retryWaiting(), retry_waiting);
    }

    fn expectMessage(oracle: *const Oracle, kept: *const ready_set.ReadySet, providers: ready_set.Providers, answered: bool) !void {
        const kind: ready_set.ModelKind = if (oracle.paused) .open_turn_message else .message;
        try expectPick(oracle.fresh.pickModel(kind, providers), if (oracle.message) |found| .{ found.session.ref, found.first_admission.get() } else null);
        try std.testing.expectEqual(kept.pickModel(kind, providers) != null, answered);
    }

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
        try std.testing.expect(oracle.filling.failure == null);
        const providers = admitted(gate);
        try oracle.expectMessage(&ready.set, providers, answered.message);
        try oracle.expectContinuation(&ready.set, providers, answered.continuation);
        try oracle.expectCalls(ready, gate, oracle.paused, capacity, answered);
        try oracle.expectRetry(&ready.set, answered.retry, answered.retry and answered.retry_waiting);
        try oracle.expectKept(&ready.set);
    }

    pub fn expectWork(oracle: *const Oracle, ready: *const Ready, work: model_admission.DispatchWork, gate: connection_pause.Gate, capacity: action_domain.Capacity) !void {
        try std.testing.expect(oracle.filling.failure == null);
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
        try oracle.expectRetry(&ready.set, work.retry, work.retry_waiting);
        try oracle.expectKept(&ready.set);
    }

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

test "a batch reads only Sessions a write moved, and their Actions unless every Session's newest head shows none open" {
    var ring: change_ring.Ring = .{};
    var earlier: change_ring.Touched = .{};
    earlier.add(.{ .session = "000001".*, .workspace = 1, .moved = true });
    earlier.add(.{ .session = "000002".*, .workspace = 1, .moved = true });
    earlier.add(.{ .session = "000004".*, .workspace = 1, .moved = true });
    earlier.add(.{ .session = "000005".*, .workspace = 1 });
    earlier.mark(&"000004".*, .{ .actions = true });
    ring.record(1, &earlier);
    var later: change_ring.Touched = .{};
    later.add(.{ .session = "000004".*, .workspace = 1, .moved = true });
    later.mark(&"000004".*, .{ .actions = false });
    ring.record(2, &later);
    var touched: change_ring.Touched = .{};
    touched.add(.{ .session = "000001".*, .workspace = 1, .moved = true });
    touched.add(.{ .session = "000003".*, .workspace = 1, .moved = true });
    touched.add(.{ .session = "000006".*, .workspace = 1 });
    touched.mark(&"000001".*, .{ .actions = false });
    touched.mark(&"000003".*, .{ .actions = false });
    var ready: Ready = .{ .through = 0 };
    const sessions = ready.scope(&ring, &touched).?;
    try std.testing.expectEqual(@as(usize, 4), sessions.len);
    const known = ready.reading.actions[0..sessions.len];
    const expected = [_]struct { id: change_ring.Id, actions: change_ring.Actions }{
        .{ .id = "000001".*, .actions = .none },
        .{ .id = "000002".*, .actions = .unknown },
        .{ .id = "000003".*, .actions = .none },
        .{ .id = "000004".*, .actions = .none },
    };
    for (expected) |session| for (sessions, known) |*id, actions| if (std.mem.eql(u8, id, &session.id)) {
        try std.testing.expectEqual(session.actions, actions);
    };
    for (sessions) |*id| try std.testing.expect(!std.mem.eql(u8, id, "000005") and !std.mem.eql(u8, id, "000006"));
    try std.testing.expect(mayHaveActions(known));
    try std.testing.expect(!mayHaveActions(&.{ .none, .none }));
    try std.testing.expect(!mayHaveActions(&.{}));
}

const QueueProbe = struct {
    reading: *const Ready.Reading,
    committed: *const rsql.HeadsRead,
    heads: [Ready.scope_room]change_ring.Id = undefined,
    head_count: usize = 0,
    actions: [Ready.scope_room]change_ring.Id = undefined,
    action_count: usize = 0,
    action_batches: usize = 0,

    pub fn readEach(probe: *QueueProbe, comptime S: type, _: Named, _: u64, into: *Batch) void {
        if (into == &probe.reading.committed_check.into) {
            for (into.sessions, into.found) |*id, *found| {
                const head = probe.committed.committed(id).?;
                found.* = .{ .provider = head.provider.?, .session = plain.readinessOf(head.importing, head.state.?), .work = head.handed orelse .{} };
            }
            return;
        }
        if (S == session_heads) {
            for (into.sessions, probe.head_count..) |id, at| probe.heads[at] = id;
            probe.head_count += into.sessions.len;
        } else if (S == unstarted_calls) {
            for (into.sessions, probe.action_count..) |id, at| probe.actions[at] = id;
            probe.action_count += into.sessions.len;
            probe.action_batches += 1;
        } else std.debug.assert(S == undecided_approvals);
    }

    fn headRead(probe: *const QueueProbe, id: *const change_ring.Id) bool {
        for (probe.heads[0..probe.head_count]) |*read| if (std.mem.eql(u8, read, id)) return true;
        return false;
    }

    fn actionRead(probe: *const QueueProbe, id: *const change_ring.Id) bool {
        for (probe.actions[0..probe.action_count]) |*read| if (std.mem.eql(u8, read, id)) return true;
        return false;
    }
};

test "a catch-up reads heads only for Sessions its commit did not hand over, and keeps each Session's Action reads" {
    const codex = connection.Name.parse("codex").?;
    const open: session_state.State = .{ .open_actions = 2, .unattempted = 1 };
    const Case = struct { id: change_ring.Id, actions: change_ring.Actions, given: enum { written, created, evicted, unread } };
    const cases = [_]Case{
        .{ .id = "s00001".*, .actions = .none, .given = .written },
        .{ .id = "s00002".*, .actions = .unknown, .given = .evicted },
        .{ .id = "s00003".*, .actions = .none, .given = .unread },
        .{ .id = "s00004".*, .actions = .unknown, .given = .written },
        .{ .id = "s00005".*, .actions = .none, .given = .created },
        .{ .id = "s00006".*, .actions = .none, .given = .unread },
        .{ .id = "s00007".*, .actions = .none, .given = .unread },
        .{ .id = "s00008".*, .actions = .none, .given = .unread },
        .{ .id = "s00009".*, .actions = .none, .given = .written },
        .{ .id = "s00010".*, .actions = .unknown, .given = .written },
        .{ .id = "s00011".*, .actions = .none, .given = .unread },
    };
    for ([_]bool{ false, true }) |rows_moved| {
        var committed: rsql.HeadsRead = .{};
        committed.record(&cases[1].id, .{ .state = .idle, .provider = codex, .importing = false });
        var others: [rsql.HeadsRead.capacity]change_ring.Id = undefined;
        for (&others, 0..) |*id, n| {
            _ = std.fmt.bufPrint(id, "x{d:0>5}", .{n}) catch unreachable;
            committed.record(id, .{ .state = .idle, .provider = codex, .importing = false });
        }
        for (cases) |case| switch (case.given) {
            .written => {
                committed.record(&case.id, .{ .state = .idle, .provider = codex, .importing = true });
                committed.wrote(&case.id, open, null);
            },
            .created => committed.created(&case.id, .idle),
            .evicted, .unread => {},
        };
        committed.rows_moved = rows_moved;

        var ready: Ready = .{ .through = 0 };
        for (cases, 0..) |case, at| {
            ready.reading.sessions[at] = case.id;
            ready.reading.actions[at] = case.actions;
        }
        var probe: QueueProbe = .{ .reading = &ready.reading, .committed = &committed };
        const queued = ready.queue(&probe, ready.reading.sessions[0..cases.len], 7, &committed);
        try std.testing.expectEqual(@as(usize, cases.len), queued.sessions.len);
        ready.reading.expectCommitted();

        var handed: usize = 0;
        for (cases) |case| {
            const kept = !rows_moved and case.given == .written;
            if (kept) handed += 1;
            try std.testing.expectEqual(!kept, probe.headRead(&case.id));
            if (case.actions != .none) try std.testing.expect(probe.actionRead(&case.id));
            const at = for (ready.reading.sessions[0..cases.len], 0..) |*id, at| {
                if (std.mem.eql(u8, id, &case.id)) break at;
            } else return error.TestUnexpectedResult;
            try std.testing.expectEqual(case.actions, ready.reading.actions[at]);
            if (kept) try std.testing.expectEqual(plain.readinessOf(true, open), ready.reading.found[at].session.?);
        }
        try std.testing.expectEqual(cases.len - handed, probe.head_count);
        try std.testing.expect(probe.action_batches >= 1 and probe.action_batches <= 2);
    }
}

test "a catch-up takes the Actions a commit bound from the commit and reads Actions only for Sessions it did not hand over" {
    const codex = connection.Name.parse("codex").?;
    const open: session_state.State = .{ .open_actions = 1, .unattempted = 1 };
    var work: readiness_rule.Work = .{};
    work.actions.set(.bash, .{ .key = 40, .gone = false });
    const Case = struct { handed: []const bool, unhanded: change_ring.Actions, rows_moved: bool, action_batches: usize };
    const cases = [_]Case{
        .{ .handed = &.{ true, true }, .unhanded = .some, .rows_moved = false, .action_batches = 0 },
        .{ .handed = &.{ true, false }, .unhanded = .some, .rows_moved = false, .action_batches = 1 },
        .{ .handed = &.{ true, false }, .unhanded = .none, .rows_moved = false, .action_batches = 0 },
        .{ .handed = &.{ true, true }, .unhanded = .some, .rows_moved = true, .action_batches = 1 },
    };
    for (cases) |case| {
        var committed: rsql.HeadsRead = .{};
        var ready: Ready = .{ .through = 0 };
        for (case.handed, 0..) |handed, at| {
            const id = &ready.reading.sessions[at];
            _ = std.fmt.bufPrint(id, "h{d:0>5}", .{at}) catch unreachable;
            committed.record(id, .{ .state = .idle, .provider = codex, .importing = false });
            committed.wrote(id, open, if (handed) work else null);
            ready.reading.actions[at] = if (handed) .some else case.unhanded;
        }
        committed.rows_moved = case.rows_moved;
        var probe: QueueProbe = .{ .reading = &ready.reading, .committed = &committed };
        _ = ready.queue(&probe, ready.reading.sessions[0..case.handed.len], 7, &committed);
        try std.testing.expectEqual(case.action_batches, probe.action_batches);
        for (ready.reading.sessions[0..case.handed.len], ready.reading.found[0..case.handed.len], ready.reading.actions[0..case.handed.len]) |*id, found, actions| {
            const handed = !case.rows_moved and case.handed[std.fmt.parseInt(usize, id[1..], 10) catch unreachable];
            try std.testing.expectEqual(handed, actions == .none and std.meta.eql(found.work, work));
        }
    }
}

test "a commit whose catch-up covered its own changes moves the ready set past them, and only then" {
    var covered: change_ring.Touched = .{};
    covered.add(.{ .session = "s00001".*, .workspace = 1, .moved = true });
    var other = covered;
    other.mark(&"s00001".*, .{ .actions = true });
    var messaged = covered;
    messaged.mark(&"s00001".*, .{ .messaged = true });
    var grown = covered;
    grown.add(.{ .session = "s00002".*, .workspace = 1, .moved = true });
    var controlled = covered;
    controlled.mark(&"s00001".*, .{ .controlled = true });
    var controlled_all = covered;
    controlled_all.mark(null, .{ .controlled = true });
    const Case = struct { through: ?u64, covered: ?change_ring.Touched, generation: u64, recorded: *const change_ring.Touched, after: ?u64 };
    const cases = [_]Case{
        .{ .through = 7, .covered = covered, .generation = 8, .recorded = &covered, .after = 8 },
        .{ .through = 7, .covered = covered, .generation = 9, .recorded = &covered, .after = 7 },
        .{ .through = 7, .covered = covered, .generation = 8, .recorded = &other, .after = 7 },
        .{ .through = 7, .covered = covered, .generation = 8, .recorded = &grown, .after = 7 },
        .{ .through = 7, .covered = covered, .generation = 8, .recorded = &messaged, .after = 7 },
        .{ .through = 7, .covered = covered, .generation = 8, .recorded = &controlled, .after = 7 },
        .{ .through = 7, .covered = covered, .generation = 8, .recorded = &controlled_all, .after = 7 },
        .{ .through = 7, .covered = null, .generation = 8, .recorded = &covered, .after = 7 },
        .{ .through = null, .covered = covered, .generation = 8, .recorded = &covered, .after = null },
    };
    for (cases) |case| {
        var ready: Ready = .{ .through = case.through, .covered = case.covered };
        ready.recorded(case.generation, case.recorded);
        try std.testing.expectEqual(case.after, ready.through);
        try std.testing.expectEqual(@as(?change_ring.Touched, null), ready.covered);
    }
}

test "only a settled catch-up covers its commit's changes" {
    var touched: change_ring.Touched = .{};
    touched.add(.{ .session = "s00001".*, .workspace = 1, .moved = true });
    const served: provider_route.Served = .{};
    const Shape = enum { settled, damaged, unsettled };
    for (std.enums.values(Shape)) |shape| {
        var ready: Ready = .{ .through = 7 };
        defer ready.deinit();
        ready.reading.sessions[0] = "s00001".*;
        ready.reading.found[0] = .{ .damaged = shape == .damaged };
        const queued: Ready.Queued = .{ .sessions = .{ .len = if (shape == .damaged) 1 else 0, .through = 7, .covers = touched } };
        ready.entering();
        switch (shape) {
            .settled => try ready.settle(queued, &served),
            .damaged => try std.testing.expectError(error.CorruptStore, ready.settle(queued, &served)),
            .unsettled => {},
        }
        ready.recorded(8, &touched);
        try std.testing.expectEqual(@as(?u64, switch (shape) {
            .settled => 8,
            .damaged => null,
            .unsettled => 7,
        }), ready.through);
    }
}

test "native replay exclusion retry cursor is single use and scoped to trusted work and providers" {
    var ready: Ready = .{ .through = 1 };
    defer ready.deinit();
    var providers: ready_set.Providers = .empty;
    providers.set(0);
    const prefix: @FieldType(Ready, "retry_prefix") = .{ .generation = 1, .providers = providers, .cursor = .{ .after = 42, .observed = 10, .next_due = null } };
    ready.retry_prefix = prefix;
    try std.testing.expectEqual(@as(u64, 42), ready.takeRetryPrefix(1, providers).?.after);
    try std.testing.expect(ready.takeRetryPrefix(1, providers) == null);
    ready.retry_prefix = prefix;
    try std.testing.expect(ready.takeRetryPrefix(2, providers) == null);
    ready.retry_prefix = prefix;
    try std.testing.expect(ready.takeRetryPrefix(1, .empty) == null);
    ready.retry_prefix = prefix;
    ready.distrust();
    try std.testing.expect(ready.takeRetryPrefix(1, providers) == null);
}
