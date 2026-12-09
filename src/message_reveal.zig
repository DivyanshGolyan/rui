//! Which message in a chat feed shows its time and copy mark, which part of it the keys are on, and when a copy's
//! confirmation ends.
//! A pure machine: the feed decodes clicks into events, runs the copy effect and draws the state.
const std = @import("std");

/// How long the copy mark reads as done after a copy.
pub const copied_ms: u64 = 1500;
const double_click_ms: u64 = 300;

/// The reveal machine over one feed's message keys, and the parts within an item the keys can stand on.
pub fn Reveal(comptime Key: type, comptime Part: type) type {
    return struct {
        const Mark = union(enum) {
            hidden,
            shown: Key,
            /// The message's text went to the clipboard; its mark reads as done until `until_ms`.
            copied: struct { key: Key, until_ms: u64 },

            /// The message whose time and copy mark show, if any.
            fn revealed(state: Mark) ?Key {
                return switch (state) {
                    .hidden => null,
                    .shown => |key| key,
                    .copied => |copied| copied.key,
                };
            }
        };

        /// Where the feed's keys stand: an item, or one part of it.
        pub const Spot = struct { key: Key, part: ?Part = null };

        pub const State = struct {
            mark: Mark = .hidden,
            /// The part of the revealed item the keys are on; null means the item itself.
            part: ?Part = null,
            previous: ?struct { key: Key, at_ms: u64 } = null,

            pub fn revealed(state: State) ?Key {
                return state.mark.revealed();
            }

            /// Where the keys stand, if on an item.
            pub fn spot(state: State) ?Spot {
                return .{ .key = state.revealed() orelse return null, .part = state.part };
            }

            pub fn done(state: State) bool {
                return state.mark == .copied;
            }

            pub fn interrupt(state: *State) void {
                state.previous = null;
            }
        };

        pub const Event = union(enum) {
            /// A plain click on a message.
            message: struct { key: Key, copyable: bool },
            /// A click on the copy mark drawn for this message.
            copy: Key,
            /// The keys moved onto this item or one of its parts: it shows its time and copy mark, whatever showed before.
            select: Spot,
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
            switch (event) {
                .message => |click| {
                    if (click.copyable) if (state.previous) |previous| {
                        if (same(previous.key, click.key) and now_ms >= previous.at_ms and now_ms - previous.at_ms <= double_click_ms)
                            return copyStep(click.key, now_ms);
                    };
                    return .{ .state = .{
                        .mark = if (same(state.revealed(), click.key)) .hidden else .{ .shown = click.key },
                        .previous = if (click.copyable) .{ .key = click.key, .at_ms = now_ms } else null,
                    } };
                },
                .copy => |key| return if (same(state.revealed(), key)) copyStep(key, now_ms) else .{ .state = .{ .mark = state.mark, .part = state.part } },
                .select => |at| return .{ .state = .{ .mark = if (state.mark == .copied and same(state.revealed(), at.key)) state.mark else .{ .shown = at.key }, .part = at.part } },
                .elsewhere => return .{ .state = .{} },
                .tick => {
                    var next = state;
                    if (state.mark == .copied and now_ms >= state.mark.copied.until_ms)
                        next.mark = .{ .shown = state.mark.copied.key };
                    return .{ .state = next };
                },
            }
        }

        fn copyStep(key: Key, now_ms: u64) Step {
            return .{ .state = .{ .mark = .{ .copied = .{ .key = key, .until_ms = now_ms +| copied_ms } } }, .effect = .{ .copy = key } };
        }

        /// The next instant `update(.tick)` must run, or null when nothing is timed.
        pub fn deadline(state: State) ?u64 {
            return switch (state.mark) {
                .copied => |done| done.until_ms,
                .hidden, .shown => null,
            };
        }

        fn same(revealed: ?Key, key: Key) bool {
            return if (revealed) |held| std.meta.eql(held, key) else false;
        }
    };
}

const Test = Reveal(u64, u8);

fn message(key: u64, copyable: bool) Test.Event {
    return .{ .message = .{ .key = key, .copyable = copyable } };
}

test "message reveal clicks show, move and hide the reveal over every state" {
    const a: u64 = 1;
    const b: u64 = 2;
    const marks = [_]Test.Mark{ .hidden, .{ .shown = a }, .{ .copied = .{ .key = a, .until_ms = 2500 } } };
    for (marks) |mark| {
        const state: Test.State = .{ .mark = mark };
        const own = Test.update(state, message(a, true), 1000);
        try std.testing.expectEqual(@as(?u64, if (mark == .hidden) a else null), own.state.revealed());
        try std.testing.expectEqual(Test.Effect.none, own.effect);
        const other = Test.update(state, message(b, true), 1000);
        try std.testing.expectEqual(@as(?u64, b), other.state.revealed());
        try std.testing.expectEqual(@as(?u64, null), Test.deadline(other.state));
        const away = Test.update(state, .elsewhere, 1000);
        try std.testing.expectEqual(@as(?u64, null), away.state.revealed());
        try std.testing.expectEqual(Test.Effect.none, away.effect);
    }
}

