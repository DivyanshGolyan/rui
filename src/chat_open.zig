//! When a chat opens a message or tool output, and when it reveals an Activity it was asked to
//! show: from the ask to the read that answers it. A read's answer shows only while the ask it was
//! made for is still the page's latest. Pure: no allocator, no I/O. The shell reports keys,
//! frames, scrolls and settled reads, and runs the reads this asks for.

const std = @import("std");
const reader_policy = @import("session_reading.zig");
const Asked = reader_policy.Asked;

/// `Target` names what a read opens (a message or a tool's output); `Key` names an Activity row.
pub fn Opening(comptime Target: type, comptime Key: type) type {
    return struct {
        const Self = @This();

        pub const Request = struct { target: Target, asked: Asked };

        queued: union(enum) { none, after_frame, ready: Request } = .none,
        reading: ?Request = null,
        /// An Activity to reveal once nothing covers the feed, then the ask its read was made under.
        reveal: union(enum) { none, queued: Key, reading: Asked } = .none,
        /// Counts the page's asks to open or reveal; a read answers only the ask it was made for.
        generation: u64 = 0,
        /// Messages sent so far: an ask made before a send no longer shows its answer.
        sent: u64 = 0,

        pub const Event = union(enum) {
            /// A newer ask supersedes the queued open and reveal.
            dropped,
            /// Reveal this Activity once the Session has opened.
            reveal: Key,
            /// The feed scrolled: an Activity being revealed would no longer land where it was asked.
            scrolled,
            /// The expand key opens what is in view once the next frame has drawn it.
            expand_key,
            opened: Request,
            frame_drawn,
            /// The reader is free. `covered` says something (an opening, an action or a consent)
            /// covers the feed, so a reveal waits.
            reader_idle: struct { covered: bool },
            /// The chat sent a message.
            message_sent,
            /// The read for a message or tool ended, with the page's ask when it completed.
            read_settled: ?Asked,
            /// The read for a reveal ended, with the page's ask when it completed.
            reveal_settled: ?Asked,
        };

        pub const Effect = union(enum) {
            none,
            expand_in_view,
            /// Show the feed and read toward this Activity.
            reveal: Key,
            launch: Request,
            show: Request,
            /// The reveal's read answers the current ask: show what it staged.
            show_reveal,
        };

        /// The page's ask now, over `place`.
        pub fn asked(self: *const Self, place: reader_policy.Place) Asked {
            return .{ .place = place, .sent = self.sent, .generation = self.generation };
        }

        pub fn update(self: *Self, event: Event) Effect {
            const newer_ask = switch (event) {
                .dropped, .reveal, .expand_key => true,
                .scrolled => self.reveal != .none,
                else => false,
            };
            if (newer_ask) {
                self.generation += 1;
                self.queued = .none;
                self.reveal = .none;
            }
            switch (event) {
                .dropped, .scrolled => {},
                .message_sent => self.sent += 1,
                .reveal => |key| self.reveal = .{ .queued = key },
                .expand_key => self.queued = .after_frame,
                .opened => |request| self.queued = .{ .ready = request },
                .frame_drawn => if (self.queued == .after_frame) {
                    self.queued = .none;
                    return .expand_in_view;
                },
                .reader_idle => |idle| {
                    if (self.reveal == .queued and !idle.covered) {
                        const key = self.reveal.queued;
                        self.reveal = .{ .reading = self.asked(.feed) };
                        return .{ .reveal = key };
                    }
                    if (self.queued == .ready) {
                        const request = self.queued.ready;
                        self.queued = .none;
                        self.reading = request;
                        return .{ .launch = request };
                    }
                },
                .read_settled => |completed| {
                    const request = self.reading orelse return .none;
                    self.reading = null;
                    if (completed) |now| if (reader_policy.messageShows(request.asked, now)) return .{ .show = request };
                },
                .reveal_settled => |completed| {
                    if (self.reveal != .reading) return .none;
                    const reveal_asked = self.reveal.reading;
                    self.reveal = .none;
                    if (completed) |now| if (reader_policy.messageShows(reveal_asked, now)) return .show_reveal;
                },
            }
            return .none;
        }
    };
}

