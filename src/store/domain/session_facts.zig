//! Plain reads of a Session's own rows, by key: the facts the ready set's rule decides from, batched over up to eight
//! Sessions, and the picked Session's queued input that model admission's rule selects from. The ready set
//! (readiness.zig) and model admission (model_admission.zig) both read them, so neither imports the other for them.
const std = @import("std");
const rsql = @import("../rsql.zig");
const change_ring = @import("../../change_ring.zig");
const connection = @import("../../connection.zig");
const connection_pause = @import("../../connection_pause.zig");
const Bounded = @import("../../bounded.zig").Bounded;
const session_id = @import("../../session_id.zig");
const tool_fulfillment = @import("tool_fulfillment.zig");
const readiness_rule = @import("../../readiness_rule.zig");
const admission_rule = @import("../../admission_rule.zig");
const turn_policy = @import("../../turn_policy.zig");
const rules = @import("../rules/rule.zig");
const session_head = @import("../../session_head.zig");

pub const batch = 8;

pub const Ref = Bounded(session_id.bytes);
comptime {
    std.debug.assert(session_id.bytes == change_ring.id_bytes);
}

/// The batch's Sessions, `session1` to `session8`; an unused place repeats the last Session.
pub const Named = blk: {
    var names: [batch][]const u8 = undefined;
    for (&names, 1..) |*name, n| name.* = std.fmt.comptimePrint("session{d}", .{n});
    break :blk @Struct(.auto, null, &names, &@as([batch]type, @splat(Ref)), &@splat(.{}));
};

pub fn named(ids: []const change_ring.Id) Named {
    std.debug.assert(ids.len != 0 and ids.len <= batch);
    var out: Named = undefined;
    inline for (@typeInfo(Named).@"struct".field_names, 0..) |name, index| {
        @field(out, name) = .{ .bytes = ids[@min(index, ids.len - 1)], .len = session_id.bytes };
    }
    return out;
}

/// ` IN (?1,...,?8)`: the batch's Sessions.
pub const in_batch = blk: {
    var list: []const u8 = "";
    for (1..batch + 1) |n| list = list ++ (if (n == 1) "" else ",") ++ std.fmt.comptimePrint("?{d}", .{n});
    break :blk " IN (" ++ list ++ ")";
};

/// Per batch Session, rows joined to its open Turn, as `joins` reaches them.
fn openTurnSql(comptime selected: []const u8, comptime joins: []const u8) []const u8 {
    return "SELECT active.session_ref" ++ selected ++ " FROM turn active " ++ joins ++
        "WHERE active.session_ref" ++ in_batch ++ " AND active.outcome_code IS NULL GROUP BY active.session_ref";
}

/// `stopped`: the highest admission cutoff of the stops of each Session `sessions` (` IN (...)` or `=?1`) names.
pub fn stoppedSql(comptime sessions: []const u8) []const u8 {
    return "stopped AS (SELECT session_ref,max(admission_cutoff) AS cutoff FROM command WHERE session_ref" ++ sessions ++ " GROUP BY session_ref)";
}

/// Input `m` of the Sessions `sessions` names, joined to `stopped`, that no Turn took and no stop covers.
pub fn uncoveredInputSql(comptime sessions: []const u8) []const u8 {
    return "m.session_ref" ++ sessions ++ " AND m.turn_id IS NULL AND (stopped.cutoff IS NULL OR m.admission_id>stopped.cutoff)";
}

