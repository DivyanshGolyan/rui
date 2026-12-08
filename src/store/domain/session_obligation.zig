//! The `obligation_since` each Session's row states: the time its tree owes work from, reconciled for the Sessions a
//! commit changed and for every Session above them. `obligation_rule` decides it; the facts it decides from are plain
//! reads of one Session's own rows by key, four Sessions at a time, so no statement walks a tree.
//!
//! The walk reads one level of parents at a time and saves the level's answers before reading the level above, so a
//! parent's read of its children already states their new answer and no value travels between levels. A cycle in the
//! parent column, which no spawn makes, ends the walk as corruption instead of turning forever.
//!
//! `Oracle` keeps the recursive statement this replaced: it derives the same answer in one statement and the Store
//! suite checks the two against each other on both engines.
const std = @import("std");
const Bounded = @import("../../bounded.zig").Bounded;
const change_ring = @import("../../change_ring.zig");
const obligation_rule = @import("../../obligation_rule.zig");
const session_id = @import("../../session_id.zig");
const rsql = @import("../rsql.zig");
const session_link = @import("session_link.zig");

pub const read = rsql.Read(.{
    .sql = "SELECT (SELECT obligation_since FROM session WHERE session_ref=?1) AS owed_since," ++ backgroundSql("?1") ++ " AS background",
    .Args = struct { session: []const u8 },
    .Row = struct { owed_since: ?rsql.Positive, background: bool },
    .cardinality = .each,
});

/// A Session's own unresolved background Action is not owed work: the Session has settled and
/// the Action's final value arrives later as ordinary input. It only keeps a stop worth offering.
pub fn backgroundSql(comptime session: []const u8) []const u8 {
    return "EXISTS(SELECT 1 FROM action_operation action @index(action_operation_acceptance) WHERE action.session_ref=" ++ session ++
        " AND action.acceptance_position IS NULL AND action.background_position IS NOT NULL AND action.resolution_code IS NULL)";
}

pub fn firstChildSql(comptime parent: []const u8, comptime exclusion: []const u8) []const u8 {
    return "(SELECT obligation_since FROM session @index(session_obligation_parent) WHERE parent_ref=" ++ parent ++
        " AND obligation_since IS NOT NULL AND (CASE WHEN obligation_since IS NOT NULL THEN parent_ref END)=" ++ parent ++
        exclusion ++ " ORDER BY obligation_since,session_ref LIMIT 1)";
}

/// The admitted time of the Session's open Turn's first input. The generated-column conjunct keeps the one-open-Turn
/// index on MySQL, where the index is partial.
fn openTurnSql(comptime session: []const u8) []const u8 {
    return "(SELECT admitted_at FROM admission WHERE admission_id=(SELECT t.first_admission_id FROM turn t WHERE t.session_ref=" ++ session ++
        " AND t.outcome_code IS NULL AND (CASE WHEN t.outcome_code IS NULL THEN t.session_ref END)=" ++ session ++ "))";
}

/// The admitted time of the Session's earliest input that no Turn took and no stop's cutoff covers.
fn queuedInputSql(comptime session: []const u8) []const u8 {
    return "(SELECT min(m.admitted_at) FROM admission m @index(admission_session_order) WHERE m.session_ref=" ++ session ++
        " AND m.turn_id IS NULL AND m.admission_id>coalesce((SELECT admission_cutoff FROM command WHERE session_ref=" ++ session ++
        " ORDER BY admission_cutoff DESC LIMIT 1),0))";
}

/// The admitted time behind the Session's earliest publication it has not taken: the first input of the Turn the
/// publication's Action or ending belongs to.
fn publicationSql(comptime session: []const u8) []const u8 {
    return "(SELECT min(m.admitted_at) FROM session_forward f @index(session_forward_feed) " ++
        "LEFT JOIN action_operation a ON f.kind=1 AND a.action_id=f.source_id " ++
        "LEFT JOIN model_operation op ON op.operation_id=a.parent_operation_id " ++
        "JOIN turn t ON t.turn_id=CASE WHEN f.kind=2 THEN f.source_id ELSE op.turn_id END " ++
        "JOIN admission m ON m.admission_id=t.first_admission_id " ++
        "WHERE f.target_ref=" ++ session ++ " AND f.position IS NULL AND " ++ session_link.forwardPresent("f") ++ ")";
}

/// The admitted time behind the earliest Message a child still owes the Session.
fn owedMessageSql(comptime session: []const u8) []const u8 {
    return "(SELECT min(m.admitted_at) FROM session_forward f @index(session_forward_owed_message) " ++
        "JOIN turn t ON t.turn_id=f.source_id JOIN admission m ON m.admission_id=t.first_admission_id " ++
        "WHERE f.target_ref=" ++ session ++ " AND f.message_delivered=0 AND " ++ session_link.forwardPresent("f") ++ ")";
}

const Ref = Bounded(session_id.bytes);
const Args = struct { one: Ref, two: Ref, three: Ref, four: Ref };
const in_level = " IN (?1,?2,?3,?4)";

