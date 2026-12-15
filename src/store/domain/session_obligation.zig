const std = @import("std");
const Bounded = @import("../../bounded.zig").Bounded;
const obligation_rule = @import("../../obligation_rule.zig");
const session_id = @import("../../session_id.zig");
const rsql = @import("../rsql.zig");
const session_inbox = @import("session_inbox.zig");
const change_ring = @import("../../change_ring.zig");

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
        "LEFT JOIN action_operation a ON f.kind='approval' AND a.action_id=f.source_id " ++
        "LEFT JOIN model_call op ON op.operation_id=a.parent_operation_id " ++
        "JOIN turn t ON t.turn_id=CASE WHEN f.kind='ending' THEN f.source_id ELSE op.turn_id END " ++
        "JOIN admission m ON m.admission_id=t.first_admission_id " ++
        "WHERE f.target_ref=" ++ session ++ " AND f.position IS NULL AND f.applied_at=0 AND f.kind IN ('approval','ending') AND " ++ session_inbox.present("f.source_ref") ++ ")";
}

fn owedMessageSql(comptime session: []const u8) []const u8 {
    return "(SELECT min(m.admitted_at) FROM session_inbox f @index(session_inbox_open) " ++
        "JOIN turn t ON t.turn_id=f.source_id JOIN admission m ON m.admission_id=t.first_admission_id " ++
        "WHERE f.applied_at=0 AND f.kind='ending' AND f.target_ref=" ++ session ++ " AND f.message_delivered=0 AND " ++ session_inbox.present("f.source_ref") ++ ")";
}

const inputs = [_]rsql.Input{
    .{ .table = "admission" },
    .{ .table = "command" },
    .{ .table = "session_inbox" },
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
pub const max_heads = rsql.HeadsRead.capacity;
const Keys = rsql.RowList(struct { session: change_ring.Id });

const facts = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT " ++ rsql.session_head_columns ++ ",s.parent_ref,s.obligation_since AS saved," ++
        openTurnSql("s.session_ref") ++ " AS open_turn," ++
        queuedInputSql("s.session_ref") ++ " AS queued_input," ++
        publicationSql("s.session_ref") ++ " AS publication," ++
        owedMessageSql("s.session_ref") ++ " AS owed_message," ++
        firstChildSql("s.session_ref", "") ++ " AS child " ++
        "FROM @rows(?1) k JOIN session s ON s.session_ref=k.session JOIN session_state s_state ON s_state.session_ref=s.session_ref",
    .Args = Keys,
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

pub const set_level = rsql.Write(.{
    .sql = "UPDATE session SET obligation_since=r.since FROM @rows(?1) r WHERE session.session_ref=r.session",
    .Args = rsql.RowList(struct { session: change_ring.Id, since: ?u64 }),
    .expect = .{ .counted = .{ .otherwise = error.CorruptStore } },
});

const Level = struct {
    places: [max_heads]obligation_rule.Ref = undefined,
    rows: [max_heads]?FactsRow = @splat(null),
    count: u8 = 0,

    fn add(level: *Level, place: obligation_rule.Ref) void {
        for (level.places[0..level.count]) |*held| if (std.mem.eql(u8, held, &place)) return;
        level.places[level.count] = place;
        level.count += 1;
    }

    fn keys(level: *const Level) Keys.Buffer {
        std.debug.assert(level.count > 0);
        var out: Keys.Buffer = .{};
        for (level.places[0..level.count]) |place| out.add(.{ .session = place });
        return out;
    }

    fn parentOf(level: *const Level, place: obligation_rule.Ref) ?obligation_rule.Ref {
        for (level.places[0..level.count], level.rows[0..level.count]) |*held, *row| {
            if (!std.mem.eql(u8, held, &place)) continue;
            const found = row.* orelse return null;
            return refOf(found.parent_ref);
        }
        return null;
    }

    pub fn visit(level: *Level, row: *const FactsRow) bool {
        for (level.places[0..level.count], level.rows[0..level.count]) |*place, *into| {
            if (std.mem.eql(u8, place, &row.session.ref)) into.* = row.*;
        }
        return true;
    }
};

pub fn reconcile(a: anytype, changed: []const rsql.SessionHead, moved: *set_level.Args.Buffer) !void {
    std.debug.assert(changed.len > 0 and changed.len <= max_heads);
    var chains: [max_heads]obligation_rule.Chain = undefined;
    for (chains[0..changed.len], changed) |*chain, *head| chain.* = .start(head.ref);
    while (true) {
        var level: Level = .{};
        for (chains[0..changed.len]) |*chain| level.add(chain.at orelse continue);
        if (level.count == 0) return;
        var keys = level.keys();
        a.readEach(facts, keys.args(), level.count, &level);
        try a.stepQueued();
        moved.* = .{};
        for (level.rows[0..level.count]) |*row| {
            const found = if (row.*) |*each| each else continue;
            a.obligationTouch(found.session);
            const decided = obligation_rule.since(.{
                .open_turn = rsql.Positive.optional(found.open_turn),
                .queued_input = rsql.Positive.optional(found.queued_input),
                .publication = rsql.Positive.optional(found.publication),
                .owed_message = rsql.Positive.optional(found.owed_message),
                .child = rsql.Positive.optional(found.child),
            });
            if (obligation_rule.differs(decided, rsql.Positive.optional(found.saved)))
                moved.add(.{ .session = found.session.ref, .since = decided });
        }
        if (moved.count != 0) a.writeCount(set_level, moved.args(), moved.count);
        for (chains[0..changed.len]) |*chain| {
            const at = chain.at orelse continue;
            chain.up(level.parentOf(at)) catch return error.CorruptStore;
        }
    }
}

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
    const Args = struct { one: Ref, two: Ref, three: Ref, four: Ref };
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
    keys: Keys.Buffer = .{},
    count: u8 = 0,

    pub fn queue(oracle: *@This(), reader: anytype, sessions: []const obligation_rule.Ref) void {
        oracle.* = .{ .count = @intCast(sessions.len) };
        @memcpy(oracle.held[0..sessions.len], sessions);
        var level: Level = .{};
        for (sessions) |*session| level.add(session.*);
        var args: Args = undefined;
        inline for (.{ "one", "two", "three", "four" }, 0..) |field, index| {
            @field(args, field) = .{ .bytes = level.places[@min(index, level.count - 1)], .len = session_id.bytes };
        }
        oracle.keys = level.keys();
        reader.readEach(Oracle.projection, args, std.math.maxInt(u64), oracle);
        reader.readEach(facts, oracle.keys.args(), level.count, oracle);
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

test "one level's facts read names every Session of the level by key and asks each table for one row" {
    const rendered = facts.sql;
    try std.testing.expect(std.mem.startsWith(u8, rendered, "SELECT " ++ rsql.session_head_columns ++ ",s.parent_ref,s.obligation_since AS saved,"));
    try std.testing.expect(std.mem.endsWith(u8, rendered, "JOIN session s ON s.session_ref=k.session JOIN session_state s_state ON s_state.session_ref=s.session_ref"));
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