/// Each named Session with its open Turn, the Turn's current Operation, and the counts over them the rule needs.
pub const session_facts = rsql.Read(.{
    .sql = "WITH " ++ stoppedSql(in_batch) ++ "," ++
        "queued AS (SELECT m.session_ref,min(m.admission_id) AS admission_id FROM admission m LEFT JOIN stopped ON stopped.session_ref=m.session_ref " ++
        "WHERE " ++ uncoveredInputSql(in_batch) ++ " GROUP BY m.session_ref)," ++
        "owed AS (SELECT child_ref FROM session_link WHERE child_ref" ++ in_batch ++ " AND settled=0 GROUP BY child_ref)," ++
        "selecting AS (" ++ openTurnSql("", "JOIN command source_stop ON source_stop.session_ref=active.session_ref AND source_stop.selected_turn_id=active.turn_id ") ++ ")," ++
        "responded AS (" ++ openTurnSql("", "JOIN model_call response ON response.turn_id=active.turn_id AND response.session_ref=active.session_ref AND response.purpose=0 ") ++ ")," ++
        "proposed AS (" ++ openTurnSql(",count(*) AS proposals,sum(CASE WHEN item.rejection_code IS NULL AND " ++ rules.render(tool_fulfillment.actionPosition("action")) ++ " IS NULL THEN 1 ELSE 0 END) AS unanswered," ++
        "sum(CASE WHEN item.call_ordinal IS NULL OR (item.rejection_code IS NULL AND action.action_id IS NULL) THEN 1 ELSE 0 END) AS unbound", "JOIN model_output_item item ON item.operation_id=active.operation_id AND item.item_ordinal>=0 AND item.session_ref=active.session_ref AND item.item_kind=3 " ++
        "LEFT JOIN action_operation action ON action.parent_operation_id=item.operation_id AND action.session_ref=item.session_ref AND action.call_ordinal=item.call_ordinal ") ++ ")," ++
        "called AS (" ++ openTurnSql(",count(*) AS calls", "JOIN model_output_item tool_call ON tool_call.operation_id=active.operation_id AND tool_call.session_ref=active.session_ref AND tool_call.call_ordinal IS NOT NULL ") ++ ") " ++
        "SELECT s.session_ref,s.provider,s.import_id IS NOT NULL AND s.import_sealed_at IS NULL AS importing,owed.child_ref IS NOT NULL AS owed,queued.admission_id AS queued," ++
        "active.operation_id AS operation,active.turn_id,active.first_admission_id,active.input_cutoff,active.continuation_operation_id IS NOT NULL AND active.continuation_operation_id=active.operation_id AS continues," ++
        "selecting.session_ref IS NOT NULL AS selected,initial.retry_turn_id IS NOT NULL AS retry_start,responded.session_ref IS NOT NULL AS responded," ++
        "current.operation_id IS NOT NULL AND current.session_ref=active.session_ref AS own,current.resolution_code,current.retry_due_at_ms,current.attempt_ordinal," ++
        "coalesce(proposed.proposals,0) AS proposals,coalesce(called.calls,0) AS calls,coalesce(proposed.unanswered,0) AS unanswered,coalesce(proposed.unbound,0) AS unbound " ++
        "FROM session s " ++
        "LEFT JOIN turn active ON active.session_ref=s.session_ref AND active.outcome_code IS NULL " ++
        "LEFT JOIN admission initial ON initial.admission_id=active.first_admission_id AND initial.session_ref=active.session_ref " ++
        "LEFT JOIN model_call current ON current.operation_id=active.operation_id " ++
        "LEFT JOIN owed ON owed.child_ref=s.session_ref LEFT JOIN queued ON queued.session_ref=s.session_ref " ++
        "LEFT JOIN selecting ON selecting.session_ref=s.session_ref LEFT JOIN responded ON responded.session_ref=s.session_ref " ++
        "LEFT JOIN proposed ON proposed.session_ref=s.session_ref LEFT JOIN called ON called.session_ref=s.session_ref " ++
        "WHERE s.session_ref" ++ in_batch,
    .Args = Named,
    .Row = SessionRow,
    .cardinality = .each,
});

pub const session_heads = rsql.Read(.{
    .sql = "WITH " ++ stoppedSql(in_batch) ++ "," ++
        "queued AS (SELECT m.session_ref,min(m.admission_id) AS admission_id FROM admission m LEFT JOIN stopped ON stopped.session_ref=m.session_ref " ++
        "WHERE " ++ uncoveredInputSql(in_batch) ++ " GROUP BY m.session_ref)," ++
        "owed AS (SELECT child_ref FROM session_link WHERE child_ref" ++ in_batch ++ " AND settled=0 GROUP BY child_ref) " ++
        "SELECT s.session_ref,s.provider,s.import_id IS NOT NULL AND s.import_sealed_at IS NULL AS importing,owed.child_ref IS NOT NULL AS owed,queued.admission_id AS queued,s.head " ++
        "FROM session s LEFT JOIN owed ON owed.child_ref=s.session_ref LEFT JOIN queued ON queued.session_ref=s.session_ref WHERE s.session_ref" ++ in_batch,
    .Args = Named,
    .Row = HeadRow,
    .cardinality = .each,
});

