//! Which message in a chat feed shows its time and copy mark, and when a copy's confirmation ends.
//! A pure machine: the feed decodes clicks into events, runs the copy effect and draws the state.
const std = @import("std");

/// How long the copy mark reads as done after a copy.
pub const copied_ms: u64 = 1500;

/// The reveal machine over one feed's message keys.
pub fn Reveal(comptime Key: type) type {
    return struct {
        pub const State = union(enum) {
            hidden,
            shown: Key,
            /// The message's text went to the clipboard; its mark reads as done until `until_ms`.
            copied: struct { key: Key, until_ms: u64 },

            /// The message whose time and copy mark show, if any.
            pub fn revealed(state: State) ?Key {
                return switch (state) {
                    .hidden => null,
                    .shown => |key| key,
                    .copied => |copied| copied.key,
                };
            }

            /// Whether the copy mark reads as done.
            pub fn done(state: State) bool {
                return state == .copied;
            }
        };

        pub const Event = union(enum) {
            /// A plain click on a message.
            message: Key,
            /// A click on the copy mark drawn for this message.
            copy: Key,
            /// A plain click anywhere else in the feed.
            elsewhere,
            tick,
        };

        pub const Effect = union(enum) {
            none,
            /// Put this message's text on the clipboard.
            copy: Key,
        };

        pub const Step = struct { state: State, effect: Effect = .none };

        pub fn update(state: State, event: Event, now_ms: u64) Step {
            return switch (event) {
                .message => |key| .{ .state = if (same(state.revealed(), key)) .hidden else .{ .shown = key } },
                // A mark is drawn only for the revealed message, so a copy for any other is stale and does nothing.
                .copy => |key| if (same(state.revealed(), key))
                    .{ .state = .{ .copied = .{ .key = key, .until_ms = now_ms +| copied_ms } }, .effect = .{ .copy = key } }
                else
                    .{ .state = state },
                .elsewhere => .{ .state = .hidden },
                .tick => .{ .state = switch (state) {
                    .copied => |copied| if (now_ms >= copied.until_ms) .{ .shown = copied.key } else state,
                    .hidden, .shown => state,
                } },
            };
        }

        /// The next instant `update(.tick)` must run, or null when nothing is timed.
        pub fn deadline(state: State) ?u64 {
            return switch (state) {
                .copied => |copied| copied.until_ms,
                .hidden, .shown => null,
            };
        }

        fn same(revealed: ?Key, key: Key) bool {
            return if (revealed) |held| std.meta.eql(held, key) else false;
        }
    };
}

const Test = Reveal(u64);

test "message reveal clicks show, move and hide the reveal over every state" {
    const a: u64 = 1;
    const b: u64 = 2;
    const states = [_]Test.State{ .hidden, .{ .shown = a }, .{ .copied = .{ .key = a, .until_ms = 2500 } } };
    for (states) |state| {
        // A click on a message reveals it, unless it is the one revealed, which hides.
        const own = Test.update(state, .{ .message = a }, 1000);
        try std.testing.expectEqual(if (state == .hidden) Test.State{ .shown = a } else .hidden, own.state);
        try std.testing.expectEqual(Test.Effect.none, own.effect);
        // A click on another message moves the reveal to it, and a copy confirmation does not follow.
        const other = Test.update(state, .{ .message = b }, 1000);
        try std.testing.expectEqual(Test.State{ .shown = b }, other.state);
        try std.testing.expectEqual(@as(?u64, null), Test.deadline(other.state));
        // A click anywhere else hides.
        const away = Test.update(state, .elsewhere, 1000);
        try std.testing.expectEqual(Test.State.hidden, away.state);
        try std.testing.expectEqual(Test.Effect.none, away.effect);
    }
}

test "message reveal copy emits one effect for the revealed message and times its confirmation" {
    const a: u64 = 1;
    const b: u64 = 2;
    for ([_]Test.State{ .{ .shown = a }, .{ .copied = .{ .key = a, .until_ms = 1200 } } }) |state| {
        const copied = Test.update(state, .{ .copy = a }, 1000);
        try std.testing.expectEqual(Test.Effect{ .copy = a }, copied.effect);
        try std.testing.expect(copied.state.done());
        try std.testing.expectEqual(@as(?u64, 1000 + copied_ms), Test.deadline(copied.state));
        // A copy for a message that is not revealed is stale: nothing changes and nothing is copied.
        const stale = Test.update(state, .{ .copy = b }, 1000);
        try std.testing.expectEqual(state, stale.state);
        try std.testing.expectEqual(Test.Effect.none, stale.effect);
    }
    const hidden = Test.update(.hidden, .{ .copy = a }, 1000);
    try std.testing.expectEqual(Test.State.hidden, hidden.state);
    try std.testing.expectEqual(Test.Effect.none, hidden.effect);
}

test "message reveal confirmation ends exactly at its deadline and untimed states ignore ticks" {
    const a: u64 = 1;
    const copied = Test.update(.{ .shown = a }, .{ .copy = a }, 1000).state;
    const due = Test.deadline(copied).?;
    for ([_]u64{ 0, 1000, due - 1 }) |now| {
        const early = Test.update(copied, .tick, now);
        try std.testing.expectEqual(copied, early.state);
        try std.testing.expectEqual(Test.Effect.none, early.effect);
    }
    for ([_]u64{ due, due + 1, std.math.maxInt(u64) }) |now| {
        const late = Test.update(copied, .tick, now);
        try std.testing.expectEqual(Test.State{ .shown = a }, late.state);
        try std.testing.expectEqual(@as(?u64, null), Test.deadline(late.state));
    }
    for ([_]Test.State{ .hidden, .{ .shown = a } }) |state| {
        try std.testing.expectEqual(state, Test.update(state, .tick, std.math.maxInt(u64)).state);
        try std.testing.expectEqual(@as(?u64, null), Test.deadline(state));
    }
    // The deadline saturates instead of wrapping near the clock's end.
    const end = Test.update(.{ .shown = a }, .{ .copy = a }, std.math.maxInt(u64) - 1).state;
    try std.testing.expectEqual(@as(?u64, std.math.maxInt(u64)), Test.deadline(end));
}
