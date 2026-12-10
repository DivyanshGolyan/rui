const std = @import("std");

pub fn keepsOthersOut(mode: u32) bool {
    return mode & 0o077 == 0;
}

test "a private mode has no group or other bits whatever its owner and type bits" {
    const rows = [_]struct { mode: u32, private: bool }{
        .{ .mode = 0o000, .private = true },
        .{ .mode = 0o700, .private = true },
        .{ .mode = 0o600, .private = true },
        .{ .mode = 0o400, .private = true },
        .{ .mode = 0o4700, .private = true },
        .{ .mode = 0o040700, .private = true },
        .{ .mode = 0o100600, .private = true },
        .{ .mode = 0o710, .private = false },
        .{ .mode = 0o701, .private = false },
        .{ .mode = 0o640, .private = false },
        .{ .mode = 0o604, .private = false },
        .{ .mode = 0o620, .private = false },
        .{ .mode = 0o602, .private = false },
        .{ .mode = 0o750, .private = false },
        .{ .mode = 0o755, .private = false },
        .{ .mode = 0o777, .private = false },
        .{ .mode = 0o040755, .private = false },
        .{ .mode = 0o077, .private = false },
    };
    for (rows) |row| {
        errdefer std.debug.print("mode {o}\n", .{row.mode});
        try std.testing.expectEqual(row.private, keepsOthersOut(row.mode));
    }
}
