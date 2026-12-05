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
            /// covers the feed, so a reveal waits; `sent` is the messages sent so far.
            reader_idle: struct { covered: bool, sent: u64 },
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

        /// The page's ask now, over `place` after `sent` messages.
        pub fn asked(self: *const Self, place: reader_policy.Place, sent: u64) Asked {
            return .{ .place = place, .sent = sent, .generation = self.generation };
        }

        pub fn update(self: *Self, event: Event) Effect {
            switch (event) {
                .dropped => self.drop(),
                .reveal => |key| {
                    self.drop();
                    self.reveal = .{ .queued = key };
                },
                .scrolled => if (self.reveal != .none) self.drop(),
                .expand_key => {
                    self.drop();
                    self.queued = .after_frame;
                },
                .opened => |request| self.queued = .{ .ready = request },
                .frame_drawn => if (self.queued == .after_frame) {
                    self.queued = .none;
                    return .expand_in_view;
                },
                .reader_idle => |idle| {
                    if (self.reveal == .queued and !idle.covered) {
                        const key = self.reveal.queued;
                        self.reveal = .{ .reading = self.asked(.feed, idle.sent) };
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

        fn drop(self: *Self) void {
            self.generation += 1;
            self.queued = .none;
            self.reveal = .none;
        }
    };
}

const TestTarget = union(enum) { message: u64, tool: struct { key: u64, open: bool } };
const Open = Opening(TestTarget, u64);

test "an open request waits for its frame or an idle reader, and shows only an answer to the current ask" {
    var open: Open = .{};
    const idle: Open.Event = .{ .reader_idle = .{ .covered = false, .sent = 1 } };
    const asked = open.asked(.feed, 1);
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

    const current = open.asked(.feed, 1);
    const opened: Open.Request = .{ .target = tool.target, .asked = current };
    _ = open.update(.{ .opened = opened });
    try std.testing.expect(open.update(.frame_drawn) == .none);
    try std.testing.expectEqual(opened, open.update(idle).launch);
    try std.testing.expect(open.update(idle) == .none);
    // An ask during the read queues behind it; the read's answer shows only while its ask is current.
    try std.testing.expectEqual(opened, open.update(.{ .read_settled = current }).show);
    _ = open.update(.expand_key);
    try std.testing.expect(open.update(.frame_drawn) == .expand_in_view);

    const now = open.asked(.feed, 1);
    const newer: Asked = .{ .place = .feed, .sent = 1, .generation = now.generation + 1 };
    const elsewhere = open.asked(.elsewhere, 1);
    for ([_]?Asked{ null, newer, elsewhere, open.asked(.feed, 2) }) |completed| {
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
        const before = open.asked(.feed, 0);
        _ = open.update(ask);
        try std.testing.expect(!reader_policy.messageShows(before, open.asked(.feed, 0)));
    }
    var open: Open = .{};
    const before = open.asked(.feed, 0);
    _ = open.update(.scrolled);
    try std.testing.expect(reader_policy.messageShows(before, open.asked(.feed, 0)));
}

test "a reveal waits until nothing covers the feed and the reader is free, and shows only for the current ask" {
    const Case = struct { name: []const u8, between: ?Open.Event, settled: enum { complete, failed }, shows: bool };
    const cases = [_]Case{
        .{ .name = "completed under the same ask", .between = null, .settled = .complete, .shows = true },
        .{ .name = "failed", .between = null, .settled = .failed, .shows = false },
        .{ .name = "scrolled during the read", .between = .scrolled, .settled = .complete, .shows = false },
        .{ .name = "another ask during the read", .between = .dropped, .settled = .complete, .shows = false },
        .{ .name = "an open during the read", .between = .expand_key, .settled = .complete, .shows = false },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        var open: Open = .{};
        _ = open.update(.{ .reveal = 7 });
        try std.testing.expect(open.update(.{ .reader_idle = .{ .covered = true, .sent = 2 } }) == .none);
        try std.testing.expectEqual(@as(u64, 7), open.update(.{ .reader_idle = .{ .covered = false, .sent = 2 } }).reveal);
        if (case.between) |event| _ = open.update(event);
        const now = open.asked(.feed, 2);
        const effect = open.update(.{ .reveal_settled = if (case.settled == .complete) now else null });
        try std.testing.expectEqual(case.shows, effect == .show_reveal);
        try std.testing.expect(open.reveal == .none or open.reveal == .queued);
    }
}

test "a reveal asked during a reveal's read waits for the reader, and the older read does not end it" {
    var open: Open = .{};
    _ = open.update(.{ .reveal = 1 });
    _ = open.update(.{ .reader_idle = .{ .covered = false, .sent = 0 } });
    _ = open.update(.{ .reveal = 2 });
    try std.testing.expect(open.update(.{ .reveal_settled = open.asked(.feed, 0) }) == .none);
    try std.testing.expectEqual(@as(u64, 2), open.update(.{ .reader_idle = .{ .covered = false, .sent = 0 } }).reveal);
}

test "a reveal goes ahead of a queued open, which launches once the reader is free again" {
    var open: Open = .{};
    _ = open.update(.{ .reveal = 3 });
    const request: Open.Request = .{ .target = .{ .message = 5 }, .asked = open.asked(.feed, 0) };
    _ = open.update(.{ .opened = request });
    const idle: Open.Event = .{ .reader_idle = .{ .covered = false, .sent = 0 } };
    try std.testing.expectEqual(@as(u64, 3), open.update(idle).reveal);
    try std.testing.expectEqual(request, open.update(idle).launch);
}
