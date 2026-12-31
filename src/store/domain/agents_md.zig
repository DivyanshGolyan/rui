const change_ring = @import("../../change_ring.zig");
const rsql = @import("../rsql.zig");
const rules = @import("../rules/rule.zig");
const content = @import("content.zig");

fn projectedSql(comptime session: []const u8) []const u8 {
    return "coalesce((SELECT max(e.source_capture_sequence) FROM conversation_entry e WHERE e.session_ref=" ++ session ++ "),0)";
}

fn pendingFilter(comptime session: []const u8) []const u8 {
    return "WHERE c.session_ref=" ++ session ++ " AND c.kind='agents_md' AND c.sequence>" ++ projectedSql(session);
}

pub fn pendingCountSql(comptime session: []const u8) []const u8 {
    return "(SELECT count(*) FROM context_capture c " ++ pendingFilter(session) ++ ")";
}

pub fn pendingBytesSql(comptime session: []const u8) []const u8 {
    return "(SELECT coalesce(sum(body.byte_length),0) FROM context_capture c " ++ content.Field.join("body", "c.content_id") ++ pendingFilter(session) ++ ")";
}

pub fn project(comptime projection_base: []const u8) type {
    return rsql.Write(.{
        .loop_debt = true,
        .sql = "INSERT INTO conversation_entry(session_ref,entry_ordinal,session_position,entry_kind,turn_id,source_capture_sequence,content_id,recorded_at) " ++
            projection_base ++ "coalesce((SELECT e.source_capture_sequence FROM conversation_entry e WHERE e.session_ref=batch.session ORDER BY e.session_ref DESC,e.source_capture_sequence DESC LIMIT 1),0) AS projected FROM @rows(?1) batch) " ++
            "SELECT b.session,b.last_ordinal+row_number() OVER (PARTITION BY b.session ORDER BY c.sequence),b.position_base+row_number() OVER (PARTITION BY b.session ORDER BY c.sequence)-1,5,b.turn_id,c.sequence,c.content_id,@now " ++
            "FROM bases b CROSS JOIN context_capture c ON c.session_ref=b.session AND c.kind='agents_md' AND c.sequence>b.projected ORDER BY c.sequence",
        .Args = rsql.RowList(struct { session: change_ring.Id, turn_id: u64, position_base: u64 }),
        .expect = .{ .counted = .{ .otherwise = error.ProjectionFailed } },
    });
}

pub const entry_consistent_sql = "(e.entry_kind=5 AND t.session_ref=e.session_ref AND EXISTS(SELECT 1 FROM context_capture capture " ++
    "WHERE capture.session_ref=e.session_ref AND capture.sequence=e.source_capture_sequence AND capture.content_id=e.content_id AND " ++
    rules.render(@import("../rules/capture.zig").guidance("capture")) ++ ")) OR ";
