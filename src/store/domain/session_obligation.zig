const std = @import("std");
const Bounded = @import("../../bounded.zig").Bounded;
const session_id = @import("../../session_id.zig");
const rsql = @import("../rsql.zig");

pub const read = rsql.Read(.{
    .sql = "SELECT (SELECT obligation_since FROM session WHERE session_ref=?1) AS owed_since",
    .Args = struct { session: []const u8 },
    .Row = struct { owed_since: ?rsql.Positive },
    .cardinality = .each,
});

pub fn firstChildSql(comptime parent: []const u8, comptime exclusion: []const u8) []const u8 {
    return "(SELECT obligation_since FROM session @index(session_obligation_parent) WHERE parent_ref=" ++ parent ++
        " AND obligation_since IS NOT NULL AND (CASE WHEN obligation_since IS NOT NULL THEN parent_ref END)=" ++ parent ++
        exclusion ++ " ORDER BY obligation_since,session_ref LIMIT 1)";
}

const path_sql = "WITH RECURSIVE obligation_walk(origin_ref,session_ref,parent_ref) AS (" ++
    "SELECT session_ref,session_ref,parent_ref FROM session WHERE session_ref IN (?1,?2,?3,?4) UNION " ++
    "SELECT p.origin_ref,s.session_ref,s.parent_ref FROM session s JOIN obligation_walk p ON s.session_ref=p.parent_ref)," ++
    "obligation_path(session_ref,parent_ref) AS (SELECT DISTINCT session_ref,parent_ref FROM obligation_walk) ";
const no_root = "EXISTS(SELECT origin_ref FROM obligation_walk GROUP BY origin_ref HAVING sum(CASE WHEN parent_ref IS NULL THEN 1 ELSE 0 END)=0)";
const projection_sql = path_sql[0 .. path_sql.len - 1] ++ "," ++
    "obligation_inputs(session_ref,since) AS (" ++
    "SELECT p.session_ref,(SELECT admitted_at FROM message_admission WHERE admission_id=(SELECT t.first_admission_id FROM turn t WHERE t.session_ref=p.session_ref AND t.outcome_code IS NULL AND (CASE WHEN t.outcome_code IS NULL THEN t.session_ref END)=p.session_ref)) FROM obligation_path p UNION ALL " ++
    "SELECT p.session_ref,(SELECT min(m.admitted_at) FROM message_admission m @index(message_admission_session_order) WHERE m.session_ref=p.session_ref AND m.turn_id IS NULL AND m.admission_id>coalesce((SELECT admission_cutoff FROM session_stop WHERE session_ref=p.session_ref ORDER BY admission_cutoff DESC LIMIT 1),0)) FROM obligation_path p UNION ALL " ++
    "SELECT p.session_ref,(SELECT min(origin.admitted_at) FROM action_operation action @index(action_operation_acceptance) JOIN model_operation operation ON operation.operation_id=action.parent_operation_id JOIN turn causal_turn ON causal_turn.turn_id=operation.turn_id JOIN message_admission origin ON origin.admission_id=causal_turn.first_admission_id WHERE action.session_ref=p.session_ref AND action.acceptance_position IS NULL AND action.background_position IS NOT NULL AND action.resolution_code IS NULL) FROM obligation_path p),obligation_publications(session_ref,since) AS (" ++
    "SELECT p.session_ref,(SELECT min(m.admitted_at) FROM session_forward f @index(session_forward_feed) LEFT JOIN action_operation a ON f.kind=1 AND a.action_id=f.source_id LEFT JOIN model_operation op ON op.operation_id=a.parent_operation_id JOIN turn t ON t.turn_id=CASE WHEN f.kind=2 THEN f.source_id ELSE op.turn_id END JOIN message_admission m ON m.admission_id=t.first_admission_id WHERE f.target_ref=p.session_ref AND f.position IS NULL) FROM obligation_path p UNION ALL " ++
    "SELECT p.session_ref,(SELECT min(m.admitted_at) FROM session_forward f @index(session_forward_owed_message) JOIN turn t ON t.turn_id=f.source_id JOIN message_admission m ON m.admission_id=t.first_admission_id WHERE f.target_ref=p.session_ref AND f.message_delivered=0) FROM obligation_path p),obligation_seeds(session_ref,since) AS (SELECT session_ref,since FROM obligation_inputs UNION ALL SELECT session_ref,since FROM obligation_publications UNION ALL " ++
    "SELECT p.session_ref," ++ firstChildSql("p.session_ref", " AND session_ref NOT IN (SELECT session_ref FROM obligation_path)") ++ " FROM obligation_path p)," ++
    "obligation_owed(session_ref,since) AS (SELECT session_ref,since FROM obligation_seeds WHERE since IS NOT NULL UNION " ++
    "SELECT p.parent_ref,o.since FROM obligation_owed o JOIN obligation_path p ON p.session_ref=o.session_ref WHERE p.parent_ref IS NOT NULL) " ++
    "SELECT s.session_ref,s.obligation_since AS saved_since,CASE WHEN " ++ no_root ++ " THEN 0 ELSE (SELECT min(o.since) FROM obligation_owed o WHERE o.session_ref=s.session_ref) END AS owed_since " ++
    "FROM session s JOIN obligation_path p ON p.session_ref=s.session_ref";
