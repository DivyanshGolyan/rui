const std = @import("std");

/// The exhausted-retry hold: a retry that finds the test gate present holds
/// it, and a release check after that releases it once the gate is gone.
pub const RetryRecovery = enum {
    initial,
    held,
    released,

    pub const Gate = enum { present, absent };
    pub const Event = union(enum) { retried: Gate, released_check: Gate };

    pub fn next(self: RetryRecovery, event: Event) RetryRecovery {
        return switch (self) {
            .initial => switch (event) {
                .retried => |gate| if (gate == .present) .held else .initial,
                .released_check => .initial,
            },
            .held => switch (event) {
                .retried => .held,
                .released_check => |gate| if (gate == .present) .held else .released,
            },
            .released => .released,
        };
    }
};

test "an exhausted-retry hold takes only the allowed transitions" {
    const Retry = RetryRecovery;
    const froms = [_]Retry{ .initial, .held, .released };
    const events = [_]Retry.Event{
        .{ .retried = .present },
        .{ .retried = .absent },
        .{ .released_check = .present },
        .{ .released_check = .absent },
    };
    const expected = [_][events.len]Retry{
        .{ .held, .initial, .initial, .initial },
        .{ .held, .held, .held, .released },
        .{ .released, .released, .released, .released },
    };
    for (froms, expected) |from, row| {
        for (events, row) |event, to| {
            try std.testing.expectEqual(to, from.next(event));
        }
    }
}
