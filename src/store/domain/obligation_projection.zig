const session_link = @import("session_link.zig");

pub fn firstChildSql(comptime parent: []const u8, comptime exclusion: []const u8) []const u8 {
    return "(SELECT obligation_since FROM session @index(session_obligation_parent) WHERE parent_ref=" ++ parent ++
        " AND obligation_since IS NOT NULL AND (CASE WHEN obligation_since IS NOT NULL THEN parent_ref END)=" ++ parent ++
        exclusion ++ " ORDER BY obligation_since,session_ref LIMIT 1)";
}

// A gone parent ends the walk as a root does; otherwise the walk never reaches a NULL parent and reads as a cycle.
fn presentParent(comptime column: []const u8) []const u8 {
    return "CASE WHEN " ++ session_link.present(column) ++ " THEN " ++ column ++ " END";
}
pub const path_sql = "WITH RECURSIVE obligation_walk(origin_ref,session_ref,parent_ref) AS (" ++
    "SELECT origin.session_ref,origin.session_ref," ++ presentParent("origin.parent_ref") ++ " FROM session origin WHERE origin.session_ref IN (?1,?2,?3,?4) UNION " ++
    "SELECT p.origin_ref,s.session_ref," ++ presentParent("s.parent_ref") ++ " FROM session s JOIN obligation_walk p ON s.session_ref=p.parent_ref)," ++
    "obligation_path(session_ref,parent_ref) AS (SELECT DISTINCT session_ref,parent_ref FROM obligation_walk) ";
pub const cycle_sql = "EXISTS(SELECT origin_ref FROM obligation_walk GROUP BY origin_ref HAVING sum(CASE WHEN parent_ref IS NULL THEN 1 ELSE 0 END)=0)";
pub const projection_sql = path_sql[0 .. path_sql.len - 1] ++ "," ++
    "obligation_inputs(session_ref,since) AS (" ++
    "SELECT p.session_ref,(SELECT admitted_at FROM session_admission WHERE admission_id=(SELECT t.first_admission_id FROM turn t WHERE t.session_ref=p.session_ref AND t.outcome_code IS NULL AND (CASE WHEN t.outcome_code IS NULL THEN t.session_ref END)=p.session_ref)) FROM obligation_path p UNION ALL " ++
    "SELECT p.session_ref,(SELECT min(m.admitted_at) FROM session_admission m @index(session_admission_session_order) WHERE m.session_ref=p.session_ref AND m.turn_id IS NULL AND m.admission_id>coalesce((SELECT admission_cutoff FROM session_stop WHERE session_ref=p.session_ref ORDER BY admission_cutoff DESC LIMIT 1),0)) FROM obligation_path p),obligation_publications(session_ref,since) AS (" ++
    "SELECT p.session_ref,(SELECT min(m.admitted_at) FROM session_forward f @index(session_forward_feed) LEFT JOIN action_operation a ON f.kind=1 AND a.action_id=f.source_id LEFT JOIN model_operation op ON op.operation_id=a.parent_operation_id JOIN turn t ON t.turn_id=CASE WHEN f.kind=2 THEN f.source_id ELSE op.turn_id END JOIN session_admission m ON m.admission_id=t.first_admission_id WHERE f.target_ref=p.session_ref AND f.position IS NULL AND " ++ session_link.forwardPresent("f") ++ ") FROM obligation_path p UNION ALL " ++
    "SELECT p.session_ref,(SELECT min(m.admitted_at) FROM session_forward f @index(session_forward_owed_message) JOIN turn t ON t.turn_id=f.source_id JOIN session_admission m ON m.admission_id=t.first_admission_id WHERE f.target_ref=p.session_ref AND f.message_delivered=0 AND " ++ session_link.forwardPresent("f") ++ ") FROM obligation_path p)," ++
    "obligation_seeds(session_ref,since) AS (SELECT session_ref,since FROM obligation_inputs UNION ALL SELECT session_ref,since FROM obligation_publications UNION ALL " ++
    "SELECT p.session_ref," ++ firstChildSql("p.session_ref", " AND session_ref NOT IN (SELECT session_ref FROM obligation_path)") ++ " FROM obligation_path p)," ++
    "obligation_owed(session_ref,since) AS (SELECT session_ref,since FROM obligation_seeds WHERE since IS NOT NULL UNION " ++
    "SELECT p.parent_ref,o.since FROM obligation_owed o JOIN obligation_path p ON p.session_ref=o.session_ref WHERE p.parent_ref IS NOT NULL) " ++
    "SELECT s.session_ref,s.obligation_since AS saved_since,CASE WHEN NOT " ++ cycle_sql ++ " THEN (SELECT min(o.since) FROM obligation_owed o WHERE o.session_ref=s.session_ref) ELSE 0 END AS owed_since " ++
    "FROM session s JOIN obligation_path p ON p.session_ref=s.session_ref";