test "message reveal copies once per uninterrupted pair on the same complete message within 300 ms" {
    const a: u64 = 1;
    const cases = [_]struct { first: Test.Event = message(a, true), second: Test.Event = message(a, true), at_ms: u64 = 1300, interrupt: bool = false, copies: bool = false }{
        .{ .at_ms = 1000, .copies = true },
        .{ .copies = true },
        .{ .at_ms = 1301 },
        .{ .at_ms = 999 },
        .{ .second = message(2, true) },
        .{ .first = message(a, false) },
        .{ .second = message(a, false) },
        .{ .interrupt = true },
    };
    for (cases) |case| {
        const first = Test.update(.{}, case.first, 1000);
        try std.testing.expectEqual(Test.Effect.none, first.effect);
        var state = first.state;
        if (case.interrupt) state.interrupt();
        const second = Test.update(state, case.second, case.at_ms);
        try std.testing.expectEqual(if (case.copies) Test.Effect{ .copy = a } else .none, second.effect);
        try std.testing.expectEqual(case.copies, second.state.done());
        if (case.copies) {
            try std.testing.expectEqual(@as(?u64, a), second.state.revealed());
            const third = Test.update(second.state, message(a, true), case.at_ms + 1);
            try std.testing.expectEqual(Test.Effect.none, third.effect);
        }
    }
}

test "message reveal copy mark emits one effect only for the revealed message" {
    const shown = Test.update(.{}, message(1, true), 1000).state;
    const first = Test.update(shown, .{ .copy = 1 }, 1000);
    for ([_]Test.State{ shown, first.state }) |state| {
        const copied = Test.update(state, .{ .copy = 1 }, 1000);
        try std.testing.expectEqual(Test.Effect{ .copy = 1 }, copied.effect);
        try std.testing.expect(copied.state.done());
        try std.testing.expectEqual(@as(?u64, 1000 + copied_ms), Test.deadline(copied.state));
        const stale = Test.update(state, .{ .copy = 2 }, 1000);
        try std.testing.expectEqual(state.revealed(), stale.state.revealed());
        try std.testing.expectEqual(Test.Effect.none, stale.effect);
    }
    try std.testing.expectEqual(Test.Effect.none, Test.update(.{}, .{ .copy = 1 }, 1000).effect);
}

test "message reveal confirmation ends exactly at its deadline and untimed states ignore ticks" {
    const shown = Test.update(.{}, message(1, true), 1000).state;
    const copied = Test.update(shown, .{ .copy = 1 }, 1000).state;
    const due = Test.deadline(copied).?;
    for ([_]u64{ 0, 1000, due - 1 }) |now| {
        const early = Test.update(copied, .tick, now);
        try std.testing.expectEqual(copied, early.state);
        try std.testing.expectEqual(Test.Effect.none, early.effect);
    }
    for ([_]u64{ due, due + 1, std.math.maxInt(u64) }) |now| {
        const late = Test.update(copied, .tick, now);
        try std.testing.expectEqual(@as(?u64, 1), late.state.revealed());
        try std.testing.expect(!late.state.done());
        try std.testing.expectEqual(Test.Effect.none, late.effect);
    }
    for ([_]Test.State{ .{}, shown }) |state| {
        try std.testing.expectEqual(state, Test.update(state, .tick, std.math.maxInt(u64)).state);
        try std.testing.expectEqual(@as(?u64, null), Test.deadline(state));
    }
    const end = Test.update(shown, .{ .copy = 1 }, std.math.maxInt(u64) - 1).state;
    try std.testing.expectEqual(@as(?u64, std.math.maxInt(u64)), Test.deadline(end));
}

test "the keys moving onto an item or its part show its time and copy mark, and keep a copy's confirmation on the same item" {
    const R = Reveal(u32, u8);
    const Case = struct { before: R.State, key: u32, part: ?u8 = null, after: ?u32, done: bool };
    for ([_]Case{
        .{ .before = .{}, .key = 7, .after = 7, .done = false },
        .{ .before = .{ .mark = .{ .shown = 3 } }, .key = 7, .after = 7, .done = false },
        .{ .before = .{ .mark = .{ .shown = 7 } }, .key = 7, .after = 7, .done = false },
        .{ .before = .{ .mark = .{ .copied = .{ .key = 7, .until_ms = 900 } } }, .key = 7, .after = 7, .done = true },
        .{ .before = .{ .mark = .{ .copied = .{ .key = 3, .until_ms = 900 } } }, .key = 7, .after = 7, .done = false },
        // The keys step onto a part of the item, and back onto the item itself.
        .{ .before = .{ .mark = .{ .shown = 7 } }, .key = 7, .part = 1, .after = 7, .done = false },
        .{ .before = .{ .mark = .{ .shown = 7 }, .part = 1 }, .key = 7, .after = 7, .done = false },
        .{ .before = .{ .mark = .{ .copied = .{ .key = 7, .until_ms = 900 } } }, .key = 7, .part = 2, .after = 7, .done = true },
    }) |case| {
        const step = R.update(case.before, .{ .select = .{ .key = case.key, .part = case.part } }, 100);
        try std.testing.expectEqual(case.after, step.state.revealed());
        try std.testing.expectEqual(case.part, step.state.part);
        try std.testing.expectEqual(case.done, step.state.done());
        try std.testing.expectEqual(R.Effect.none, step.effect);
    }
}
