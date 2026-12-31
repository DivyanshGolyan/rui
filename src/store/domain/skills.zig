const content = @import("content.zig");
const rsql = @import("../rsql.zig");

pub fn instructionConsistentSql(comptime e: []const u8) []const u8 {
    return "(" ++ e ++ ".entry_kind=2 AND " ++ e ++ ".turn_id IS NULL AND " ++
        e ++ ".source_revision IS NULL AND " ++ e ++ ".source_admission_id IS NULL AND " ++
        e ++ ".source_operation_id IS NULL AND " ++ e ++ ".catalog_content_id IS NOT NULL AND " ++
        content.Field.notPrivate(e ++ ".catalog_content_id") ++ " AND " ++ content.Field.notPrivate(e ++ ".content_id") ++ ")";
}

pub fn sourcesConsistentSql(comptime session: []const u8, comptime scope: []const u8) []const u8 {
    return "NOT EXISTS(SELECT 1 FROM conversation_entry catalog_entry WHERE catalog_entry.session_ref=" ++ session ++
        " AND catalog_entry.catalog_content_id IS NOT NULL AND (" ++ scope ++ ") AND NOT " ++ instructionConsistentSql("catalog_entry") ++ ")";
}

const insert_instruction = rsql.Write(.{
    .sql = "INSERT INTO conversation_entry(session_ref,entry_ordinal,session_position,entry_kind,turn_id,catalog_content_id,content_id,recorded_at) " ++
        "VALUES(@session(?1),?2,?3,2,NULL,?4,?5,@now)",
    .Args = struct { session: rsql.SessionHead, ordinal: u64, position: u64, catalog_content_id: u64, content_id: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

pub const Entry = struct {
    catalog_content_id: u64,
    content_id: u64,
    text: @import("../../history_totals.zig").Sized,

    pub fn insert(entry: *const Entry, a: anytype, session: rsql.SessionHead, entry_ordinal: u64) !void {
        const positions = try a.positions(session);
        const position = try positions.take(1);
        positions.added(.{ .entry = entry.text });
        a.write(insert_instruction, .{ .session = session, .ordinal = entry_ordinal, .position = position, .catalog_content_id = entry.catalog_content_id, .content_id = entry.content_id });
    }
};
