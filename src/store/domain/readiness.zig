//! The Host's ready set: which Sessions have dispatch work, kept from the Sessions each commit touched instead of
//! scanning every open agent. One per-Session read decides a Session's readiness; the full form over every
//! Session with open work rebuilds the set when the touched record cannot be trusted.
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

const session_readiness = rsql.Read(.{
    .sql = "SELECT " ++ columnsSql("s.session_ref") ++ " FROM session s WHERE s.session_ref=?1",
    .Args = struct { session: []const u8 },
    .Row = Row,
    .cardinality = .optional,
});

/// Every Session that can have dispatch work: one with an open Turn, a queued input or an unresolved Action.
const open_readiness = rsql.Read(.{
    .sql = "SELECT " ++ columnsSql("s.session_ref") ++ " FROM session s WHERE s.session_ref IN (" ++
        "SELECT session_ref FROM turn WHERE outcome_code IS NULL UNION " ++
        "SELECT session_ref FROM session_admission WHERE turn_id IS NULL UNION " ++
        "SELECT session_ref FROM action_operation WHERE resolution_code IS NULL)",
    .Args = struct {},
    .Row = Row,
    .cardinality = .each,
    .compound = true,
});

/// Sessions owed a stop by a parent and not yet stopped: their work ended in a commit that touched only the parent.
const owed_children = rsql.Read(.{
    .sql = "SELECT child_ref FROM session_stop_owed WHERE settled=0",
    .Args = struct {},
    .Row = struct { child_ref: Bounded(session_id.bytes) },
    .cardinality = .each,
});

