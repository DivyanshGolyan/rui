const std = @import("std");

pub const Range = struct { start: u64, length: u64 };

pub const Copied = union(enum) { no_answer, no_code, clipboard: Range, saved };

pub fn clipboard(range: ?Range) Copied {
    return .{ .clipboard = range orelse return .no_code };
}

test "a read range goes to the clipboard intact and no range means no code block" {
    try std.testing.expectEqual(Copied.no_code, clipboard(null));
    for ([_]u64{ 0, 75_000, 75_001, 1 << 33 }) |length| {
        const range: Range = .{ .start = 12, .length = length };
        try std.testing.expectEqual(Copied{ .clipboard = range }, clipboard(range));
    }
}