const Ref = Bounded(session_id.bytes);
const Args = struct { one: Ref, two: Ref, three: Ref, four: Ref };
const update = rsql.ObligationProjection(.{ .sql = projection_sql, .Args = Args });
const validate_path = rsql.ObligationProjection(.{
    .sql = path_sql ++ "SELECT s.session_ref,s.obligation_since AS saved_since,0 AS owed_since " ++
        "FROM session s JOIN obligation_path p ON p.session_ref=s.session_ref WHERE " ++ no_root,
    .Args = Args,
});
const ancestors = rsql.Read(.{
    .sql = path_sql ++ "SELECT s.session_ref,s.workspace_key,s.next_position FROM session s JOIN obligation_path p ON p.session_ref=s.session_ref",
    .Args = Args,
    .Row = struct { session: rsql.SessionHead },
    .cardinality = .each,
    .compound = true,
});

// Diagnostic classifier for the paired Store benchmark. An unfamiliar write
// shape invalidates the projection. The production version can use rsql's
// checked write metadata for the same decision.
pub fn mayChangeInputs(comptime S: type) bool {
    comptime {
        @setEvalBranchQuota(10_000);
        if (@TypeOf(S.made_from) != rsql.WriteSpec) return false;
        const sql = S.made_from.sql;
        const prefixes = .{ "UPDATE ", "INSERT INTO ", "DELETE FROM " };
        for (prefixes) |prefix| {
            if (!std.mem.startsWith(u8, sql, prefix)) continue;
            const rest = sql[prefix.len..];
            const end = std.mem.indexOfAny(u8, rest, " (\t\n") orelse return true;
            const table = rest[0..end];
            const is_update = std.mem.eql(u8, prefix, "UPDATE ");
            if (is_update and (std.mem.eql(u8, table, "session") or std.mem.eql(u8, table, "model_operation"))) {
                const where = std.mem.findPosLinear(u8, rest, end, " WHERE ") orelse return true;
                const assignments = rest[end..where];
                for (.{ "session_ref", "parent_ref", "obligation_since", "operation_id", "turn_id" }) |column| {
                    if (std.mem.findPosLinear(u8, assignments, 0, column) != null) return true;
                }
                return false;
            }
            for (.{ "session", "model_operation", "session_stop", "turn", "message_admission", "action_operation", "session_forward" }) |source| {
                if (std.mem.eql(u8, table, source)) return true;
            }
            return false;
        }
        return true;
    }
}

pub fn reconcile(a: anytype, changed: []const rsql.SessionHead, refresh: bool) void {
    std.debug.assert(changed.len > 0 and changed.len <= 4);
    var args: Args = undefined;
    inline for (.{ "one", "two", "three", "four" }, 0..) |field, index| {
        @field(args, field) = .{ .bytes = changed[@min(index, changed.len - 1)].ref, .len = session_id.bytes };
    }
    if (refresh) a.write(update, args) else a.write(validate_path, args);
    a.readEach(ancestors, args, std.math.maxInt(u64), a);
}

pub fn hint(a: anytype, row: *const ancestors.Row) bool {
    a.obligationTouch(row.session);
    return true;
}

test "obligation projection renders one grouped MySQL frontier with the original four bindings" {
    const rendered = comptime update.mysql.prepared();
    try std.testing.expect(std.mem.startsWith(u8, rendered, "UPDATE session JOIN (SELECT session_ref,min(saved_since) AS saved_since,min(owed_since) AS owed_since FROM (WITH RECURSIVE obligation_walk("));
    try std.testing.expect(std.mem.endsWith(u8, rendered, "SET session.obligation_since=obligation_new.owed_since WHERE (NOT (obligation_new.owed_since <=> obligation_new.saved_since))"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, rendered, "WITH RECURSIVE obligation_walk("));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, rendered, "GROUP BY session_ref"));
    try std.testing.expectEqualDeep(@as([]const rsql.Slot, &.{ .{ .argument = 0 }, .{ .argument = 1 }, .{ .argument = 2 }, .{ .argument = 3 } }), update.mysql.slots);
    try std.testing.expectEqual(@as(usize, 0), update.session_fields.len);
    try std.testing.expect(update.guarded);
}