pub const failures = .{
    .{ session_readiness, error.TurnReadFailed },
    .{ open_readiness, error.TurnReadFailed },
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

    /// Reads queued with a survey or a commit's tail, applied by `settle` once they ran.
    const Reading = struct {
        pending: enum { none, sessions, everything } = .none,
        sessions: [scope_room]change_ring.Id = undefined,
        rows: [scope_room]session_readiness.Result = undefined,
        len: usize = 0,
        through: u64 = 0,
        filling: Filling = undefined,
    };

    pub const scope_room = 256;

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
        ready.reading.pending = .none;
    }

    /// Room for the Sessions a scoped read gathers; `queue` reads them where they are.
    pub fn room(ready: *Ready) []change_ring.Id {
        return &ready.reading.sessions;
    }

    /// Queues one read per Session in `scope`, which lies in `room()`; `through` is the newest recorded generation it covers.
    pub fn queue(ready: *Ready, reader: anytype, scope: []const change_ring.Id, through: u64) void {
        std.debug.assert(scope.len <= scope_room and (scope.len == 0 or scope.ptr == &ready.reading.sessions));
        ready.reading.pending = .sessions;
        ready.reading.len = scope.len;
        ready.reading.through = through;
        for (ready.reading.sessions[0..scope.len], ready.reading.rows[0..scope.len]) |*id, *row| reader.read(session_readiness, .{ .session = id }, row);
    }

    /// Queues a read of every Session with open work into an emptied set; `through` is the newest recorded generation it covers.
    pub fn queueRebuild(ready: *Ready, reader: anytype, served: *const provider_route.Served, through: u64) void {
        ready.set.clear();
        ready.through = null;
        ready.reading.pending = .everything;
        ready.reading.through = through;
        ready.reading.filling = .{ .set = &ready.set, .served = served };
        reader.readEach(open_readiness, .{}, std.math.maxInt(u64), &ready.reading.filling);
    }

    /// Applies what the queued reads found, once they ran and any commit they rode with landed. A Session that has
    /// no row any more leaves the set.
    pub fn settle(ready: *Ready, served: *const provider_route.Served) void {
        const reading = &ready.reading;
        defer reading.pending = .none;
        switch (reading.pending) {
            .none => {},
            .sessions => {
                for (reading.sessions[0..reading.len], reading.rows[0..reading.len]) |id, *row| {
                    const readiness: ?ready_set.Readiness = if (row.*) |*found| readinessOf(found, served) else null;
                    ready.set.apply(allocator, id, readiness) catch return ready.distrust();
                }
                ready.through = reading.through;
            },
            .everything => {
                if (reading.filling.failed) return;
                ready.through = reading.through;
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

/// Test oracle: a set rebuilt from the Store this round answers what the full survey statements answered, and the
/// set kept from touched Sessions equals it, except that a Session owed a stop by its parent may keep work the
/// parent's commit ended without touching it; admission drops that entry.
pub const Oracle = if (@import("builtin").is_test) struct {
    fresh: ready_set.ReadySet = .empty,
    filling: Ready.Filling = undefined,
    owed: Owed = .{},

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

    pub fn queue(oracle: *Oracle, reader: anytype, served: *const provider_route.Served) void {
        oracle.filling = .{ .set = &oracle.fresh, .served = served };
        reader.readEach(open_readiness, .{}, std.math.maxInt(u64), &oracle.filling);
        reader.readEach(owed_children, .{}, std.math.maxInt(u64), &oracle.owed);
    }

    fn expectKept(oracle: *const Oracle, kept: *const ready_set.ReadySet) !void {
        try std.testing.expect(kept.matches(&oracle.fresh, oracle.owed.ids[0..oracle.owed.len]));
    }

    pub fn deinit(oracle: *Oracle) void {
        oracle.fresh.deinit(Ready.allocator);
    }

    pub fn expect(oracle: *const Oracle, kept: *const ready_set.ReadySet, survey: *const model_admission.DispatchSurvey, gate: connection_pause.Gate, paused: bool, capacity: action_domain.Capacity) !void {
        const fresh = &oracle.fresh;
        try std.testing.expect(!oracle.filling.failed);
        const providers = admitted(gate);
        try expectPick(fresh.pickModel(if (paused) .open_turn_message else .message, providers), if (survey.message) |found| .{ found.session.ref, found.first_admission.get() } else null);
        try std.testing.expectEqual(survey.continuation != null, fresh.pickModel(.continuation, providers) != null);
        if (survey.continuation) |found| try std.testing.expectEqualSlices(u8, &found.session.ref, &fresh.pickModel(.continuation, providers).?.session);
        const ready = survey.actions.selection.ready;
        const picked = fresh.pickAction(openLanes(capacity));
        try std.testing.expectEqual(ready != null, picked != null);
        if (ready) |found| {
            try std.testing.expectEqual(found.action_id.get(), picked.?.key);
            try std.testing.expectEqualSlices(u8, &found.session.ref, &picked.?.session);
            try std.testing.expectEqual(found.arguments_gone, picked.?.gone);
        }
        const declined = survey.actions.selection.declined;
        try std.testing.expectEqual(declined != null, fresh.pickDeclined() != null);
        if (declined) |found| try std.testing.expectEqual(found.action_id.get(), fresh.pickDeclined().?.key);
        try std.testing.expectEqual(survey.retry != null, fresh.retrying());
        if (survey.retry) |found| try std.testing.expectEqual(found.waiting, fresh.retryWaiting());
        try oracle.expectKept(kept);
    }

    /// The survey's answer alone, where its rows are not kept: what each kind's pick says there is work for.
    pub fn expectWork(oracle: *const Oracle, kept: *const ready_set.ReadySet, work: model_admission.DispatchWork, gate: connection_pause.Gate, paused: bool, capacity: action_domain.Capacity) !void {
        const fresh = &oracle.fresh;
        try std.testing.expect(!oracle.filling.failed);
        const providers = admitted(gate);
        try std.testing.expectEqual(work.message, fresh.pickModel(if (paused) .open_turn_message else .message, providers) != null);
        try std.testing.expectEqual(work.tool_continuation, fresh.pickModel(.continuation, providers) != null);
        if (fresh.pickAction(openLanes(capacity))) |ready_call| {
            const core = ready_call.gone or ready_call.lane == .core;
            try std.testing.expectEqual(!core and ready_call.lane == .bash, work.bash);
            try std.testing.expectEqual(!core and (ready_call.lane == .local or ready_call.lane == .mcp), work.mcp);
            if (core) try std.testing.expect(work.core);
        } else try std.testing.expect(!work.bash and !work.mcp);
        if (fresh.pickDeclined() != null) try std.testing.expect(work.core);
        try std.testing.expectEqual(work.retry, fresh.retrying());
        try std.testing.expectEqual(work.retry_waiting, fresh.retrying() and fresh.retryWaiting());
        try oracle.expectKept(kept);
    }

    fn expectPick(pick: ?ready_set.Pick, expected: ?struct { change_ring.Id, u64 }) !void {
        try std.testing.expectEqual(expected != null, pick != null);
        const want = expected orelse return;
        try std.testing.expectEqualSlices(u8, &want[0], &pick.?.session);
        try std.testing.expectEqual(want[1], pick.?.key);
    }
} else struct {};
