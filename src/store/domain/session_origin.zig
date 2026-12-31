const std = @import("std");
const rsql = @import("../rsql.zig");

pub fn digest(workspace: []const u8) [32]u8 {
    var result: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(workspace, &result, .{});
    return result;
}

pub fn validate(workspace: []const u8, saved: [32]u8, key: u64, sequence: u64) error{CorruptStore}!void {
    if (key == 0 or key > sequence or workspace.len == 0 or !std.mem.eql(u8, &saved, &digest(workspace))) return error.CorruptStore;
}

pub const insert = rsql.Write(.{
    .sql = "INSERT INTO session_origin(birth_id,workspace,workspace_digest,workspace_key) VALUES(?1,?2,?3,?4)",
    .Args = struct { birth_id: u64, workspace: []const u8, digest: [32]u8, workspace_key: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});
