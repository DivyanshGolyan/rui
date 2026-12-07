//! Which read a chat starts when its reader is free: an Activity to reveal or a message or tool
//! output to open, then a step through sent messages, then the feed's own reads. Pure: no
//! allocator, no I/O. The shell asks only while no read runs and no action is prepared, and
//! launches what this returns.

const std = @import("std");
const chat_open = @import("chat_open.zig");
const feed_reads = @import("feed_reads.zig");
const draft_recall = @import("draft_recall.zig");

/// `Target` names what an open reads; `Key` names an Activity row and the feed's cursor; `Step` is
/// a step through sent messages, which the draft's `nextStep` hands out.
pub fn Schedule(comptime Target: type, comptime Key: type, comptime Step: type) type {
    return struct {
        pub const Asks = chat_open.Opening(Target, Key);
        pub const Policy = feed_reads.Policy(Key);
        /// `covered` says an action, a consent or an app consent covers the feed.
        pub const Facts = struct { covered: bool };

        pub const Launch = union(enum) {
            reveal: Key,
            open: Asks.Request,
            recall: Step,
            feed: struct { read: feed_reads.Read, page: ?Policy.Page },
        };

        /// The next read. An opening read covers the feed, so a reveal and a recall step wait for it.
        /// `draft.nextStep()` takes a step it owes, and may drop one that has nowhere to go.
        pub fn next(asks: *Asks, draft: anytype, facts: Facts, feed: Policy.State, prefetch: feed_reads.Prefetch) ?Launch {
            switch (asks.update(.{ .reader_idle = .{ .covered = facts.covered or feed.opening } })) {
                .reveal => |key| return .{ .reveal = key },
                .launch => |request| return .{ .open = request },
                .none => {},
                else => unreachable,
            }
            if (!feed.opening) if (draft.nextStep()) |step| return .{ .recall = step };
            const read = Policy.nextRead(feed, prefetch) orelse return null;
            return .{ .feed = .{ .read = read, .page = Policy.request(read, feed) } };
        }
    };
}

/// What the chat inspects (a page of requests, a command's output or a copy) and whether that
/// read still runs. A command's read holds the reader until a read settles it or the Host is lost.
pub fn Inspecting(comptime Kind: type) type {
    return struct {
        inspected: Kind,
        busy: bool = false,

        const Self = @This();
        /// `chose`: the next inspection, before its read is frozen. `launched`: its read started.
        /// `ended`: a read settled it, or the Host was lost.
        pub const Event = union(enum) { chose: Kind, launched, ended };

        pub fn update(self: *Self, event: Event) void {
            switch (event) {
                .chose => |chosen| self.inspected = chosen,
                .launched => self.busy = true,
                .ended => self.busy = false,
            }
        }

        pub fn kind(self: *const Self) Kind {
            return self.inspected;
        }

        pub fn running(self: *const Self) bool {
            return self.busy;
        }
    };
}

