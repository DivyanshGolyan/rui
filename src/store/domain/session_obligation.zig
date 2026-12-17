const std = @import("std");
const Bounded = @import("../../bounded.zig").Bounded;
const change_ring = @import("../../change_ring.zig");
const obligation_rule = @import("../../obligation_rule.zig");
const session_id = @import("../../session_id.zig");
const rsql = @import("../rsql.zig");
const session_inbox = @import("session_inbox.zig");

pub const read = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT (SELECT obligation_since FROM session WHERE session_ref=?1) AS owed_since," ++ backgroundSql("?1") ++ " AS background",
    .Args = struct { session: []const u8 },
    .Row = struct { owed_since: ?rsql.Positive, background: bool },
    .cardinality = .each,
});

pub fn backgroundSql(comptime session: []const u8) []const u8 {
    return "EXISTS(SELECT 1 FROM action_operation action @index(action_operation_acceptance) WHERE action.session_ref=" ++ session ++
        " AND action.acceptance_position IS NULL AND action.background_position IS NOT NULL AND action.resolution_code IS NULL)";
}

pub fn firstChildSql(comptime parent: []const u8, comptime exclusion: []const u8) []const u8 {
    return "(SELECT obligation_since FROM session @index(session_obligation_parent) WHERE parent_ref=" ++ parent ++
        " AND obligation_since IS NOT NULL" ++ exclusion ++ " ORDER BY obligation_since,session_ref LIMIT 1)";
}

fn openTurnSql(comptime session: []const u8) []const u8 {
    return "(SELECT admitted_at FROM admission WHERE admission_id=(SELECT t.first_admission_id FROM turn t @index(turn_open) WHERE t.outcome_at=0 AND t.session_ref=" ++ session ++ "))";
}

fn queuedInputSql(comptime session: []const u8) []const u8 {
    return "(SELECT min(m.admitted_at) FROM admission m @index(admission_session_order) WHERE m.session_ref=" ++ session ++
        " AND m.turn_id IS NULL AND m.admission_id>coalesce((SELECT admission_cutoff FROM command WHERE session_ref=" ++ session ++
        " ORDER BY admission_cutoff DESC LIMIT 1),0))";
}

fn publicationSql(comptime session: []const u8) []const u8 {
    return "(SELECT min(m.admitted_at) FROM session_inbox f @index(session_inbox_feed) " ++
        "JOIN action_operation a ON a.action_id=f.source_id " ++
        "JOIN model_call op ON op.operation_id=a.parent_operation_id " ++
        "JOIN turn t ON t.turn_id=op.turn_id " ++
        "JOIN admission m ON m.admission_id=t.first_admission_id " ++
        "WHERE f.target_ref=" ++ session ++ " AND f.position IS NULL AND f.applied_at=0 AND f.kind='approval' AND " ++ session_inbox.present("f.source_ref") ++ ")";
}

fn owedMessageSql(comptime session: []const u8) []const u8 {
    return "(SELECT min(m.admitted_at) FROM session_outbox f @index(session_outbox_target) " ++
        "JOIN turn t ON t.turn_id=f.cause_position AND t.session_ref=f.origin_ref JOIN admission m ON m.admission_id=t.first_admission_id " ++
        "JOIN session child ON child.session_ref=f.origin_ref AND child.created_seq=f.origin_seq " ++
        "JOIN session_state h ON h.session_ref=child.session_ref " ++
        "WHERE f.target_ref=" ++ session ++ " AND f.answer IS NULL AND f.kind IN ('ending','input') AND t.outcome_code IS NOT NULL " ++
        "AND NOT " ++ @import("turn.zig").TurnOutcome.confirmsParentSql("t") ++ " " ++
        "AND NOT EXISTS(SELECT 1 FROM session_inbox received @index(session_inbox_source) WHERE received.target_ref=f.target_ref AND received.kind='ending' AND received.source_id=f.cause_position AND received.message_delivered=1))";
}

const inputs = [_]rsql.Input{
    .{ .table = "admission" },
    .{ .table = "command" },
    .{ .table = "session_inbox" },
    .{ .table = "session_outbox" },
    .{ .table = "turn", .columns = &.{ "session_ref", "first_admission_id", "outcome_code" } },
    .{ .table = "session", .columns = &.{ "parent_ref", "obligation_since" } },
};