const TestTarget = union(enum) { message: u64, tool: struct { key: u64, open: bool } };
const Open = Opening(TestTarget, u64);

test "an open request waits for its frame or an idle reader, and shows only an answer to the current ask" {
    var open: Open = .{};
    const idle: Open.Event = .{ .reader_idle = .{ .covered = false } };
    const asked = open.asked(.feed);
    const tool: Open.Request = .{ .target = .{ .tool = .{ .key = 4, .open = true } }, .asked = asked };
    try std.testing.expect(open.update(.frame_drawn) == .none);
    try std.testing.expect(open.update(idle) == .none);
    try std.testing.expect(open.update(.{ .read_settled = asked }) == .none);

    _ = open.update(.expand_key);
    try std.testing.expect(open.update(idle) == .none);
    try std.testing.expect(open.update(.frame_drawn) == .expand_in_view);
    try std.testing.expect(open.update(.frame_drawn) == .none);

    _ = open.update(.expand_key);
    _ = open.update(.dropped);
    try std.testing.expect(open.update(.frame_drawn) == .none);

    const current = open.asked(.feed);
    const opened: Open.Request = .{ .target = tool.target, .asked = current };
    _ = open.update(.{ .opened = opened });
    try std.testing.expect(open.update(.frame_drawn) == .none);
    try std.testing.expectEqual(opened, open.update(idle).launch);
    try std.testing.expect(open.update(idle) == .none);
    // An ask during the read queues behind it; the read's answer shows only while its ask is current.
    try std.testing.expectEqual(opened, open.update(.{ .read_settled = current }).show);
    _ = open.update(.expand_key);
    try std.testing.expect(open.update(.frame_drawn) == .expand_in_view);

    const now = open.asked(.feed);
    const newer: Asked = .{ .place = .feed, .sent = now.sent, .generation = now.generation + 1 };
    const elsewhere = open.asked(.elsewhere);
    var after_send = open;
    _ = after_send.update(.message_sent);
    for ([_]?Asked{ null, newer, elsewhere, after_send.asked(.feed) }) |completed| {
        _ = open.update(.{ .opened = .{ .target = tool.target, .asked = now } });
        _ = open.update(idle);
        try std.testing.expect(open.update(.{ .read_settled = completed }) == .none);
        try std.testing.expect(open.reading == null);
    }
}

test "every newer ask moves the generation, so an older read's answer no longer shows" {
    const asks = [_]Open.Event{ .dropped, .{ .reveal = 9 }, .expand_key };
    for (asks) |ask| {
        var open: Open = .{};
        const before = open.asked(.feed);
        _ = open.update(ask);
        try std.testing.expect(!reader_policy.messageShows(before, open.asked(.feed)));
    }
    var open: Open = .{};
    const before = open.asked(.feed);
    _ = open.update(.scrolled);
    try std.testing.expect(reader_policy.messageShows(before, open.asked(.feed)));
}

test "a reveal waits until nothing covers the feed and the reader is free, and shows only for the current ask" {
    const Case = struct { name: []const u8, between: ?Open.Event, settled: enum { complete, failed }, shows: bool };
    const cases = [_]Case{
        .{ .name = "completed under the same ask", .between = null, .settled = .complete, .shows = true },
        .{ .name = "failed", .between = null, .settled = .failed, .shows = false },
        .{ .name = "scrolled during the read", .between = .scrolled, .settled = .complete, .shows = false },
        .{ .name = "another ask during the read", .between = .dropped, .settled = .complete, .shows = false },
        .{ .name = "an open during the read", .between = .expand_key, .settled = .complete, .shows = false },
        .{ .name = "a message sent during the read", .between = .message_sent, .settled = .complete, .shows = false },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        var open: Open = .{};
        _ = open.update(.{ .reveal = 7 });
        try std.testing.expect(open.update(.{ .reader_idle = .{ .covered = true } }) == .none);
        try std.testing.expectEqual(@as(u64, 7), open.update(.{ .reader_idle = .{ .covered = false } }).reveal);
        if (case.between) |event| _ = open.update(event);
        const now = open.asked(.feed);
        const effect = open.update(.{ .reveal_settled = if (case.settled == .complete) now else null });
        try std.testing.expectEqual(case.shows, effect == .show_reveal);
        try std.testing.expect(open.reveal == .none or open.reveal == .queued);
    }
}

