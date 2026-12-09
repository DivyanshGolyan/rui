const std = @import("std");

pub const Interruption = enum {
    focus_lost,
    pointer_left,
};

pub const Held = enum {
    document_copy,
    feed_copy,
    feed_quote,
};

pub fn cancels(interruption: Interruption, held: Held) bool {
    return switch (interruption) {
        .focus_lost => true,
        .pointer_left => held == .document_copy,
    };
}

test "SUI-201 focus loss ends every selection and pointer leave preserves feed selections" {
    const expected = [_]struct { Interruption, Held, bool }{
        .{ .focus_lost, .document_copy, true },
        .{ .focus_lost, .feed_copy, true },
        .{ .focus_lost, .feed_quote, true },
        .{ .pointer_left, .document_copy, true },
        .{ .pointer_left, .feed_copy, false },
        .{ .pointer_left, .feed_quote, false },
    };
    try std.testing.expectEqual(std.enums.values(Interruption).len * std.enums.values(Held).len, expected.len);
    for (expected) |row| try std.testing.expectEqual(row[2], cancels(row[0], row[1]));
}