pub fn moves(comptime sql: []const u8) bool {
    return comptime rsql.writesInput(sql, &inputs);
}

test "only writes to what an obligation reads move it" {
    const cases = [_]struct { sql: []const u8, moves: bool }{
        .{ .sql = "INSERT INTO admission(admission_id,session_ref) VALUES(?1,@session(?2))", .moves = true },
        .{ .sql = "UPDATE admission SET turn_id=?1 WHERE session_ref=@session(?2)", .moves = true },
        .{ .sql = "UPDATE session_inbox SET applied_at=1 WHERE target_ref=?1 AND applied_at=0", .moves = true },
        .{ .sql = "INSERT INTO command(command_key,session_ref) VALUES(?1,@session(?2))", .moves = true },
        .{ .sql = "INSERT INTO turn(turn_id,session_ref,outcome_code) VALUES(?1,@session(?2),NULL)", .moves = true },
        .{ .sql = "UPDATE turn SET outcome_code=?2 WHERE turn_id=?1", .moves = true },
        .{ .sql = "UPDATE turn SET input_cutoff=?2,operation_id=?3 WHERE turn_id=?1 AND outcome_code IS NULL", .moves = false },
        .{ .sql = "UPDATE session SET obligation_since=?2 WHERE session_ref=@session(?1)", .moves = true },
        .{ .sql = "UPDATE session SET label=?2 WHERE session_ref=@session(?1)", .moves = false },
        .{ .sql = "INSERT INTO model_call(operation_id,session_ref) VALUES(?1,@session(?2))", .moves = false },
        .{ .sql = "DELETE FROM model_call WHERE operation_id=?1", .moves = true },
        .{ .sql = "WITH x AS (SELECT 1) INSERT INTO turn(turn_id) SELECT 1 FROM x", .moves = true },
    };
    inline for (cases) |case| try std.testing.expectEqual(case.moves, comptime moves(case.sql));
}

const Ref = Bounded(session_id.bytes);
const Args = struct { one: Ref, two: Ref, three: Ref, four: Ref };
const in_level = " IN (?1,?2,?3,?4)";

comptime {
    std.debug.assert(obligation_rule.max_chains == @typeInfo(Args).@"struct".field_names.len);
}

const local_columns = ",s.parent_ref,s.obligation_since AS saved," ++
    openTurnSql("s.session_ref") ++ " AS open_turn," ++
    queuedInputSql("s.session_ref") ++ " AS queued_input,";

const fact_columns = local_columns ++
    publicationSql("s.session_ref") ++ " AS publication," ++
    owedMessageSql("s.session_ref") ++ " AS owed_message," ++
    firstChildSql("s.session_ref", "") ++ " AS child ";

const facts = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT " ++ rsql.session_head_columns ++ fact_columns ++
        "FROM session s JOIN session_state s_state ON s_state.session_ref=s.session_ref WHERE s.session_ref" ++ in_level,
    .Args = Args,
    .Row = FactsRow,
    .cardinality = .each,
});

const FactsRow = struct {
    session: rsql.SessionHead,
    parent_ref: ?Ref,
    saved: ?rsql.Positive,
    open_turn: ?rsql.Positive,
    queued_input: ?rsql.Positive,
    publication: ?rsql.Positive,
    owed_message: ?rsql.Positive,
    child: ?rsql.Positive,
};

