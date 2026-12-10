const std = @import("std");
const content_value = @import("content_value.zig");

pub const max_catalog_bytes = 64 * 1024 * 1024;

pub const Head = struct {
    session_found: bool,
    catalog: ?Captured,

    pub const Captured = struct { source_consistent: bool, available: content_value.Available };
};

pub fn catalogLength(head: Head) error{ SessionNotFound, CorruptStore }!?u64 {
    if (!head.session_found) return error.SessionNotFound;
    const captured = head.catalog orelse return null;
    if (!captured.source_consistent) return error.CorruptStore;
    const text = switch (captured.available) {
        .value => |value| value.identity(),
        .unavailable => return null,
    };
    if (text.length > max_catalog_bytes) return error.CorruptStore;
    return text.length;
}

test "a Session's newest catalog reads its public text up to the catalog limit, reads empty when none is public, and refuses a missing Session or an inconsistent source" {
    const digest: [32]u8 = @splat(3);
    const text = struct {
        fn of(length: u64) content_value.Available {
            return .{ .value = .{ .text = .{ .length = length, .digest = digest } } };
        }
    }.of;
    const parts: content_value.Available = .{ .value = .{ .parts = .{ .identity = .{ .length = 12, .digest = digest }, .owner = .{ .message = 1 } } } };
    const Row = struct { head: Head, want: error{ SessionNotFound, CorruptStore }!?u64 };
    const rows = [_]Row{
        .{ .head = .{ .session_found = false, .catalog = null }, .want = error.SessionNotFound },
        .{ .head = .{ .session_found = false, .catalog = .{ .source_consistent = false, .available = text(5) } }, .want = error.SessionNotFound },
        .{ .head = .{ .session_found = true, .catalog = null }, .want = null },
        .{ .head = .{ .session_found = true, .catalog = .{ .source_consistent = false, .available = text(5) } }, .want = error.CorruptStore },
        .{ .head = .{ .session_found = true, .catalog = .{ .source_consistent = false, .available = .unavailable } }, .want = error.CorruptStore },
        .{ .head = .{ .session_found = true, .catalog = .{ .source_consistent = true, .available = .unavailable } }, .want = null },
        .{ .head = .{ .session_found = true, .catalog = .{ .source_consistent = true, .available = text(0) } }, .want = 0 },
        .{ .head = .{ .session_found = true, .catalog = .{ .source_consistent = true, .available = text(5) } }, .want = 5 },
        .{ .head = .{ .session_found = true, .catalog = .{ .source_consistent = true, .available = parts } }, .want = 12 },
        .{ .head = .{ .session_found = true, .catalog = .{ .source_consistent = true, .available = text(max_catalog_bytes) } }, .want = max_catalog_bytes },
        .{ .head = .{ .session_found = true, .catalog = .{ .source_consistent = true, .available = text(max_catalog_bytes + 1) } }, .want = error.CorruptStore },
    };
    for (rows) |row| {
        if (row.want) |want| {
            try std.testing.expectEqual(want, try catalogLength(row.head));
        } else |err| {
            try std.testing.expectError(err, catalogLength(row.head));
        }
    }
}