pub const HeadRow = struct {
    session_ref: Ref,
    provider: connection.Name,
    importing: bool,
    owed: bool,
    queued: ?rsql.Positive,
    head: ?rsql.Blob(session_head.encoding.max_bytes),

    pub fn stored(row: *const HeadRow) ?session_head.Head {
        const bytes = if (row.head) |*bytes| bytes else return null;
        return session_head.encoding.decode(bytes.slice());
    }

    pub fn session(row: *const HeadRow, head: session_head.Head) readiness_rule.Session {
        return .{
            .provider = null,
            .importing = row.importing,
            .owed = row.owed,
            .queued = key(row.queued),
            .turn = if (head.turn) |turn| turn.facts else null,
        };
    }
};

pub const SessionRow = struct {
    session_ref: Ref,
    provider: connection.Name,
    importing: bool,
    owed: bool,
    queued: ?rsql.Positive,
    /// Null, with the open Turn's key and input range, when the Session has no open Turn.
    operation: ?rsql.Positive,
    turn_id: ?rsql.Positive,
    first_admission_id: ?rsql.Positive,
    input_cutoff: ?rsql.Positive,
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
    unbound: u64,
};

/// The rule's view of one Session from its `session_facts` row, with its provider unplaced.
pub fn sessionOf(row: *const SessionRow) readiness_rule.Session {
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
                .unbound = row.unbound,
            } else null,
        } else null,
    };
}

pub fn headOf(row: *const SessionRow) session_head.Head {
    const turn = sessionOf(row).turn orelse return .idle;
    return .{ .turn = .{
        .id = row.turn_id.?.get(),
        .first_admission = row.first_admission_id.?.get(),
        .input_cutoff = row.input_cutoff.?.get(),
        .facts = turn,
    } };
}

pub const Derived = struct {
    ids: []const change_ring.Id,
    heads: [batch]?session_head.Head = @splat(null),

    pub fn queue(derived: *Derived, reader: anytype, sessions: []const change_ring.Id) void {
        derived.* = .{ .ids = sessions };
        reader.readEach(session_facts, named(sessions), batch, derived);
    }

    pub fn visit(derived: *Derived, row: *const SessionRow) bool {
        for (derived.ids, 0..) |*id, at| if (std.mem.eql(u8, id, row.session_ref.slice())) {
            derived.heads[at] = headOf(row);
        };
        return true;
    }
};

const oracle_facts = rsql.Read(.{
    .sql = "WITH touched_oracle AS (SELECT 1 AS marker)," ++ session_facts.sql["WITH ".len..],
    .Args = Named,
    .Row = SessionRow,
    .cardinality = .each,
});

const stored_heads = rsql.Read(.{
    .sql = "SELECT touched_oracle.session_ref,touched_oracle.head FROM session touched_oracle WHERE touched_oracle.session_ref" ++ in_batch,
    .Args = Named,
    .Row = struct { session_ref: Ref, head: ?rsql.Blob(session_head.encoding.max_bytes) },
    .cardinality = .each,
});

pub const HeadOracle = if (@import("builtin").is_test) struct {
    ids: []const change_ring.Id = &.{},
    derived: [batch]?session_head.Head = @splat(null),
    stored: [batch]?session_head.Head = @splat(null),
    encoded: [batch]bool = @splat(false),

    pub fn check(a: anytype) !void {
        if (comptime !@TypeOf(a.*).keeps_heads) return;
        const touched = &a.store.touched;
        if (a.store.engine.batches() or !a.store.testing_head_oracle or touched.everything or touched.count == 0) return;
        var ids: [change_ring.Touched.max]change_ring.Id = undefined;
        for (touched.entries[0..touched.count], ids[0..touched.count]) |*entry, *id| id.* = entry.session;
        const passes = a.store.testingAccessPasses().*;
        defer a.store.testingAccessPasses().* = passes;
        var oracle: HeadOracle = undefined;
        oracle.queue(a, ids[0..touched.count]);
        try a.stepQueued();
        oracle.compare();
    }

    pub fn queue(oracle: *HeadOracle, reader: anytype, sessions: []const change_ring.Id) void {
        oracle.* = .{ .ids = sessions };
        reader.readEach(oracle_facts, named(sessions), batch, oracle);
        reader.readEach(stored_heads, named(sessions), batch, oracle);
    }

    pub fn visit(oracle: *HeadOracle, row: anytype) bool {
        const at = for (oracle.ids, 0..) |*id, index| {
            if (std.mem.eql(u8, id, row.session_ref.slice())) break index;
        } else return true;
        switch (@TypeOf(row.*)) {
            SessionRow => oracle.derived[at] = headOf(row),
            stored_heads.Row => if (row.head) |*bytes| {
                oracle.encoded[at] = true;
                oracle.stored[at] = session_head.encoding.decode(bytes.slice());
            },
            else => @compileError("the head oracle reads no " ++ @typeName(@TypeOf(row.*))),
        }
        return true;
    }

    fn compare(oracle: *const HeadOracle) void {
        for (oracle.ids, 0..) |*id, at| {
            if (!oracle.encoded[at]) continue;
            const derived = oracle.derived[at] orelse continue;
            if (oracle.stored[at]) |stored| if (std.meta.eql(stored, derived)) continue;
            std.debug.print("session {x}: stored head {any}\nderived head {any}\n", .{ id, oracle.stored[at], derived });
            @panic("a Session's stored head differs from the head its rows derive");
        }
    }
} else struct {};