pub const set_since = rsql.Write(.{
    .sql = "UPDATE session SET obligation_since=?2 WHERE session_ref=@session(?1)",
    .Args = struct { session: rsql.SessionHead, since: ?u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

fn LevelFor(comptime Row: type, comptime width: usize) type {
    return struct {
        places: [width]obligation_rule.Ref = undefined,
        rows: [width]?Row = @splat(null),
        count: u8 = 0,

        fn add(level: *@This(), place: obligation_rule.Ref) void {
            for (level.places[0..level.count]) |*held| if (std.mem.eql(u8, held, &place)) return;
            level.places[level.count] = place;
            level.count += 1;
        }

        fn parentOf(level: *const @This(), place: obligation_rule.Ref) ?obligation_rule.Ref {
            for (level.places[0..level.count], level.rows[0..level.count]) |*held, *row| {
                if (!std.mem.eql(u8, held, &place)) continue;
                const found = row.* orelse return null;
                return refOf(found.parent_ref);
            }
            return null;
        }

        pub fn visit(level: *@This(), row: *const Row) bool {
            const key = if (Row == FactsRow) &row.session.ref else row.session_ref.slice();
            for (level.places[0..level.count], level.rows[0..level.count]) |*place, *into| {
                if (std.mem.eql(u8, place, key)) into.* = row.*;
            }
            return true;
        }

        fn gather(chains: []const obligation_rule.Chain) @This() {
            var level: @This() = .{};
            for (chains) |*chain| level.add(chain.at orelse continue);
            return level;
        }

        fn advance(level: *const @This(), chains: []obligation_rule.Chain) !void {
            for (chains) |*chain| {
                const at = chain.at orelse continue;
                chain.up(level.parentOf(at)) catch return error.CorruptStore;
            }
        }
    };
}

const Level = LevelFor(FactsRow, obligation_rule.max_chains);

fn scalarArgs(level: *const Level) Args {
    std.debug.assert(level.count > 0);
    var out: Args = undefined;
    inline for (.{ "one", "two", "three", "four" }, 0..) |field, index| {
        @field(out, field) = .{ .bytes = level.places[@min(index, level.count - 1)], .len = session_id.bytes };
    }
    return out;
}

pub fn reconcile(a: anytype, changed: []const rsql.SessionHead) !void {
    std.debug.assert(changed.len > 0 and changed.len <= obligation_rule.max_chains);
    var chains: [obligation_rule.max_chains]obligation_rule.Chain = undefined;
    for (chains[0..changed.len], changed) |*chain, *head| chain.* = .start(head.ref);
    while (true) {
        var level = Level.gather(chains[0..changed.len]);
        if (level.count == 0) return;
        a.readEach(facts, scalarArgs(&level), level.count, &level);
        try a.stepQueued();
        for (level.rows[0..level.count]) |*row| {
            const found = if (row.*) |*each| each else continue;
            a.obligationTouch(found.session);
            const update = decide(found) orelse continue;
            a.write(set_since, .{ .session = found.session, .since = update.since });
        }
        try level.advance(chains[0..changed.len]);
    }
}

const Update = struct { since: ?u64 };

fn decide(found: anytype) ?Update {
    const decided = obligation_rule.since(.{
        .open_turn = rsql.Positive.optional(found.open_turn),
        .queued_input = rsql.Positive.optional(found.queued_input),
        .publication = rsql.Positive.optional(found.publication),
        .owed_message = rsql.Positive.optional(found.owed_message),
        .child = rsql.Positive.optional(found.child),
    });
    if (obligation_rule.differs(decided, rsql.Positive.optional(found.saved)))
        return .{ .since = decided };
    return null;
}

pub const ReconcileSet = struct {
    pub const Read = rsql.Read(.{
        .loop_debt = true,
        .sql = "SELECT k.id,s.session_ref,s.workspace_key" ++ fact_columns ++
            "FROM @rows(?1) k JOIN session s ON s.session_ref=k.session",
        .Args = rsql.RowList(struct { id: u64, session: change_ring.Id }),
        .Row = struct {
            id: u64,
            session_ref: Ref,
            workspace_key: rsql.Positive,
            parent_ref: ?Ref,
            saved: ?rsql.Positive,
            open_turn: ?rsql.Positive,
            queued_input: ?rsql.Positive,
            publication: ?rsql.Positive,
            owed_message: ?rsql.Positive,
            child: ?rsql.Positive,
        },
        .cardinality = .each,
    });

    const edge_facts = rsql.Read(.{
        .sql = "SELECT k.id,s.session_ref,s.workspace_key" ++ local_columns ++ "NULL AS publication,NULL AS owed_message," ++
            "(SELECT c.since FROM session_child c @index(session_child_since) WHERE c.sender_ref=s.session_ref AND c.sender_seq=s.created_seq " ++
            "AND c.retired=0 AND c.since IS NOT NULL ORDER BY c.since LIMIT 1) AS child " ++
            "FROM @rows(?1) k JOIN session s ON s.session_ref=k.session",
        .Args = Read.Args,
        .Row = Read.Row,
        .cardinality = .each,
    });

    const SetLevel = LevelFor(Read.Row, Read.Args.max);

    pub fn run(writer: anytype, keys: []const change_ring.Id, comptime Write: type) !void {
        if (keys.len == 0) return;
        var storage: [Read.Args.max]obligation_rule.Chain = undefined;
        const chains = storage[0..keys.len];
        for (chains, keys) |*chain, key| chain.* = .start(key);
        while (true) {
            var level = SetLevel.gather(chains);
            if (level.count == 0) return;
            try reconcileLevel(Read, writer, &level, Write);
            try level.advance(chains);
        }
    }

    pub fn fromEdges(writer: anytype, keys: []const change_ring.Id, comptime Write: type) !void {
        if (keys.len == 0) return;
        var level: SetLevel = .{};
        for (keys) |key| level.add(key);
        try reconcileLevel(edge_facts, writer, &level, Write);
    }

    fn reconcileLevel(comptime Source: type, writer: anytype, level: *SetLevel, comptime Write: type) !void {
        var batch: Read.Args.Buffer = .{};
        for (level.places[0..level.count], 0..) |place, i| batch.add(.{ .id = i, .session = place });
        writer.readEach(Source, batch.args(), batch.count, level);
        try writer.stepQueued();

        var changes: Write.Args.Buffer = .{};
        for (level.rows[0..level.count], level.places[0..level.count], 0..) |*row, *place, i| {
            const found = if (row.*) |*each| each else continue;
            if (found.id != i) return error.CorruptStore;
            writer.store.touchedSessions().touch(place, found.workspace_key.get());
            const update = decide(found) orelse continue;
            changes.add(.{ .session = place.*, .since = update.since });
        }
        if (changes.count != 0) {
            writer.writeCount(Write, changes.args(), changes.count);
            try writer.stepQueued();
        }
    }
};

fn refOf(value: ?Ref) ?obligation_rule.Ref {
    const held = value orelse return null;
    const bytes = held.slice();
    if (bytes.len != session_id.bytes) return null;
    return bytes[0..session_id.bytes].*;
}

fn parentUnlessGone(comptime column: []const u8) []const u8 {
    return "CASE WHEN " ++ session_inbox.present(column) ++ " THEN " ++ column ++ " END";
}

pub const Oracle = if (@import("builtin").is_test) struct {
    const path_sql = "WITH RECURSIVE obligation_walk(origin_ref,session_ref,parent_ref) AS (" ++
        "SELECT origin.session_ref,origin.session_ref," ++ parentUnlessGone("origin.parent_ref") ++ " FROM session origin WHERE origin.session_ref IN (?1,?2,?3,?4) UNION " ++
        "SELECT p.origin_ref,s.session_ref," ++ parentUnlessGone("s.parent_ref") ++ " FROM session s JOIN obligation_walk p ON s.session_ref=p.parent_ref)," ++
        "obligation_path(session_ref,parent_ref) AS (SELECT DISTINCT session_ref,parent_ref FROM obligation_walk) ";
    const projection_sql = path_sql[0 .. path_sql.len - 1] ++ "," ++
        "obligation_inputs(session_ref,since) AS (" ++
        "SELECT p.session_ref," ++ openTurnSql("p.session_ref") ++ " FROM obligation_path p UNION ALL " ++
        "SELECT p.session_ref," ++ queuedInputSql("p.session_ref") ++ " FROM obligation_path p),obligation_publications(session_ref,since) AS (" ++
        "SELECT p.session_ref," ++ publicationSql("p.session_ref") ++ " FROM obligation_path p UNION ALL " ++
        "SELECT p.session_ref," ++ owedMessageSql("p.session_ref") ++ " FROM obligation_path p)," ++
        "obligation_seeds(session_ref,since) AS (SELECT session_ref,since FROM obligation_inputs UNION ALL SELECT session_ref,since FROM obligation_publications UNION ALL " ++
        "SELECT p.session_ref," ++ firstChildSql("p.session_ref", " AND session_ref NOT IN (SELECT session_ref FROM obligation_path)") ++ " FROM obligation_path p)," ++
        "obligation_owed(session_ref,since) AS (SELECT session_ref,since FROM obligation_seeds WHERE since IS NOT NULL UNION " ++
        "SELECT p.parent_ref,o.since FROM obligation_owed o JOIN obligation_path p ON p.session_ref=o.session_ref WHERE p.parent_ref IS NOT NULL) " ++
        "SELECT s.session_ref,CASE WHEN NOT EXISTS(SELECT origin_ref FROM obligation_walk GROUP BY origin_ref HAVING sum(CASE WHEN parent_ref IS NULL THEN 1 ELSE 0 END)=0) THEN (SELECT min(o.since) FROM obligation_owed o WHERE o.session_ref=s.session_ref) ELSE 0 END AS owed_since " ++
        "FROM session s JOIN obligation_path p ON p.session_ref=s.session_ref";

    pub const projection = rsql.Read(.{
        .sql = projection_sql,
        .Args = Args,
        .Row = struct { session_ref: Ref, owed_since: ?rsql.Positive },
        .cardinality = .each,
        .compound = true,
    });

    pub const Answers = struct { saved: ?u64, derived: ?u64 };

    held: [obligation_rule.max_chains]obligation_rule.Ref = undefined,
    saved: [obligation_rule.max_chains]?u64 = @splat(null),
    derived: [obligation_rule.max_chains]?u64 = @splat(null),
    count: u8 = 0,

    pub fn queue(oracle: *@This(), reader: anytype, sessions: []const obligation_rule.Ref) void {
        oracle.* = .{ .count = @intCast(sessions.len) };
        @memcpy(oracle.held[0..sessions.len], sessions);
        var level: Level = .{};
        for (sessions) |*session| level.add(session.*);
        const args = scalarArgs(&level);
        reader.readEach(Oracle.projection, args, std.math.maxInt(u64), oracle);
        reader.readEach(facts, args, level.count, oracle);
    }

    pub fn answers(oracle: *const @This(), at: usize) Answers {
        return .{ .saved = oracle.saved[at], .derived = oracle.derived[at] };
    }

    pub fn visit(oracle: *@This(), row: anytype) bool {
        switch (@TypeOf(row.*)) {
            Oracle.projection.Row => for (oracle.held[0..oracle.count], oracle.derived[0..oracle.count]) |*held, *into| {
                if (std.mem.eql(u8, held, row.session_ref.slice())) into.* = rsql.Positive.optional(row.owed_since);
            },
            FactsRow => for (oracle.held[0..oracle.count], oracle.saved[0..oracle.count]) |*held, *into| {
                if (std.mem.eql(u8, held, &row.session.ref)) into.* = rsql.Positive.optional(row.saved);
            },
            else => @compileError("the obligation oracle reads no " ++ @typeName(@TypeOf(row.*))),
        }
        return true;
    }
} else struct {};

test "one level's facts read names four Sessions by key and asks each table for one row" {
    const rendered = facts.sql;
    try std.testing.expect(std.mem.startsWith(u8, rendered, "SELECT " ++ rsql.session_head_columns ++ ",s.parent_ref,s.obligation_since AS saved,"));
    try std.testing.expect(std.mem.endsWith(u8, rendered, "FROM session s JOIN session_state s_state ON s_state.session_ref=s.session_ref WHERE s.session_ref IN (?1,?2,?3,?4)"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, rendered, "RECURSIVE"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, rendered, "GROUP BY"));
    try std.testing.expectEqual(@as(usize, 1), set_since.session_fields.len);
}

test "the oracle walks the tree in one recursive statement and answers one row per Session" {
    const rendered = Oracle.projection.sql;
    try std.testing.expect(std.mem.startsWith(u8, rendered, "WITH RECURSIVE obligation_walk("));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, rendered, "WITH RECURSIVE obligation_walk("));
    try std.testing.expect(std.mem.endsWith(u8, rendered, "FROM session s JOIN obligation_path p ON p.session_ref=s.session_ref"));
    try std.testing.expectEqual(@as(usize, 2), @typeInfo(Oracle.projection.Row).@"struct".field_types.len);
}
