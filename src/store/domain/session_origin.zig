const std = @import("std");
const rsql = @import("../rsql.zig");
const workspace_path = @import("../../workspace_path.zig");

pub fn validate(workspace: []const u8, saved: [32]u8, key: u64, sequence: u64) error{CorruptStore}!void {
    if (key == 0 or key > sequence or workspace.len == 0 or !workspace_path.validOrigin(workspace)) return error.CorruptStore;
    if (!std.mem.eql(u8, &saved, &@import("../Store.zig").workspaceDigest(workspace))) return error.CorruptStore;
}

pub fn pathForBirth(comptime birth: []const u8) []const u8 {
    return "coalesce((SELECT origin.workspace FROM session_origin origin WHERE origin.birth_id=" ++ birth ++ "),'')";
}

pub fn pathForReference(comptime reference: []const u8) []const u8 {
    return pathForBirth("(SELECT original.birth_id FROM session original WHERE original.session_ref=" ++ reference ++ ")");
}

const first_key = "CASE WHEN initial.workspace_key=initial.created_seq AND (published.birth_id IS NULL OR published.birth_id=initial.birth_id) THEN initial.workspace_key END";

fn firstOriginSql(comptime digest: []const u8, comptime workspace: []const u8) []const u8 {
    return " FROM session_origin initial @index(session_workspace_list) LEFT JOIN session published ON published.created_seq=initial.created_seq " ++
        "WHERE initial.workspace_digest=" ++ digest ++ " AND initial.workspace=" ++ workspace ++ " ORDER BY initial.created_seq LIMIT 1";
}

pub fn checkedKeySql(comptime origin: []const u8, comptime sequence: []const u8) []const u8 {
    return "CASE WHEN " ++ origin ++ ".created_seq=" ++ sequence ++ " AND " ++ origin ++ ".workspace_key=(SELECT " ++
        first_key ++ firstOriginSql(origin ++ ".workspace_digest", origin ++ ".workspace") ++ ") THEN " ++ origin ++ ".workspace_key END";
}

pub const workspace_key = rsql.Read(.{
    .sql = "SELECT " ++ first_key ++ " AS workspace_key" ++ firstOriginSql("?1", "?2"),
    .Args = struct { digest: [32]u8, workspace: []const u8 },
    .Row = struct { workspace_key: ?rsql.Positive },
    .cardinality = .optional,
});

pub const refresh_key = rsql.Read(.{
    .sql = "SELECT " ++ first_key ++ " AS workspace_key,published.birth_id IS NOT NULL AS published" ++ firstOriginSql("?1", "?2"),
    .Args = workspace_key.Args,
    .Row = struct { workspace_key: ?rsql.Positive, published: bool },
    .cardinality = .each,
});

pub const insert = rsql.Write(.{
    .sql = "INSERT INTO session_origin(birth_id,created_seq,workspace,workspace_digest,workspace_key) VALUES(?1,?2,?3,?4,?5)",
    .Args = struct { birth_id: u64, created_seq: u64, workspace: []const u8, digest: [32]u8, workspace_key: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

pub const existing = rsql.Read(.{
    .sql = "SELECT o.workspace_digest,o.workspace," ++ checkedKeySql("o", "s.created_seq") ++ " AS workspace_key FROM session s JOIN session_origin o ON o.birth_id=s.birth_id WHERE s.session_ref=?1",
    .Args = struct { session: []const u8 },
    .Row = @import("creation.zig").Origin,
    .cardinality = .optional,
});