test "a free reader serves a reveal, then an open, then a sent message, then the feed" {
    const Key = struct {
        position: u64,
        ordinal: u64 = 0,
        pub fn order(a: @This(), b: @This()) std.math.Order {
            const primary = std.math.order(a.position, b.position);
            return if (primary == .eq) std.math.order(a.ordinal, b.ordinal) else primary;
        }
    };
    const Step = @FieldType(draft_recall.Recall.Effect, "read");
    const Draft = struct {
        recall: draft_recall.Recall = .{},
        fn nextStep(self: *@This()) ?Step {
            return switch (self.recall.update(.poll)) {
                .read => |read| read,
                else => null,
            };
        }
    };
    const S = Schedule(u64, Key, Step);
    const key: Key = .{ .position = 7 };
    const shown: draft_recall.Recalled = .{ .position = 3, .end = 9 };
    const request: S.Asks.Request = .{ .target = 5, .asked = (S.Asks{}).asked(.feed) };
    const Want = enum { reveal, open, older, newer_nothing_shown };
    const Feed = enum { quiet, opening, scan, permission };
    const Tag = std.meta.Tag(S.Launch);
    const Case = struct { wants: []const Want, covered: bool = false, feed: Feed, first: ?Tag, then: ?Tag, pending: i32 = 0 };
    const cases = [_]Case{
        .{ .wants = &.{}, .feed = .quiet, .first = null, .then = null },
        .{ .wants = &.{.reveal}, .feed = .quiet, .first = .reveal, .then = null },
        .{ .wants = &.{ .reveal, .open }, .feed = .quiet, .first = .reveal, .then = .open },
        .{ .wants = &.{ .reveal, .open }, .covered = true, .feed = .quiet, .first = .open, .then = null },
        .{ .wants = &.{ .reveal, .open }, .feed = .opening, .first = .open, .then = .feed },
        .{ .wants = &.{.reveal}, .feed = .opening, .first = .feed, .then = .feed },
        .{ .wants = &.{ .reveal, .older }, .feed = .scan, .first = .reveal, .then = .recall },
        .{ .wants = &.{ .open, .older }, .feed = .scan, .first = .open, .then = .recall },
        .{ .wants = &.{.older}, .feed = .opening, .first = .feed, .then = .feed, .pending = -1 },
        .{ .wants = &.{.older}, .feed = .scan, .first = .recall, .then = .feed },
        .{ .wants = &.{.older}, .covered = true, .feed = .quiet, .first = .recall, .then = null },
        .{ .wants = &.{.newer_nothing_shown}, .feed = .scan, .first = .feed, .then = .feed },
        .{ .wants = &.{.newer_nothing_shown}, .feed = .quiet, .first = null, .then = null },
        .{ .wants = &.{.reveal}, .covered = true, .feed = .permission, .first = .feed, .then = .feed },
    };
    for (cases, 0..) |case, row| {
        errdefer std.debug.print("row {d}\n", .{row});
        var asks: S.Asks = .{};
        var draft: Draft = .{};
        for (case.wants) |want| switch (want) {
            .reveal => _ = asks.update(.{ .reveal = key }),
            .open => _ = asks.update(.{ .opened = request }),
            .older => draft.recall = .{ .shown = shown, .pending = -1 },
            .newer_nothing_shown => draft.recall = .{ .pending = 1 },
        };
        const feed: S.Policy.State = .{
            .opening = case.feed == .opening,
            .now_ns = 0,
            .scan_due_ns = if (case.feed == .scan or case.feed == .opening) 0 else 1,
            .at_end = true,
            .action_named = case.feed == .permission,
        };
        const facts: S.Facts = .{ .covered = case.covered };
        for ([_]?Tag{ case.first, case.then }) |want| {
            const launch = S.next(&asks, &draft, facts, feed, .allow_margin);
            try std.testing.expectEqual(want, if (launch) |got| std.meta.activeTag(got) else null);
            if (launch) |got| switch (got) {
                .reveal => |revealed| try std.testing.expectEqual(key, revealed),
                .open => |opened| try std.testing.expectEqual(request, opened),
                .recall => |read| try std.testing.expectEqual(Step{ .from = shown, .older = true }, read),
                .feed => |read| {
                    const expected: feed_reads.Read = switch (case.feed) {
                        .quiet => unreachable,
                        .opening => .opening,
                        .scan => .scan,
                        .permission => .permission,
                    };
                    try std.testing.expectEqual(expected, read.read);
                    try std.testing.expectEqual(S.Policy.request(expected, feed) != null, read.page != null);
                },
            };
            // A launched read holds the reader; the next row step stands for its end.
            if (launch) |got| if (got == .recall) {
                _ = draft.recall.update(.abandoned);
            };
        }
        try std.testing.expectEqual(case.pending, draft.recall.pending);
    }
}

test "an inspection runs from its launch until a read ends it, and keeps what it inspects" {
    const Kind = enum { requests, command };
    const I = Inspecting(Kind);
    const Case = struct { events: []const I.Event, kind: Kind, running: bool };
    const cases = [_]Case{
        .{ .events = &.{}, .kind = .requests, .running = false },
        .{ .events = &.{.{ .chose = .command }}, .kind = .command, .running = false },
        .{ .events = &.{ .{ .chose = .command }, .launched }, .kind = .command, .running = true },
        .{ .events = &.{ .{ .chose = .command }, .launched, .ended }, .kind = .command, .running = false },
        .{ .events = &.{ .{ .chose = .command }, .launched, .{ .chose = .requests } }, .kind = .requests, .running = true },
        .{ .events = &.{.ended}, .kind = .requests, .running = false },
    };
    for (cases, 0..) |case, row| {
        errdefer std.debug.print("row {d}\n", .{row});
        var inspecting: I = .{ .inspected = .requests };
        for (case.events) |event| inspecting.update(event);
        try std.testing.expectEqual(case.kind, inspecting.kind());
        try std.testing.expectEqual(case.running, inspecting.running());
    }
}
