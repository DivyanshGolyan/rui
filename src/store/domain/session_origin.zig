const rsql = @import("../rsql.zig");

pub fn pathForReference(comptime reference: []const u8) []const u8 {
    return "coalesce((SELECT origin.workspace FROM session_origin origin WHERE origin.birth_id=(SELECT original.birth_id FROM session original WHERE original.session_ref=" ++ reference ++ ")),'')";
}

pub const insert = rsql.Write(.{
    .sql = "INSERT INTO session_origin(birth_id,created_seq,workspace,workspace_digest,workspace_key) VALUES(?1,?2,?3,?4,?5)",
    .Args = struct { birth_id: u64, created_seq: u64, workspace: []const u8, digest: [32]u8, workspace_key: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});
