const std = @import("std");
const rsql = @import("../rsql.zig");
const stderr = @import("../../stderr.zig");
const action_read = @import("action_read.zig");
const change_ring = @import("../../change_ring.zig");
const connection = @import("../../connection.zig");
const connection_pause = @import("../../connection_pause.zig");
const provider_route = @import("../../provider_route.zig");
const ready_set = @import("../../ready_set.zig");
const store_slice = @import("../../store_slice.zig");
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

const session_heads = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT s.session_ref,s.provider,s.import_id IS NOT NULL AND s.import_sealed_at IS NULL AS importing,state.detail," ++ model_admission.brokenTurnSql("s.session_ref") ++ " AS broken " ++
        "FROM session s JOIN session_state state ON state.session_ref=s.session_ref WHERE s.session_ref" ++ in_batch,
    .Args = Named,
    .Row = HeadRow,
    .cardinality = .each,
});

const HeadRow = struct {
    session_ref: Ref,
    provider: connection.Name,
    importing: bool,
    detail: ?Bounded(session_state.detail.max_bytes),
    broken: bool,

    pub fn stored(row: *const HeadRow) ?session_state.State {
        if (row.broken) return null;
        const text = if (row.detail) |*text| text else return null;
        return session_state.detail.decode(text.slice());
    }

    pub fn session(row: *const HeadRow, head: session_state.State) readiness_rule.Session {
        return plain.readinessOf(row.importing, head);
    }
};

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
        model_admission.retryWaitSql("operation_id", session) ++ " AS retry_operation," ++
        model_admission.retryWaitSql("retry_due_at_ms", session) ++ " AS retry_due_at_ms," ++
        model_admission.brokenTurnSql(session) ++ " AS broken";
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
    retry_operation: ?u64,
    retry_due_at_ms: ?u64,
    broken: bool,
};