comptime {
    // One commit changes at most this many Sessions, so a level binds four keys and the rule walks four chains.
    std.debug.assert(obligation_rule.max_chains == change_ring.Touched.max);
}

/// One level's Sessions, by key: each one's head, its parent, the answer its row states, and the facts the rule
/// decides the new answer from. An unused place repeats the last Session.
const facts = rsql.Read(.{
    .sql = "SELECT " ++ rsql.session_head_columns ++ ",s.parent_ref,s.obligation_since AS saved," ++
        openTurnSql("s.session_ref") ++ " AS open_turn," ++
        queuedInputSql("s.session_ref") ++ " AS queued_input," ++
        publicationSql("s.session_ref") ++ " AS publication," ++
        owedMessageSql("s.session_ref") ++ " AS owed_message," ++
        firstChildSql("s.session_ref", "") ++ " AS child " ++
        "FROM session s WHERE s.session_ref" ++ in_level,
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

const set_since = rsql.Write(.{
    .sql = "UPDATE session SET obligation_since=?2 WHERE session_ref=@session(?1)",
    .Args = struct { session: rsql.SessionHead, since: ?u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

/// The Sessions of one level and what their read found.
const Level = struct {
    places: [obligation_rule.max_chains]obligation_rule.Ref = undefined,
    rows: [obligation_rule.max_chains]?FactsRow = @splat(null),
    count: u8 = 0,

    fn add(level: *Level, place: obligation_rule.Ref) void {
        for (level.places[0..level.count]) |*held| if (std.mem.eql(u8, held, &place)) return;
        level.places[level.count] = place;
        level.count += 1;
    }

    fn args(level: *const Level) Args {
        std.debug.assert(level.count > 0);
        var out: Args = undefined;
        inline for (.{ "one", "two", "three", "four" }, 0..) |field, index| {
            @field(out, field) = .{ .bytes = level.places[@min(index, level.count - 1)], .len = session_id.bytes };
        }
        return out;
    }

    /// The parent of the Session `place` names; null when it is a root, when its parent's row is gone, or when its
    /// own row is gone. A gone parent ends a chain as a root does, so no walk reads a cycle where a row is missing.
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

/// Saves what every Session at or above the ones `changed` names owes work from, and records each of them as changed
/// so the Host's readers see the new answer.
pub fn reconcile(a: anytype, changed: []const rsql.SessionHead) !void {
    std.debug.assert(changed.len > 0 and changed.len <= obligation_rule.max_chains);
    var chains: [obligation_rule.max_chains]obligation_rule.Chain = undefined;
    for (chains[0..changed.len], changed) |*chain, *head| chain.* = .start(head.ref);
    while (true) {
        var level: Level = .{};
        for (chains[0..changed.len]) |*chain| level.add(chain.at orelse continue);
        if (level.count == 0) return;
        a.readEach(facts, level.args(), level.count, &level);
        try a.stepQueued();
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
                a.write(set_since, .{ .session = found.session, .since = decided });
        }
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

// A gone parent ends the walk as a root does; otherwise the walk never reaches a NULL parent and reads as a cycle.
fn presentParent(comptime column: []const u8) []const u8 {
    return "CASE WHEN " ++ session_link.present(column) ++ " THEN " ++ column ++ " END";
}

/// Test oracle: the recursive statement the plain reads replaced. It walks every Session at or above the ones it is
/// given and derives, in SQL, the answer each of their rows should state, so a test can check the rule against it.
pub const Oracle = if (@import("builtin").is_test) struct {
    const path_sql = "WITH RECURSIVE obligation_walk(origin_ref,session_ref,parent_ref) AS (" ++
        "SELECT origin.session_ref,origin.session_ref," ++ presentParent("origin.parent_ref") ++ " FROM session origin WHERE origin.session_ref IN (?1,?2,?3,?4) UNION " ++
        "SELECT p.origin_ref,s.session_ref," ++ presentParent("s.parent_ref") ++ " FROM session s JOIN obligation_walk p ON s.session_ref=p.parent_ref)," ++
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

    /// What one Session's row states and what the recursive statement derives for it.
    pub const Answers = struct { saved: ?u64, derived: ?u64 };

    held: [obligation_rule.max_chains]obligation_rule.Ref = undefined,
    saved: [obligation_rule.max_chains]?u64 = @splat(null),
    derived: [obligation_rule.max_chains]?u64 = @splat(null),
    count: u8 = 0,

    /// Queues the recursive statement over `sessions`, and a read of what their rows state.
    pub fn queue(oracle: *@This(), reader: anytype, sessions: []const obligation_rule.Ref) void {
        oracle.* = .{ .count = @intCast(sessions.len) };
        @memcpy(oracle.held[0..sessions.len], sessions);
        var level: Level = .{};
        for (sessions) |*session| level.add(session.*);
        const args = level.args();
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
    try std.testing.expect(std.mem.startsWith(u8, rendered, "SELECT s.session_ref,s.workspace_key,s.next_position,s.parent_ref,s.obligation_since AS saved,"));
    try std.testing.expect(std.mem.endsWith(u8, rendered, "FROM session s WHERE s.session_ref IN (?1,?2,?3,?4)"));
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
