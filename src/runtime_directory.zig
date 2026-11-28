const std = @import("std");

const runtime_prefix = "/tmp/rui-";
const max_uid_bytes = "4294967295".len;
pub const max_runtime_directory_bytes = runtime_prefix.len + max_uid_bytes;

pub fn runtimeDirectory(buffer: []u8) ![]const u8 {
    return runtimeDirectoryForUid(buffer, @intCast(std.c.geteuid()));
}

fn runtimeDirectoryForUid(buffer: []u8, uid: u32) ![]const u8 {
    return std.fmt.bufPrint(buffer, "{s}{d}", .{ runtime_prefix, uid });
}

test "the runtime directory holds the largest uid within its bound" {
    var runtime_buffer: [max_runtime_directory_bytes]u8 = undefined;
    try std.testing.expectEqual(
        @as(usize, max_runtime_directory_bytes),
        (try runtimeDirectoryForUid(&runtime_buffer, std.math.maxInt(u32))).len,
    );
}