const readiness = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT " ++ columnsSql("s.session_ref") ++ " FROM session s JOIN session_state state ON state.session_ref=s.session_ref WHERE s.session_ref>=?1 AND (?2=1 OR s.session_ref IN (" ++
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
const action_stops_joins = "LEFT JOIN command selecting @index(command_stop_turn) ON selecting.session_ref=action.session_ref AND selecting.selected_turn_id=operation.turn_id ";

const unstarted_calls = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT action.session_ref,action.action_id,arguments.content_id IS NULL AS arguments_gone," ++
        tool_defs.sql.runnerOf("tool.owner", "tool.name") ++ " AS runner,action.background_position IS NOT NULL AS background,active.outcome_code IS NULL AS turn_open," ++
        action_stops_selected ++ ",target.action_id IS NOT NULL AND target.resolution_code IS NULL AS waits " ++
        action_domain.ready_call_from_sql ++ action_stops_joins ++
        "LEFT JOIN action_stop waiting ON waiting.source_action_id=action.action_id LEFT JOIN action_operation target ON target.action_id=waiting.target_action_id " ++
        "WHERE action.session_ref" ++ in_batch ++ " AND action.resolved_at=0 AND action.authorized=1 AND " ++ action_read.unstarted("action") ++ " AND " ++ action_domain.offered_name_sql,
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

pub fn reportLeftOut(operation: []const u8, session: *const change_ring.Id, cause: anyerror) void {
    stderr.print("rui: {s} left out damaged Session {s}: {s}\n", .{ operation, session, @errorName(cause) });
}

const Batch = struct {
    sessions: []const change_ring.Id,
    found: []Found,

    pub fn unreadable(_: *Batch) bool {
        return true;
    }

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
        "JOIN session_state state ON state.session_ref=waiting.session_ref WHERE waiting.resolved_at=0 AND " ++ rules.render(store_schema.retryAllowanceOpen("waiting")) ++ " AND waiting.retry_due_at_ms>0) AS waiting " ++
        "FROM turn active JOIN model_call current ON current.operation_id=active.operation_id " ++
        "JOIN session_state state ON state.session_ref=active.session_ref WHERE active.outcome_at=0 AND current.resolution_code IS NULL AND current.retry_due_at_ms IS NOT NULL LIMIT 1",
    .Args = struct {},
    .Row = struct { retrying: u64, waiting: bool },
    .cardinality = .optional,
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
        .retry_open = if (row.retry_operation) |operation| .{ .operation = operation, .due_at_ms = row.retry_due_at_ms orelse 0 } else null,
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

const scope_room = 256;
comptime {
    std.debug.assert(scope_room % batch == 0);
}

pub const Reading = struct {
    sessions: [scope_room]change_ring.Id = undefined,
    actions: [scope_room]change_ring.Actions = undefined,
    found: [scope_room]Found = undefined,
    batches: [scope_room / batch]Batch = undefined,
    head_batches: [scope_room / batch]Batch = undefined,
    filling: Ready.Filling = undefined,
    borrowed: bool = false,

    committed_check: if (@import("builtin").is_test) CommittedCheck else void = if (@import("builtin").is_test) .{} else {},

    const CommittedCheck = struct {
        found: [batch]Found = undefined,
        into: Batch = .{ .sessions = &.{}, .found = &.{} },
    };

    fn use(reading: *Reading, borrowed: bool) void {
        std.debug.assert(reading.borrowed != borrowed);
        reading.borrowed = borrowed;
    }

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
            if (Oracle.isDamaged(id)) continue;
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

pub const Ready = struct {
    parked: ?*ready_set.Parked = null,
    set: ready_set.ReadySet = .empty,
    through: ?u64 = null,
    rebuilds: u64 = 0,
    covered: ?change_ring.Touched = null,
    held: bool = false,
    left: ready_set.LeftOut = .empty,

    const allocator = if (@import("builtin").is_test) std.testing.allocator else std.heap.smp_allocator;

    pub const Targets = struct {
        stamps: [store_slice.max_count]u64 = undefined,
        bases: [store_slice.max_count]?u64 = undefined,
        len: u8 = 0,

        pub fn of(stamps: []const u64) Targets {
            var targets: Targets = .{ .len = @intCast(stamps.len) };
            @memcpy(targets.stamps[0..stamps.len], stamps);
            return targets;
        }
    };

    pub const Queued = union(enum) {
        none,
        sessions: struct { reading: *Reading, len: usize, targets: ?Targets, covers: ?change_ring.Touched = null },
        everything: struct { reading: *Reading, targets: Targets },

        pub fn discard(queued: *Queued) void {
            switch (queued.*) {
                .none => return,
                inline else => |*read| read.reading.use(false),
            }
            queued.* = .none;
        }
    };

    pub fn deinit(ready: *Ready) void {
        ready.set.deinit(allocator);
        ready.left.deinit(allocator);
        ready.* = .{};
    }

    pub fn crossed(ready: *const Ready, from: u64, now: u64) bool {
        const first = ready.set.nextRetryDue(@min(from, now), null) orelse return false;
        return first <= @max(from, now);
    }

    pub fn orderAdmissions(ready: *Ready, order: ?*const ready_set.RecoveryOrder) void {
        ready.set.orderAdmissions(order);
    }

    pub fn park(ready: *Ready, entry: *ready_set.Parked, session: change_ring.Id) void {
        entry.* = .{ .session = session, .next = ready.parked };
        ready.parked = entry;
    }

    pub fn takeReady(ready: *Ready, comptime returned: fn (*ready_set.Parked) bool) ?*ready_set.Parked {
        var next = &ready.parked;
        while (next.*) |entry| : (next = &entry.next) {
            if (!returned(entry)) continue;
            next.* = entry.next;
            return entry;
        }
        return null;
    }

    pub fn modelsReady(ready: *const Ready) usize {
        return ready.set.modelsReady();
    }

    pub fn actionsReady(ready: *const Ready, lane: ready_set.Lane) usize {
        return ready.set.actionsReady(lane);
    }

    pub fn coreWorkReady(ready: *const Ready) bool {
        return ready.actionsReady(.core) != 0 or ready.actionsReady(.local) != 0 or ready.actionsReady(.mcp) != 0 or ready.set.pickDeclined() != null;
    }

    pub fn trusted(ready: *const Ready) bool {
        return ready.through != null;
    }

    pub fn current(ready: *const Ready, generation: u64) bool {
        return ready.through == generation and !ready.held;
    }

    pub fn arrive(ready: *Ready) void {
        ready.set.arrive();
    }

    pub fn distrust(ready: *Ready) void {
        ready.through = null;
        ready.covered = null;
        ready.held = false;
    }

    pub fn entering(ready: *Ready) void {
        ready.covered = null;
    }

    pub fn acceptLocal(ready: *Ready, touched: *const change_ring.Touched) bool {
        const covered = ready.covered orelse return false;
        ready.covered = null;
        return covered.same(touched);
    }

    pub fn hold(ready: *Ready) void {
        ready.held = true;
    }

    pub fn published(ready: *Ready, previous: u64, generation: u64) void {
        if (!ready.held and ready.through == previous) ready.through = generation;
        ready.held = false;
    }

    fn admits(filter: ?Home, id: *const change_ring.Id) bool {
        return if (filter) |home| home.owns(id) else true;
    }

    fn addTouched(sessions: *Collector, commit: anytype, filter: ?Home) bool {
        if (commit.everything) return false;
        for (commit.listed()) |*entry| if (entry.moved and admits(filter, &entry.session) and !sessions.add(&entry.session, entry.actions, .newest)) return false;
        return true;
    }

    fn scope(since: u64, reading: *Reading, changes: *const change_ring.Ring, filter: ?Home, touched: ?*const change_ring.Touched, held: ?*const change_ring.TouchedOf(change_ring.outbox_max)) ?[]const change_ring.Id {
        var newer = switch (changes.walk(since)) {
            .forgotten => return null,
            .entries => |entries| entries,
        };
        var sessions: Collector = .{ .room = &reading.sessions, .actions = &reading.actions };
        while (newer.next()) |visit| if (visit.moved and admits(filter, &visit.session) and !sessions.add(&visit.session, visit.actions, .older)) return null;
        if (held) |pending| if (!addTouched(&sessions, pending, filter)) return null;
        if (touched) |commit| if (!addTouched(&sessions, commit, filter)) return null;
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

    fn queue(reading: *Reading, reader: anytype, scope_sessions: []const change_ring.Id, targets: ?Targets, committed: ?*const rsql.HeadsRead) Queued {
        std.debug.assert(scope_sessions.len <= scope_room and (scope_sessions.len == 0 or scope_sessions.ptr == &reading.sessions));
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
        return .{ .sessions = .{ .reading = reading, .len = scope_sessions.len, .targets = targets } };
    }

    pub fn canStartBash(ready: *const Ready, caught_up: bool, capacity: action_domain.Capacity) bool {
        return caught_up and capacity.workInput().bash_open and ready.set.pickAction(openLanes(capacity)) == null;
    }

    pub fn leftOut(ready: *const Ready) *const ready_set.LeftOut {
        return &ready.left;
    }

    pub fn leavesAnyOut(ready: *const Ready) bool {
        return ready.left.count() != 0;
    }

    pub fn leaveOut(ready: *Ready, session: change_ring.Id) void {
        _ = ready.exclude(session, ready.set.heldRow(session));
    }

    fn exclude(ready: *Ready, session: change_ring.Id, row: ?ready_set.Readiness) bool {
        ready.left.put(allocator, session, row) catch {
            ready.distrust();
            return false;
        };
        ready.set.apply(allocator, session, null) catch {
            ready.distrust();
            return false;
        };
        return true;
    }

    fn changed(ready: *Ready, session: change_ring.Id, row: ?ready_set.Readiness) !void {
        _ = ready.left.remove(session);
        try ready.set.apply(allocator, session, row);
    }

    fn rebuilt(ready: *Ready, session: change_ring.Id, row: ready_set.Readiness) !void {
        if (ready.left.getPtr(session)) |known| {
            if (known.* == null) known.* = row;
            if (std.meta.eql(known.*.?, row)) return;
        }
        try ready.changed(session, row);
    }

    pub fn matchesSurvey(ready: *const Ready) bool {
        comptime std.debug.assert(@import("builtin").is_test);
        return ready.trusted() and !ready.leavesAnyOut();
    }

    pub fn oldestModels(ready: *const Ready, gate: connection_pause.Gate, kind: model_admission.ModelAdmissionKind, into: []ready_set.Pick) []ready_set.Pick {
        return ready.set.oldestModels(switch (kind) {
            .message => .message,
            .open_turn_message => .open_turn_message,
            .tool_continuation => .continuation,
        }, admitted(gate), into);
    }

    pub fn oldestBash(ready: *const Ready, capacity: action_domain.Capacity, into: []ready_set.ActionPick) []ready_set.ActionPick {
        return if (openLanes(capacity).contains(.bash)) ready.set.pickOldest(.bash, into) else into[0..0];
    }

    pub fn answers(ready: *const Ready, gate: connection_pause.Gate, paused: bool, capacity: ?action_domain.Capacity) Answers {
        return .{
            .call = if (capacity) |open| ready.set.pickAvailable(openLanes(open), ready.parked) else null,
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

    pub const Home = struct {
        index: u8,
        count: u8,

        pub fn owns(home: Home, id: *const change_ring.Id) bool {
            return store_slice.home(id, home.count) == home.index;
        }
    };

    pub const Homes = struct {
        readies: [store_slice.max_count]*Ready = undefined,
        len: u8 = 0,
        filter: ?Home = null,

        pub fn from(readies: []const *Ready) Homes {
            std.debug.assert(readies.len != 0 and readies.len <= store_slice.max_count);
            var homes: Homes = .{ .len = @intCast(readies.len) };
            for (readies, homes.readies[0..readies.len]) |ready, *slot| slot.* = ready;
            return homes;
        }

        pub fn local(ready: *Ready, home: Home) Homes {
            var homes: Homes = .{ .len = 1, .filter = home };
            homes.readies[0] = ready;
            return homes;
        }

        fn owns(homes: Homes, id: *const change_ring.Id) bool {
            return admits(homes.filter, id);
        }

        fn since(homes: Homes) ?u64 {
            var oldest: u64 = std.math.maxInt(u64);
            for (homes.readies[0..homes.len]) |ready| oldest = @min(oldest, ready.through orelse return null);
            return oldest;
        }

        fn homeIndex(homes: Homes, ref: *const change_ring.Id) usize {
            return store_slice.home(ref, homes.len);
        }

        fn homeOf(homes: Homes, ref: *const change_ring.Id) *Ready {
            return homes.readies[homes.homeIndex(ref)];
        }

        pub fn distrust(homes: Homes) void {
            for (homes.readies[0..homes.len]) |ready| ready.distrust();
        }

        pub fn catchUp(homes: Homes, reading: *Reading, reader: anytype, served: *const provider_route.Served, changes: *const change_ring.Ring, touched: ?*const change_ring.Touched, held: ?*const change_ring.TouchedOf(change_ring.outbox_max), committed: ?*const rsql.HeadsRead, targets: Targets) Queued {
            var issued = targets;
            for (homes.readies[0..homes.len], issued.bases[0..homes.len]) |ready, *base| base.* = ready.through;
            reading.use(true);
            if (homes.since()) |oldest| {
                if (scope(oldest, reading, changes, homes.filter, touched, held)) |sessions| {
                    var queued = queue(reading, reader, sessions, issued, committed);
                    queued.sessions.covers = if (touched) |commit| commit.* else null;
                    return queued;
                }
            }
            if (touched != null) {
                homes.distrust();
                reading.use(false);
                return .none;
            }
            return homes.queueRebuild(reading, reader, served, issued);
        }

        pub fn queueStale(homes: Homes, reading: *Reading, reader: anytype, session: change_ring.Id) Queued {
            if (!homes.owns(&session)) return .none;
            reading.use(true);
            reading.sessions[0] = session;
            reading.actions[0] = .unknown;
            return queue(reading, reader, reading.sessions[0..1], null, null);
        }

        pub fn refreshModel(homes: Homes, reader: anytype, session: change_ring.Id, stopped: bool, served: *const provider_route.Served) !void {
            if (!homes.owns(&session)) return;
            var observed: StatementRow = .{ .session = session };
            reader.readEach(readiness, .{ .from = &session, .every = true, .limit = 1 }, 1, &observed);
            try reader.run();
            if (observed.row) |*row| if (row.broken) {
                reportLeftOut("dispatch work read", &session, error.CorruptStore);
                _ = homes.homeOf(&session).exclude(session, readinessOf(row, served));
                return;
            };
            var next = if (observed.row) |*row| readinessOf(row, served) else ready_set.Readiness{ .provider = null };
            if (stopped) {
                next.message = null;
                next.open_turn_message = null;
                next.continuation = null;
            }
            homes.homeOf(&session).changed(session, next) catch homes.distrust();
        }

        fn queueRebuild(homes: Homes, reading: *Reading, reader: anytype, served: *const provider_route.Served, targets: Targets) Queued {
            for (homes.readies[0..homes.len]) |ready| {
                ready.set.clear();
                ready.through = null;
            }
            reading.filling = .{ .homes = homes, .served = served };
            readOpen(reader, &reading.filling);
            return .{ .everything = .{ .reading = reading, .targets = targets } };
        }

        fn staleAt(homes: Homes, targets: ?Targets) [store_slice.max_count]bool {
            var stale: [store_slice.max_count]bool = @splat(false);
            if (targets) |read| {
                std.debug.assert(read.len == homes.len);
                for (homes.readies[0..homes.len], read.bases[0..homes.len], stale[0..homes.len]) |ready, base, *out| out.* = ready.through != base;
            }
            return stale;
        }

        pub fn settle(homes: Homes, queued: *Queued, served: *const provider_route.Served) void {
            defer queued.discard();
            switch (queued.*) {
                .none => return,
                .sessions => |*read| {
                    const reading = read.reading;
                    if (@import("builtin").is_test) reading.expectCommitted();
                    const stale = homes.staleAt(read.targets);
                    for (reading.sessions[0..read.len], reading.found[0..read.len]) |id, *found| {
                        const i = homes.homeIndex(&id);
                        if (stale[i]) continue;
                        if (!found.consistent()) {
                            reportLeftOut("dispatch work read", &id, error.CorruptStore);
                            if (!homes.readies[i].exclude(id, found.readiness(served))) return homes.distrust();
                            continue;
                        }
                        homes.readies[i].changed(id, found.readiness(served)) catch return homes.distrust();
                    }
                    for (homes.readies[0..homes.len], 0..) |ready, i| {
                        if (stale[i]) {
                            ready.distrust();
                            continue;
                        }
                        if (read.targets) |targets| {
                            ready.through = targets.stamps[i];
                            ready.held = false;
                        }
                        ready.covered = read.covers;
                    }
                },
                .everything => |read| {
                    for (homes.readies[0..homes.len]) |ready| ready.covered = null;
                    if (read.reading.filling.failed) return;
                    std.debug.assert(read.targets.len == homes.len);
                    for (homes.readies[0..homes.len], 0..) |ready, i| {
                        ready.through = read.targets.stamps[i];
                        ready.held = false;
                        ready.rebuilds += 1;
                    }
                },
            }
        }
    };

    const Filling = struct {
        homes: Homes,
        served: *const provider_route.Served,
        failed: bool = false,

        pub fn unreadable(_: *Filling) bool {
            return true;
        }

        pub fn visit(filling: *Filling, row: *const Row) bool {
            const id = idOf(row) orelse return true;
            if (!filling.homes.owns(&id)) return true;
            const ready = filling.homes.homeOf(&id);
            if (row.broken) {
                if (!ready.left.contains(id)) reportLeftOut("dispatch work read", &id, error.CorruptStore);
                filling.failed = !ready.exclude(id, readinessOf(row, filling.served));
                return !filling.failed;
            }
            ready.rebuilt(id, readinessOf(row, filling.served)) catch {
                filling.failed = true;
                return false;
            };
            return true;
        }
    };
};

const StatementRow = struct {
    session: change_ring.Id,
    row: ?Row = null,

    pub fn unreadable(_: *StatementRow) bool {
        return true;
    }

    pub fn visit(found: *StatementRow, row: *const Row) bool {
        if (idOf(row)) |id| if (std.mem.eql(u8, &id, &found.session)) {
            found.row = row.*;
        };
        return false;
    }
};

pub const Probe = if (@import("builtin").is_test) struct {
    pub const statement_query = readiness;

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
} else struct {};

pub const HandEdits = if (@import("builtin").is_test) struct {
    seen: ?i64 = 0,

    pub fn left(edits: *HandEdits, total: i64) void {
        if (edits.seen != null) edits.seen = total;
    }

    pub fn finished(edits: *HandEdits) void {
        edits.seen = null;
    }

    pub fn entering(edits: *const HandEdits, total: i64, ready: *Ready) void {
        if (total == edits.seen orelse return) return;
        ready.left.clearRetainingCapacity();
        ready.distrust();
    }
} else struct {};

pub const Oracle = if (@import("builtin").is_test) struct {
    fresh: Ready = .{},
    filling: Ready.Filling = undefined,
    continuation: model_admission.tool_continuation_selection.Result = null,
    message: model_admission.runnable_selection.Result = null,
    paused: bool = false,
    calls: action_domain.CoreSelection = .{},
    retry: retrying_attempt.Result = null,
    checks: [scope_room]model_admission.ScopedIdleCheck = undefined,
    home: Ready.Home = .{ .index = 0, .count = 1 },

    fn isDamaged(id: *const change_ring.Id) bool {
        return if (plain.HeadOracle.damaged) |*found| std.mem.eql(u8, found, id) else false;
    }

    pub fn queue(oracle: *Oracle, reader: anytype, served: *const provider_route.Served, paused: bool, capacity: action_domain.Capacity, home: Ready.Home) void {
        if (plain.HeadOracle.damaged != null) return;
        oracle.paused = paused;
        oracle.home = home;
        oracle.calls.queue(reader, capacity, null);
        if (paused) reader.read(model_admission.open_turn_selection, .{}, &oracle.message) else reader.read(model_admission.runnable_selection, .{}, &oracle.message);
        oracle.filling = .{ .homes = Ready.Homes.local(&oracle.fresh, home), .served = served };
        readOpen(reader, &oracle.filling);
        reader.read(model_admission.tool_continuation_selection, .{}, &oracle.continuation);
        reader.read(retrying_attempt, .{}, &oracle.retry);
    }

    pub fn queueChecks(oracle: *Oracle, reader: anytype, queued: *const Ready.Queued) void {
        if (plain.HeadOracle.damaged != null or queued.* != .sessions) return;
        const read = &queued.sessions;
        for (read.reading.sessions[0..read.len], oracle.checks[0..read.len]) |*id, *check| check.queue(reader, id);
    }

    pub fn expectConsistent(oracle: *const Oracle, queued: *const Ready.Queued) !void {
        if (plain.HeadOracle.damaged != null or queued.* != .sessions) return;
        const read = &queued.sessions;
        for (read.reading.sessions[0..read.len], read.reading.found[0..read.len], oracle.checks[0..read.len]) |*id, *found, *check| {
            std.testing.expectEqual(check.consistent(), found.consistent()) catch |err| {
                std.debug.print("Session {s}: statements {}, facts {}\n", .{ id, check.consistent(), found.consistent() });
                return err;
            };
        }
    }

    fn expectLocal(oracle: *const Oracle, local: ?*const change_ring.Id, global: ?*const change_ring.Id) !void {
        if (oracle.home.count == 1) {
            try std.testing.expectEqual(global != null, local != null);
            if (global) |id| try std.testing.expectEqualSlices(u8, id, local.?);
            return;
        }
        const id = global orelse return std.testing.expect(local == null);
        if (oracle.home.owns(id)) try std.testing.expect(local != null);
    }

    fn expectRetry(oracle: *const Oracle, retry: bool, retry_waiting: bool) !void {
        if (oracle.home.count == 1) {
            try std.testing.expectEqual(oracle.retry != null, retry);
            try std.testing.expectEqual(if (oracle.retry) |found| found.waiting else false, retry_waiting);
        } else if (oracle.retry == null) try std.testing.expect(!retry);
        try std.testing.expectEqual(oracle.fresh.set.retrying(), retry);
    }

    fn expectMessage(oracle: *const Oracle, kept: *const ready_set.ReadySet, providers: ready_set.Providers, answered: bool) !void {
        const kind: ready_set.ModelKind = if (oracle.paused) .open_turn_message else .message;
        const pick = oracle.fresh.set.pickModel(kind, providers);
        if (oracle.home.count == 1) {
            try expectPick(pick, if (oracle.message) |found| .{ found.session.ref, found.first_admission.get() } else null);
        } else try oracle.expectLocal(if (pick) |*found| &found.session else null, if (oracle.message) |*found| &found.session.ref else null);
        try std.testing.expectEqual(kept.pickModel(kind, providers) != null, answered);
    }

    fn expectContinuation(oracle: *const Oracle, kept: *const ready_set.ReadySet, providers: ready_set.Providers, answered: bool) !void {
        const fresh = oracle.fresh.set.pickModel(.continuation, providers);
        try oracle.expectLocal(if (fresh) |*found| &found.session else null, if (oracle.continuation) |*found| &found.session.ref else null);
        try std.testing.expectEqual(kept.pickModel(.continuation, providers) != null, answered);
    }

    fn expectKept(oracle: *const Oracle, kept: *const ready_set.ReadySet) !void {
        try std.testing.expect(kept.matches(&oracle.fresh.set));
    }

    pub fn deinit(oracle: *Oracle) void {
        oracle.fresh.deinit();
    }

    fn expectCalls(oracle: *const Oracle, ready: *const Ready, gate: connection_pause.Gate, paused: bool, capacity: action_domain.Capacity, answered: model_admission.Kept) !void {
        const fresh = &oracle.fresh.set;
        const picked = fresh.pickAction(openLanes(capacity));
        try oracle.expectLocal(if (picked) |*found| &found.session else null, if (oracle.calls.ready) |*found| &found.session.ref else null);
        if (oracle.home.count == 1) {
            if (oracle.calls.ready) |found| {
                try std.testing.expectEqual(found.action_id.get(), picked.?.key);
                try std.testing.expectEqual(found.arguments_gone, picked.?.gone);
            }
            try std.testing.expectEqual(oracle.calls.declined != null, fresh.pickDeclined() != null);
            if (oracle.calls.declined) |found| try std.testing.expectEqual(found.action_id.get(), fresh.pickDeclined().?.key);
        } else if (oracle.calls.declined == null) try std.testing.expect(fresh.pickDeclined() == null);
        const kept = ready.answers(gate, paused, capacity).kept();
        try std.testing.expectEqual(kept.core_call, answered.core_call);
        try std.testing.expectEqual(kept.mcp, answered.mcp);
        try std.testing.expectEqual(kept.bash, answered.bash);
    }

    pub fn expect(oracle: *const Oracle, ready: *const Ready, answered: model_admission.Kept, gate: connection_pause.Gate, capacity: action_domain.Capacity) !void {
        if (plain.HeadOracle.damaged != null) return;
        try std.testing.expect(!oracle.filling.failed);
        const providers = admitted(gate);
        try oracle.expectMessage(&ready.set, providers, answered.message);
        try oracle.expectContinuation(&ready.set, providers, answered.continuation);
        try oracle.expectCalls(ready, gate, oracle.paused, capacity, answered);
        try oracle.expectRetry(answered.retry, answered.retry and answered.retry_waiting);
        try oracle.expectKept(&ready.set);
    }

    pub fn expectWork(oracle: *const Oracle, ready: *const Ready, work: model_admission.DispatchWork, gate: connection_pause.Gate, capacity: action_domain.Capacity) !void {
        if (plain.HeadOracle.damaged != null) return;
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

    pub fn report(oracle: *const Oracle, ready: *const Ready, gate: connection_pause.Gate, capacity: action_domain.Capacity) void {
        const print = std.debug.print;
        const work = capacity.workInput();
        print("ready set disagreement: home={d}/{d} paused={} credit={s} mcp_open={} bash_open={}\n", .{ oracle.home.index, oracle.home.count, oracle.paused, @tagName(work.free_credit), work.mcp_open, work.bash_open });
        if (oracle.calls.ready) |found| {
            print("  read call: action {d} session {s} runner {s} gone={}\n", .{ found.action_id.get(), &found.session.ref, @tagName(found.runner), found.arguments_gone });
        } else print("  read call: none\n", .{});
        if (oracle.message) |found| print("  read message: session {s} admission {d}\n", .{ &found.session.ref, found.first_admission.get() }) else print("  read message: none\n", .{});
        if (oracle.continuation) |found| print("  read continuation: session {s}\n", .{&found.session.ref}) else print("  read continuation: none\n", .{});
        print("  read retry: {}\n", .{oracle.retry != null});
        for ([_]struct { []const u8, *const ready_set.ReadySet }{ .{ "fresh", &oracle.fresh.set }, .{ "kept", &ready.set } }) |side| {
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
    ring.record(1, &earlier, null);
    var later: change_ring.Touched = .{};
    later.add(.{ .session = "000004".*, .workspace = 1, .moved = true });
    later.mark(&"000004".*, .{ .actions = false });
    ring.record(2, &later, null);
    var touched: change_ring.Touched = .{};
    touched.add(.{ .session = "000001".*, .workspace = 1, .moved = true });
    touched.add(.{ .session = "000003".*, .workspace = 1, .moved = true });
    touched.add(.{ .session = "000006".*, .workspace = 1 });
    touched.mark(&"000001".*, .{ .actions = false });
    touched.mark(&"000003".*, .{ .actions = false });
    var reading: Reading = .{};
    const sessions = Ready.scope(0, &reading, &ring, null, &touched, null).?;
    try std.testing.expectEqual(@as(usize, 4), sessions.len);
    const known = reading.actions[0..sessions.len];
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
    reading: *const Reading,
    committed: *const rsql.HeadsRead,
    heads: [scope_room]change_ring.Id = undefined,
    head_count: usize = 0,
    actions: [scope_room]change_ring.Id = undefined,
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

        var reading: Reading = .{};
        for (cases, 0..) |case, at| {
            reading.sessions[at] = case.id;
            reading.actions[at] = case.actions;
        }
        var probe: QueueProbe = .{ .reading = &reading, .committed = &committed };
        reading.use(true);
        var queued = Ready.queue(&reading, &probe, reading.sessions[0..cases.len], onlyTarget(7), &committed);
        defer queued.discard();
        try std.testing.expectEqual(@as(usize, cases.len), queued.sessions.len);
        reading.expectCommitted();

        var handed: usize = 0;
        for (cases) |case| {
            const kept = !rows_moved and case.given == .written;
            if (kept) handed += 1;
            try std.testing.expectEqual(!kept, probe.headRead(&case.id));
            if (case.actions != .none) try std.testing.expect(probe.actionRead(&case.id));
            const at = for (reading.sessions[0..cases.len], 0..) |*id, at| {
                if (std.mem.eql(u8, id, &case.id)) break at;
            } else return error.TestUnexpectedResult;
            try std.testing.expectEqual(case.actions, reading.actions[at]);
            if (kept) try std.testing.expectEqual(plain.readinessOf(true, open), reading.found[at].session.?);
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
        var reading: Reading = .{};
        for (case.handed, 0..) |handed, at| {
            const id = &reading.sessions[at];
            _ = std.fmt.bufPrint(id, "h{d:0>5}", .{at}) catch unreachable;
            committed.record(id, .{ .state = .idle, .provider = codex, .importing = false });
            committed.wrote(id, open, if (handed) work else null);
            reading.actions[at] = if (handed) .some else case.unhanded;
        }
        committed.rows_moved = case.rows_moved;
        var probe: QueueProbe = .{ .reading = &reading, .committed = &committed };
        reading.use(true);
        var queued = Ready.queue(&reading, &probe, reading.sessions[0..case.handed.len], onlyTarget(7), &committed);
        defer queued.discard();
        try std.testing.expectEqual(case.action_batches, probe.action_batches);
        for (reading.sessions[0..case.handed.len], reading.found[0..case.handed.len], reading.actions[0..case.handed.len]) |*id, found, actions| {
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
    const Case = struct { through: ?u64, covered: ?change_ring.Touched, generation: u64, previous: u64, recorded: *const change_ring.Touched, after: ?u64 };
    const cases = [_]Case{
        .{ .through = 7, .covered = covered, .generation = 8, .previous = 7, .recorded = &covered, .after = 8 },
        .{ .through = 7, .covered = covered, .generation = 9, .previous = 8, .recorded = &covered, .after = 7 },
        .{ .through = 7, .covered = covered, .generation = 8, .previous = 7, .recorded = &other, .after = 7 },
        .{ .through = 7, .covered = covered, .generation = 8, .previous = 7, .recorded = &grown, .after = 7 },
        .{ .through = 7, .covered = covered, .generation = 8, .previous = 7, .recorded = &messaged, .after = 7 },
        .{ .through = 7, .covered = covered, .generation = 8, .previous = 7, .recorded = &controlled, .after = 7 },
        .{ .through = 7, .covered = covered, .generation = 8, .previous = 7, .recorded = &controlled_all, .after = 7 },
        .{ .through = 7, .covered = null, .generation = 8, .previous = 7, .recorded = &covered, .after = 7 },
        .{ .through = null, .covered = covered, .generation = 8, .previous = 7, .recorded = &covered, .after = null },
        .{ .through = 7, .covered = covered, .generation = 12, .previous = 7, .recorded = &covered, .after = 12 },
        .{ .through = 5, .covered = covered, .generation = 12, .previous = 7, .recorded = &covered, .after = 5 },
        .{ .through = 7, .covered = covered, .generation = 12, .previous = 7, .recorded = &other, .after = 7 },
        .{ .through = 7, .covered = null, .generation = 12, .previous = 7, .recorded = &covered, .after = 7 },
        .{ .through = null, .covered = covered, .generation = 12, .previous = 7, .recorded = &covered, .after = null },
    };
    for (cases) |case| {
        var ready: Ready = .{ .through = case.through, .covered = case.covered };
        if (!ready.acceptLocal(case.recorded)) ready.hold();
        ready.published(case.previous, case.generation);
        try std.testing.expectEqual(case.after, ready.through);
        try std.testing.expectEqual(@as(?change_ring.Touched, null), ready.covered);
    }
}

test "L1 S3c a held entry the ready set did not cover keeps it not current until a catch-up reads it" {
    var touched: change_ring.Touched = .{};
    touched.add(.{ .session = "s00001".*, .workspace = 1, .moved = true });
    var ready: Ready = .{ .through = 7 };
    if (!ready.acceptLocal(&touched)) ready.hold();
    try std.testing.expect(!ready.current(7));
    ready.published(7, 8);
    try std.testing.expectEqual(@as(?u64, 7), ready.through);
    try std.testing.expect(!ready.held);
    try std.testing.expect(!ready.current(8));
}

test "L1 S3c a covered held entry stays current at the last published stamp and moves with the publish" {
    var touched: change_ring.Touched = .{};
    touched.add(.{ .session = "s00001".*, .workspace = 1, .moved = true });
    var ready: Ready = .{ .through = 7, .covered = touched };
    if (!ready.acceptLocal(&touched)) ready.hold();
    try std.testing.expect(ready.current(7));
    ready.published(7, 8);
    try std.testing.expect(ready.current(8));
}

const PendingRows = struct {
    heads: *Batch = undefined,
    calls: *Batch = undefined,

    pub fn readEach(rows: *PendingRows, comptime S: type, _: anytype, _: u64, into: anytype) void {
        if (S == session_heads) rows.heads = into;
        if (S == unstarted_calls) rows.calls = into;
    }

    fn head(rows: PendingRows, id: change_ring.Id, message: ?u64) !void {
        const detail = if (message) |position| session_state.detail.encode(.{ .queue = .{ .first = position, .last = position } }) else null;
        const row: HeadRow = .{
            .session_ref = try .from(&id),
            .provider = provider_route.nameOf(.codex),
            .importing = false,
            .detail = if (detail) |*text| try .from(text.slice()) else null,
            .broken = false,
        };
        try std.testing.expect(rows.heads.visit(&row));
    }

    fn action(rows: PendingRows, id: change_ring.Id, action_id: u64) !void {
        const row: CallRow = .{
            .session_ref = try .from(&id),
            .action_id = .of(action_id),
            .arguments_gone = false,
            .runner = .bash,
            .background = true,
            .turn_open = false,
            .selected = false,
            .direct = false,
            .waits = false,
        };
        try std.testing.expect(rows.calls.visit(&row));
    }

    fn expectPicks(ready: *const Ready, id: change_ring.Id, message: u64, action_id: u64) !void {
        try std.testing.expectEqual(ready_set.Pick{ .session = id, .key = message }, ready.set.pickModel(.message, .full).?);
        try std.testing.expectEqual(ready_set.ActionPick{ .session = id, .key = action_id, .lane = .bash, .gone = false }, ready.set.pickAction(.initOne(.bash)).?);
    }
};

fn onlyHome(ready: *Ready) Ready.Homes {
    return Ready.Homes.from(&.{ready});
}

fn onlyTarget(stamp: u64) Ready.Targets {
    var targets: Ready.Targets = .{ .len = 1 };
    targets.stamps[0] = stamp;
    return targets;
}

test "interleaved readiness reads keep their own heads and Actions when settled in reverse" {
    const served = provider_route.builtIns(.endpoint);
    var first: Ready = .{ .through = 0 };
    defer first.deinit();
    var second: Ready = .{ .through = 7 };
    defer second.deinit();
    var a: Reading = .{};
    var b: Reading = .{};
    var left: PendingRows = .{};
    var right: PendingRows = .{};
    const one = "s00001".*;
    const two = "s00002".*;
    var ring: change_ring.Ring = .{};
    var touched: change_ring.Touched = .{};
    touched.add(.{ .session = one, .workspace = 1, .moved = true });
    ring.record(1, &touched, null);
    var catch_up = onlyHome(&first).catchUp(&a, &left, &served, &ring, null, null, null, onlyTarget(ring.newest));
    var stale = onlyHome(&second).queueStale(&b, &right, two);
    try left.head(one, 11);
    try right.head(two, 22);
    try left.action(one, 33);
    try right.action(two, 44);
    onlyHome(&second).settle(&stale, &served);
    try std.testing.expect(first.current(0));
    onlyHome(&first).settle(&catch_up, &served);
    try std.testing.expect(first.current(1) and second.current(7));
    try PendingRows.expectPicks(&first, one, 11, 33);
    try PendingRows.expectPicks(&second, two, 22, 44);
}

test "a catch-up over two homes walks from the oldest home and moves each home to its own stamp" {
    const served = provider_route.builtIns(.endpoint);
    var first: Ready = .{ .through = 2 };
    defer first.deinit();
    var second: Ready = .{ .through = 5 };
    defer second.deinit();
    const homes = Ready.Homes.from(&.{ &first, &second });
    var reading: Reading = .{};
    var rows: PendingRows = .{};
    const one = "s00001".*;
    const two = "s00002".*;
    var ring: change_ring.Ring = .{};
    var touched: change_ring.Touched = .{};
    touched.add(.{ .session = one, .workspace = 1, .moved = true });
    ring.record(3, &touched, null);
    touched = .{};
    touched.add(.{ .session = two, .workspace = 1, .moved = true });
    ring.record(6, &touched, null);
    var targets: Ready.Targets = .{ .len = 2 };
    targets.stamps[0] = 4;
    targets.stamps[1] = 6;
    var catch_up = homes.catchUp(&reading, &rows, &served, &ring, null, null, null, targets);
    const read = catch_up.sessions;
    try std.testing.expectEqual(@as(usize, 2), read.len);
    var seen: [2]bool = .{ false, false };
    for (read.reading.sessions[0..read.len]) |*id| {
        if (std.mem.eql(u8, id, &one)) seen[0] = true;
        if (std.mem.eql(u8, id, &two)) seen[1] = true;
    }
    try std.testing.expect(seen[0] and seen[1]);
    try rows.head(one, 11);
    try rows.head(two, 22);
    try rows.action(one, 33);
    try rows.action(two, 44);
    homes.settle(&catch_up, &served);
    try std.testing.expectEqual(@as(?u64, 4), first.through);
    try std.testing.expectEqual(@as(?u64, 6), second.through);
}

test "a catch-up reply leaves a home whose coverage moved while it was read untouched, and distrusts it" {
    const served = provider_route.builtIns(.endpoint);
    var first: Ready = .{ .through = 2 };
    defer first.deinit();
    var second: Ready = .{ .through = 5 };
    defer second.deinit();
    const homes = Ready.Homes.from(&.{ &first, &second });
    var reading: Reading = .{};
    var rows: PendingRows = .{};
    const one = "000001".*;
    const two = "aaaaaa".*;
    try std.testing.expectEqual(@as(u8, 0), store_slice.home(&one, 2));
    try std.testing.expectEqual(@as(u8, 1), store_slice.home(&two, 2));
    var ring: change_ring.Ring = .{};
    var touched: change_ring.Touched = .{};
    touched.add(.{ .session = one, .workspace = 1, .moved = true });
    ring.record(3, &touched, null);
    touched = .{};
    touched.add(.{ .session = two, .workspace = 1, .moved = true });
    ring.record(6, &touched, null);
    var targets: Ready.Targets = .{ .len = 2 };
    targets.stamps[0] = 4;
    targets.stamps[1] = 6;
    var catch_up = homes.catchUp(&reading, &rows, &served, &ring, null, null, null, targets);
    try rows.head(one, 11);
    try rows.head(two, 22);
    try rows.action(one, 33);
    try rows.action(two, 44);
    second.through = 3;
    homes.settle(&catch_up, &served);
    try std.testing.expectEqual(@as(?u64, 4), first.through);
    try PendingRows.expectPicks(&first, one, 11, 33);
    try std.testing.expect(!second.trusted());
    try std.testing.expect(second.set.pickModel(.message, .full) == null);
    try std.testing.expect(second.set.pickAction(.initOne(.bash)) == null);
}

test "only a settled catch-up covers its commit's changes and a failed or discarded read leaves its destinations reusable" {
    var touched: change_ring.Touched = .{};
    touched.add(.{ .session = "s00001".*, .workspace = 1, .moved = true });
    const served = provider_route.builtIns(.endpoint);
    const ring: change_ring.Ring = .{ .newest = 7 };
    const Shape = enum { settled, damaged, unsettled };
    for (std.enums.values(Shape)) |shape| {
        var ready: Ready = .{ .through = 7 };
        defer ready.deinit();
        var reading: Reading = .{};
        var rows: PendingRows = .{};
        ready.entering();
        var queued = onlyHome(&ready).catchUp(&reading, &rows, &served, &ring, &touched, null, null, onlyTarget(ring.newest));
        try rows.head("s00001".*, if (shape == .damaged) null else 1);
        try rows.action("s00001".*, 2);
        switch (shape) {
            .settled, .damaged => onlyHome(&ready).settle(&queued, &served),
            .unsettled => queued.discard(),
        }
        if (!ready.acceptLocal(&touched)) ready.hold();
        ready.published(7, 8);
        try std.testing.expectEqual(@as(?u64, if (shape == .unsettled) 7 else 8), ready.through);
        if (shape == .damaged) try std.testing.expect(ready.set.pickModel(.message, .full) == null and ready.set.pickAction(.initOne(.bash)) == null);
        var next = onlyHome(&ready).queueStale(&reading, &rows, "s00001".*);
        try rows.head("s00001".*, 3);
        try rows.action("s00001".*, 4);
        onlyHome(&ready).settle(&next, &served);
        try PendingRows.expectPicks(&ready, "s00001".*, 3, 4);
    }
}

const RowFeed = struct {
    row: Row,

    pub fn readEach(feed: *RowFeed, comptime S: type, _: anytype, _: u64, into: anytype) void {
        if (S == readiness) _ = into.visit(&feed.row);
    }

    pub fn run(_: *RowFeed) !void {}
};

fn messageRow(id: change_ring.Id) !Row {
    return .{
        .session_ref = try .from(&id),
        .provider = provider_route.nameOf(.codex),
        .message = rsql.Positive.of(1),
        .open_turn_message = null,
        .continuation = null,
        .declined = null,
        .core = null,
        .local = null,
        .mcp = null,
        .bash = null,
        .retrying = false,
        .retry_operation = null,
        .retry_due_at_ms = null,
        .broken = false,
    };
}

test "L1 S2a a home owns the ids its count splits and a count of one owns every id" {
    const one = "000001".*;
    const two = "aaaaaa".*;
    const first: Ready.Home = .{ .index = 0, .count = 2 };
    const second: Ready.Home = .{ .index = 1, .count = 2 };
    try std.testing.expect(first.owns(&one) and !second.owns(&one));
    try std.testing.expect(second.owns(&two) and !first.owns(&two));
    const whole: Ready.Home = .{ .index = 0, .count = 1 };
    try std.testing.expect(whole.owns(&one) and whole.owns(&two));
}

test "L1 S2a a local catch-up reads only the ring visits its home owns" {
    const served = provider_route.builtIns(.endpoint);
    var ready: Ready = .{ .through = 2 };
    defer ready.deinit();
    var reading: Reading = .{};
    var rows: PendingRows = .{};
    const foreign = "000001".*;
    const owned = "aaaaaa".*;
    var ring: change_ring.Ring = .{};
    var touched: change_ring.Touched = .{};
    touched.add(.{ .session = foreign, .workspace = 1, .moved = true });
    ring.record(3, &touched, null);
    touched = .{};
    touched.add(.{ .session = owned, .workspace = 1, .moved = true });
    ring.record(5, &touched, null);
    const local = Ready.Homes.local(&ready, .{ .index = 1, .count = 2 });
    var catch_up = local.catchUp(&reading, &rows, &served, &ring, null, null, null, onlyTarget(ring.newest));
    const read = catch_up.sessions;
    try std.testing.expectEqual(@as(usize, 1), read.len);
    try std.testing.expectEqualSlices(u8, &owned, &reading.sessions[0]);
    try rows.head(owned, 11);
    try rows.action(owned, 33);
    local.settle(&catch_up, &served);
    try std.testing.expectEqual(@as(?u64, 5), ready.through);
    try PendingRows.expectPicks(&ready, owned, 11, 33);
}

test "L1 S2a a local catch-up over only foreign changes reads nothing and moves its home to its stamp" {
    const served = provider_route.builtIns(.endpoint);
    var ready: Ready = .{ .through = 2 };
    defer ready.deinit();
    var reading: Reading = .{};
    var rows: PendingRows = .{};
    var ring: change_ring.Ring = .{};
    var touched: change_ring.Touched = .{};
    touched.add(.{ .session = "000001".*, .workspace = 1, .moved = true });
    ring.record(3, &touched, null);
    const local = Ready.Homes.local(&ready, .{ .index = 1, .count = 2 });
    var catch_up = local.catchUp(&reading, &rows, &served, &ring, null, null, null, onlyTarget(ring.newest));
    try std.testing.expectEqual(@as(usize, 0), catch_up.sessions.len);
    local.settle(&catch_up, &served);
    try std.testing.expectEqual(@as(?u64, 3), ready.through);
    try std.testing.expectEqual(@as(usize, 0), ready.modelsReady());
}

test "L1 S2a a commit's pending touches admit only the sessions its home owns" {
    const served = provider_route.builtIns(.endpoint);
    var ready: Ready = .{ .through = 7 };
    defer ready.deinit();
    var reading: Reading = .{};
    var rows: PendingRows = .{};
    const foreign = "000001".*;
    const owned = "aaaaaa".*;
    const ring: change_ring.Ring = .{ .newest = 7 };
    var touched: change_ring.Touched = .{};
    touched.add(.{ .session = foreign, .workspace = 1, .moved = true });
    touched.add(.{ .session = owned, .workspace = 1, .moved = true });
    ready.entering();
    const local = Ready.Homes.local(&ready, .{ .index = 1, .count = 2 });
    var queued = local.catchUp(&reading, &rows, &served, &ring, &touched, null, null, onlyTarget(ring.newest));
    const read = queued.sessions;
    try std.testing.expectEqual(@as(usize, 1), read.len);
    try std.testing.expectEqualSlices(u8, &owned, &reading.sessions[0]);
    try rows.head(owned, 3);
    try rows.action(owned, 4);
    local.settle(&queued, &served);
    try PendingRows.expectPicks(&ready, owned, 3, 4);
}

test "L1 S2a singleton catch-ups over different homes keep their own heads and Actions when settled in reverse" {
    const served = provider_route.builtIns(.endpoint);
    var first: Ready = .{ .through = 0 };
    defer first.deinit();
    var second: Ready = .{ .through = 0 };
    defer second.deinit();
    var a: Reading = .{};
    var b: Reading = .{};
    var left: PendingRows = .{};
    var right: PendingRows = .{};
    const one = "000001".*;
    const two = "aaaaaa".*;
    var ring: change_ring.Ring = .{};
    var touched: change_ring.Touched = .{};
    touched.add(.{ .session = one, .workspace = 1, .moved = true });
    ring.record(1, &touched, null);
    touched = .{};
    touched.add(.{ .session = two, .workspace = 1, .moved = true });
    ring.record(2, &touched, null);
    const home_zero = Ready.Homes.local(&first, .{ .index = 0, .count = 2 });
    const home_one = Ready.Homes.local(&second, .{ .index = 1, .count = 2 });
    var catch_up = home_zero.catchUp(&a, &left, &served, &ring, null, null, null, onlyTarget(ring.newest));
    var other = home_one.catchUp(&b, &right, &served, &ring, null, null, null, onlyTarget(ring.newest));
    try left.head(one, 11);
    try right.head(two, 22);
    try left.action(one, 33);
    try right.action(two, 44);
    home_one.settle(&other, &served);
    home_zero.settle(&catch_up, &served);
    try PendingRows.expectPicks(&first, one, 11, 33);
    try PendingRows.expectPicks(&second, two, 22, 44);
}

test "L1 S2a a cold row another home owns is skipped and a count of one applies every row" {
    const served = provider_route.builtIns(.endpoint);
    var local: Ready = .{};
    defer local.deinit();
    var whole: Ready = .{};
    defer whole.deinit();
    const foreign_row = try messageRow("000001".*);
    const owned_row = try messageRow("aaaaaa".*);
    var filling: Ready.Filling = .{ .homes = Ready.Homes.local(&local, .{ .index = 1, .count = 2 }), .served = &served };
    try std.testing.expect(filling.visit(&foreign_row));
    try std.testing.expect(filling.visit(&owned_row));
    try std.testing.expect(!filling.failed);
    try std.testing.expectEqual(@as(usize, 1), local.modelsReady());
    var all: Ready.Filling = .{ .homes = Ready.Homes.local(&whole, .{ .index = 0, .count = 1 }), .served = &served };
    try std.testing.expect(all.visit(&foreign_row));
    try std.testing.expect(all.visit(&owned_row));
    try std.testing.expectEqual(@as(usize, 2), whole.modelsReady());
}

test "L1 S2b a refresh for a session another home owns neither reads nor inserts locally" {
    const served = provider_route.builtIns(.endpoint);
    var ready: Ready = .{};
    defer ready.deinit();
    const local = Ready.Homes.local(&ready, .{ .index = 1, .count = 2 });
    var feed: RowFeed = .{ .row = try messageRow("000001".*) };
    try local.refreshModel(&feed, "000001".*, false, &served);
    try std.testing.expectEqual(@as(usize, 0), ready.modelsReady());
    var reading: Reading = .{};
    var rows: PendingRows = .{};
    const queued = local.queueStale(&reading, &rows, "000001".*);
    try std.testing.expectEqual(std.meta.Tag(Ready.Queued).none, std.meta.activeTag(queued));
    feed.row = try messageRow("aaaaaa".*);
    try local.refreshModel(&feed, "aaaaaa".*, false, &served);
    try std.testing.expectEqual(@as(usize, 1), ready.modelsReady());
}

test "L1 S2c a split-home oracle certifies a global winner only when its home owns the winner" {
    const owned = "aaaaaa".*;
    const foreign = "000001".*;
    var oracle: Oracle = .{ .home = .{ .index = 1, .count = 2 } };
    defer oracle.deinit();
    try oracle.expectLocal(null, null);
    try oracle.expectLocal(&owned, &foreign);
    try oracle.expectLocal(&owned, &owned);
    try std.testing.expectError(error.TestUnexpectedResult, oracle.expectLocal(null, &owned));
    try std.testing.expectError(error.TestUnexpectedResult, oracle.expectLocal(&owned, null));
}

test "L1 S2c a single-home oracle keeps the exact winner key" {
    const winner = "000001".*;
    const other = "aaaaaa".*;
    var oracle: Oracle = .{};
    defer oracle.deinit();
    try oracle.expectLocal(&winner, &winner);
    try std.testing.expectError(error.TestExpectedEqual, oracle.expectLocal(null, &winner));
    try std.testing.expectError(error.TestExpectedEqual, oracle.expectLocal(&other, &winner));
}

test "L1 S2c a split-home oracle does not certify retries from a global LIMIT 1" {
    var split: Oracle = .{ .home = .{ .index = 0, .count = 2 } };
    defer split.deinit();
    try split.expectRetry(false, false);
    try std.testing.expectError(error.TestUnexpectedResult, split.expectRetry(true, false));
    split.retry = .{ .retrying = 1, .waiting = false };
    try split.expectRetry(false, false);
    var single: Oracle = .{};
    defer single.deinit();
    try std.testing.expectError(error.TestExpectedEqual, single.expectRetry(true, false));
}

test "L1 S3d a catch-up takes the current write's Action knowledge over an earlier held write's" {
    const id = "s00001".*;
    const ring: change_ring.Ring = .{};
    for ([_][2]change_ring.Actions{ .{ .none, .some }, .{ .some, .none } }) |pair| {
        var held: change_ring.TouchedOf(change_ring.outbox_max) = .{};
        held.add(.{ .session = id, .workspace = 1, .actions = pair[0], .moved = true });
        var touched: change_ring.Touched = .{};
        touched.add(.{ .session = id, .workspace = 1, .actions = pair[1], .moved = true });
        var reading: Reading = .{};
        const sessions = Ready.scope(ring.newest, &reading, &ring, null, &touched, &held).?;
        try std.testing.expectEqual(@as(usize, 1), sessions.len);
        try std.testing.expectEqual(pair[1], reading.actions[0]);
    }
}

test "a Session left out stays out of a rebuilt set until its facts change" {
    const id = "s00001".*;
    const waiting: ready_set.Readiness = .{ .provider = null, .message = 5 };
    const answered: ready_set.Readiness = .{ .provider = null, .message = 6 };
    for ([_]enum { first_rebuild, rebuild, change }{ .first_rebuild, .rebuild, .change }) |back| {
        var ready: Ready = .{ .through = 7 };
        defer ready.deinit();
        try ready.rebuilt(id, waiting);
        try std.testing.expectEqual(1, ready.set.len());
        ready.leaveOut(id);
        for (0..if (back == .first_rebuild) 0 else 2) |_| {
            ready.distrust();
            ready.set.clear();
            try ready.rebuilt(id, waiting);
            try std.testing.expectEqual(0, ready.set.len());
        }
        switch (back) {
            .first_rebuild, .rebuild => try ready.rebuilt(id, answered),
            .change => try ready.changed(id, waiting),
        }
        try std.testing.expectEqual(1, ready.set.len());
        try std.testing.expectEqual(0, ready.left.count());
    }
}
