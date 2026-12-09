const std = @import("std");
const clipboard_limit = @import("TerminalText.zig").clipboard_limit;
const Copy = @import("slash_commands.zig").Copy;

pub const Range = struct { start: u64, length: u64 };

pub const Copied = union(enum) { no_answer, no_code, too_large, clipboard: Range, saved };

pub fn beforeRead(copy: Copy, bytes: u64) ?Copied {
    return switch (copy) {
        .answer => if (bytes > clipboard_limit) .too_large else null,
        .code, .file => null,
    };
}

pub fn clipboard(range: ?Range) Copied {
    const chosen = range orelse return .no_code;
    return if (chosen.length > clipboard_limit) .too_large else .{ .clipboard = chosen };
}

test "only a whole answer past the clipboard limit is refused before its bytes are read" {
    const Case = struct { copy: Copy, bytes: u64, want: ?Copied };
    const cases = [_]Case{
        .{ .copy = .answer, .bytes = 0, .want = null },
        .{ .copy = .answer, .bytes = clipboard_limit, .want = null },
        .{ .copy = .answer, .bytes = clipboard_limit + 1, .want = .too_large },
        .{ .copy = .code, .bytes = 0, .want = null },
        .{ .copy = .code, .bytes = clipboard_limit + 1, .want = null },
        .{ .copy = .file, .bytes = 0, .want = null },
        .{ .copy = .file, .bytes = clipboard_limit + 1, .want = null },
    };
    for (cases, 0..) |case, row| {
        errdefer std.debug.print("row {d}\n", .{row});
        try std.testing.expectEqual(case.want, beforeRead(case.copy, case.bytes));
    }
}

test "a read range goes to the clipboard when it fits, is too large past the limit, and no range means no code block" {
    const Case = struct { range: ?Range, want: Copied };
    const cases = [_]Case{
        .{ .range = null, .want = .no_code },
        .{ .range = .{ .start = 0, .length = 0 }, .want = .{ .clipboard = .{ .start = 0, .length = 0 } } },
        .{ .range = .{ .start = 12, .length = clipboard_limit }, .want = .{ .clipboard = .{ .start = 12, .length = clipboard_limit } } },
        .{ .range = .{ .start = 12, .length = clipboard_limit + 1 }, .want = .too_large },
        .{ .range = .{ .start = 0, .length = clipboard_limit + 1 }, .want = .too_large },
    };
    for (cases, 0..) |case, row| {
        errdefer std.debug.print("row {d}\n", .{row});
        try std.testing.expectEqual(case.want, clipboard(case.range));
    }
}