test "which read goes ahead when the reader is free, and what a scroll cancels" {
    const Step = union(enum) {
        event: Open.Event,
        /// Ask to open a message under the page's current ask.
        open,
        idle: bool,
        settled,
    };
    const Tag = std.meta.Tag(Open.Effect);
    const Expect = struct { step: Step, effect: Tag };
    const Case = struct { name: []const u8, steps: []const Expect };
    const cases = [_]Case{
        .{ .name = "an uncovered reveal goes ahead of a ready open, which launches next", .steps = &.{
            .{ .step = .{ .event = .{ .reveal = 3 } }, .effect = .none },
            .{ .step = .open, .effect = .none },
            .{ .step = .{ .idle = false }, .effect = .reveal },
            .{ .step = .{ .idle = false }, .effect = .launch },
            .{ .step = .settled, .effect = .show },
        } },
        .{ .name = "a covered reveal waits and a ready open launches past it", .steps = &.{
            .{ .step = .{ .event = .{ .reveal = 3 } }, .effect = .none },
            .{ .step = .open, .effect = .none },
            .{ .step = .{ .idle = true }, .effect = .launch },
            .{ .step = .{ .idle = true }, .effect = .none },
            .{ .step = .{ .idle = false }, .effect = .reveal },
        } },
        .{ .name = "a scroll with a queued reveal cancels it and a ready open", .steps = &.{
            .{ .step = .{ .event = .{ .reveal = 3 } }, .effect = .none },
            .{ .step = .open, .effect = .none },
            .{ .step = .{ .event = .scrolled }, .effect = .none },
            .{ .step = .{ .idle = false }, .effect = .none },
        } },
        .{ .name = "a scroll with no reveal leaves a ready open", .steps = &.{
            .{ .step = .open, .effect = .none },
            .{ .step = .{ .event = .scrolled }, .effect = .none },
            .{ .step = .{ .idle = false }, .effect = .launch },
            .{ .step = .settled, .effect = .show },
        } },
        .{ .name = "after the expand key supersedes a reveal's read, a scroll no longer cancels the open it queues", .steps = &.{
            .{ .step = .{ .event = .{ .reveal = 3 } }, .effect = .none },
            .{ .step = .{ .idle = false }, .effect = .reveal },
            .{ .step = .{ .event = .expand_key }, .effect = .none },
            .{ .step = .{ .event = .frame_drawn }, .effect = .expand_in_view },
            .{ .step = .open, .effect = .none },
            .{ .step = .{ .event = .scrolled }, .effect = .none },
            .{ .step = .{ .event = .{ .reveal_settled = null } }, .effect = .none },
            .{ .step = .{ .idle = false }, .effect = .launch },
            .{ .step = .settled, .effect = .show },
        } },
        .{ .name = "a reveal asked during a reveal's read waits for the reader; the older read does not end it", .steps = &.{
            .{ .step = .{ .event = .{ .reveal = 1 } }, .effect = .none },
            .{ .step = .{ .idle = false }, .effect = .reveal },
            .{ .step = .{ .event = .{ .reveal = 2 } }, .effect = .none },
            .{ .step = .{ .event = .{ .reveal_settled = .{ .place = .feed, .sent = 0, .generation = 2 } } }, .effect = .none },
            .{ .step = .{ .idle = false }, .effect = .reveal },
        } },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        var open: Open = .{};
        for (case.steps, 0..) |expect, at| {
            errdefer std.debug.print("step {d}\n", .{at});
            const effect = open.update(switch (expect.step) {
                .event => |event| event,
                .open => .{ .opened = .{ .target = .{ .message = 5 }, .asked = open.asked(.feed) } },
                .idle => |covered| .{ .reader_idle = .{ .covered = covered } },
                .settled => .{ .read_settled = open.asked(.feed) },
            });
            try std.testing.expectEqual(expect.effect, std.meta.activeTag(effect));
        }
    }
}
