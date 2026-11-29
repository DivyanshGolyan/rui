const std = @import("std");

/// Something that happens to the viewer, not asked for by the person, while a
/// gesture is held. Every surface asks this table, so one interruption has
/// one outcome in the terminal, in a window and on a phone.
pub const Interruption = enum {
    /// The window or terminal lost keyboard focus.
    focus_lost,
    /// The pointer left the surface that holds the gesture.
    pointer_left,
};

/// What a held selection is for, on the surface that holds it.
pub const Held = enum {
    /// A selection in a document view, copied on release.
    document_copy,
    /// A selection in the feed, copied on release.
    feed_copy,
    /// A selection in the feed that only quotes into the draft.
    feed_quote,
};

/// Whether the interruption ends the held selection. A cancelled selection
/// copies and quotes nothing.
pub fn cancels(interruption: Interruption, held: Held) bool {
    return switch (interruption) {
        .focus_lost => true,
        // Root still captures feed drags and releases outside the feed.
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