pub const Picked = struct {
    provider: connection.Name = undefined,
    facts: ?admission_rule.Facts = null,
    damaged: bool = false,

    pub fn queue(picked: *Picked, reader: anytype, session: *const change_ring.Id) void {
        picked.* = .{};
        reader.readEach(session_heads, named(@as(*const [1]change_ring.Id, session)), 1, picked);
    }

    pub fn visit(picked: *Picked, row: *const HeadRow) bool {
        picked.provider = row.provider;
        const head = row.stored() orelse {
            picked.damaged = true;
            return false;
        };
        picked.facts = .{ .importing = row.importing, .owed = row.owed, .turn = if (head.turn) |turn| .{
            .id = turn.id,
            .first_admission = turn.first_admission,
            .input_cutoff = turn.input_cutoff,
            .state = turn.facts,
        } else null };
        return false;
    }
};

/// The picked Session's input that no Turn took and no stop covers, each with its skills.
const picked_queue = rsql.Read(.{
    .sql = "WITH " ++ stoppedSql("=?1") ++ " SELECT m.admission_id,m.retry_turn_id IS NOT NULL AS retry,count(k.admission_id) AS skills " ++
        "FROM admission m @index(admission_session_pending) LEFT JOIN stopped ON stopped.session_ref=m.session_ref " ++
        "LEFT JOIN context_capture k ON k.admission_id=m.admission_id AND k.session_ref=m.session_ref WHERE " ++ uncoveredInputSql("=?1") ++ " GROUP BY m.admission_id,m.retry_turn_id",
    .Args = struct { session: []const u8 },
    .Row = struct { admission_id: rsql.Positive, retry: bool, skills: u64 },
    .cardinality = .each,
});

/// What the plain reads of the picked Session found: its facts as the ready set reads them, and its queued input
/// folded as each row lands.
pub const PickedReads = struct {
    facts: Picked = .{},
    queue: admission_rule.Queue = .{},

    pub fn queueReads(reads: *PickedReads, reader: anytype, session: *const change_ring.Id) void {
        reads.queue = .{};
        reads.facts.queue(reader, session);
        reader.readEach(picked_queue, .{ .session = session }, std.math.maxInt(u64), reads);
    }

    pub fn visit(reads: *PickedReads, row: *const picked_queue.Row) bool {
        reads.queue.add(.{ .admission = row.admission_id.get(), .retry = row.retry, .skills = row.skills });
        return true;
    }

    /// What the admission rule selects for `kind` through `gate`; null when the Session
    /// is gone or takes nothing now.
    pub fn chosen(reads: *const PickedReads, kind: admission_rule.Kind, gate: connection_pause.Gate) error{CorruptStore}!?admission_rule.Selection {
        if (reads.facts.damaged) return error.CorruptStore;
        return admission_rule.select(kind, .{
            .admitted = gate.admits(reads.facts.provider.slice()),
            .facts = reads.facts.facts orelse return null,
            .queue = reads.queue,
        });
    }
};

fn key(value: ?rsql.Positive) ?u64 {
    return if (value) |positive| positive.get() else null;
}
