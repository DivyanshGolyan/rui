const action_domain = @import("action.zig");
const rules = @import("../rules/rule.zig");
const rsql = @import("../rsql.zig");

pub fn archive(r: anytype, head: rsql.SessionHead, seq: u64) void {
    r.write(mark_archived, .{ .session = head, .seq = seq });
}

pub fn restore(r: anytype, head: rsql.SessionHead) void {
    r.write(mark_live, .{ .session = head });
}

pub fn stateSql(comptime alias: []const u8) []const u8 {
    return comptime "CASE WHEN " ++ alias ++ ".archive_seq IS NULL THEN 'active' " ++
        "WHEN EXISTS(SELECT 1 FROM core_command ac JOIN session_stop astop ON astop.command_key=ac.command_key " ++
        "LEFT JOIN turn aturn ON aturn.turn_id=astop.selected_turn_id " ++
        "WHERE ac.command_seq=" ++ alias ++ ".archive_seq AND " ++ rules.render(rules.of("NOT {completed}", .{ .completed = action_domain.stopCompleted("astop", "aturn", rules.of("NULL", .{})) })) ++ ") THEN 'archiving' " ++
        "ELSE 'archived' END";
}

pub fn archivedSql(comptime alias: []const u8) []const u8 {
    return comptime alias ++ ".archive_seq IS NOT NULL AND (" ++ stateSql(alias) ++ ")='archived'";
}

pub fn filterSql(comptime alias: []const u8, comptime parameter: []const u8) []const u8 {
    return comptime " AND (" ++ parameter ++ "='all' OR (" ++ archivedSql(alias) ++ ")=(" ++ parameter ++ "='archived'))";
}

pub const turn_candidates_sql = "SELECT t.session_ref FROM turn t @index(turn_outcome_unpositioned) WHERE @in_index(t, turn_outcome_unpositioned)";
pub const unaccepted_action_candidates_sql = "SELECT a.session_ref FROM action_operation a @index(action_operation_unaccepted) WHERE @in_index(a, action_operation_unaccepted)";

const mark_archived = rsql.Write(.{
    .sql = "UPDATE session SET archive_seq=?2 WHERE session_ref=@session(?1)",
    .Args = struct { session: rsql.SessionHead, seq: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

const mark_live = rsql.Write(.{
    .sql = "UPDATE session SET archive_seq=NULL WHERE session_ref=@session(?1) AND archive_seq IS NOT NULL",
    .Args = struct { session: rsql.SessionHead },
    .expect = .{ .at_most = 1 },
});
