const std = @import("std");
const reader_policy = @import("session_reading.zig");
const Asked = reader_policy.Asked;

pub const Visible = enum { none, list, chat };

pub const Handoff = struct {
    pub const Origin = union(enum) { list, prospect, chat: [@import("session_id.zig").bytes]u8 };
    origin: Origin,
    failure: [64]u8 = undefined,
    rejected: bool = false,

    pub const Publication = union(enum) { waiting, ready, unavailable: [@import("session_id.zig").bytes]u8 };

    pub fn notice(self: *Handoff, state: Publication) ?[]const u8 {
        if (state == .unavailable) return std.fmt.bufPrint(&self.failure, "{s} failed. ctrl+r retry, esc back.", .{&state.unavailable}) catch unreachable;
        return if (self.rejected) @import("session_notice.zig").switch_rejection else null;
    }

    pub fn retry(self: *Handoff, state: Publication) bool {
        if (state != .unavailable) return false;
        self.rejected = false;
        return true;
    }

    pub fn start(visible: Visible, from: ?[@import("session_id.zig").bytes]u8) ?Handoff {
        return .{ .origin = switch (visible) {
            .none => return null,
            .list => .list,
            .chat => if (from) |id| .{ .chat = id } else .prospect,
        } };
    }

    pub const View = struct {
        destination_on_cancel: Origin,
        list_visible: bool,
    };

    pub fn view(self: Handoff) View {
        return .{
            .destination_on_cancel = self.origin,
            .list_visible = self.origin == .list,
        };
    }

    pub const Input = union(enum) { paste_start, paste_end, key: ?@import("app_input.zig").Intent, pointer: bool, other };
    pub const Effect = enum { cancel, reject, drain, ignore, list, pass };

    pub fn route(state: *@import("app_input.zig").State, pending: ?*Handoff, input: Input) Effect {
        if (input == .other) return .pass;
        const held = pending != null and state.onMain();
        const edge: @import("app_input.zig").State.PasteEvent = if (input == .paste_start and held) .reject else if (input == .paste_end) .intercepted_end else .input;
        switch (state.framePaste(edge)) {
            .consume => {
                if (!held or input != .paste_start) return .ignore;
            },
            .ended => return .drain,
            .pass => if (!held) return .pass,
        }
        const self = pending.?;
        switch (input) {
            .other => return .pass,
            .pointer => |in_list| return if (self.origin == .list) .list else if (in_list) .pass else .ignore,
            .paste_start => {},
            .paste_end => return .pass,
            .key => |intent| if (intent) |action| switch (action) {
                .escape => return .cancel,
                .exit, .overview => return .pass,
                .next, .previous => {},
            },
        }
        self.rejected = true;
        return .reject;
    }
};

pub fn Opening(comptime Target: type, comptime Key: type) type {
    return struct {
        const Self = @This();

        pub const Request = struct { target: Target, asked: Asked };

        queued: union(enum) { none, ready: Request } = .none,
        reading: ?Request = null,
        reveal: union(enum) { none, queued: Key, reading: Asked } = .none,
        interrupted: bool = false,
        generation: u64 = 0,
        sent: u64 = 0,

        pub const Event = union(enum) {
            permission,
            dropped,
            reveal: Key,
            scrolled,
            opened: Request,
            reader_idle: struct { covered: bool },
            message_sent,
            read_settled: ?Asked,
            reveal_settled: ?Asked,
        };

        pub const Effect = union(enum) {
            none,
            reveal: Key,
            launch: Request,
            show: Request,
            show_reveal,
        };

        pub fn asked(self: *const Self, place: reader_policy.Place) Asked {
            return .{ .place = place, .sent = self.sent, .generation = self.generation };
        }

        pub fn update(self: *Self, event: Event) Effect {
            const newer_ask = switch (event) {
                .dropped, .reveal => true,
                .scrolled => self.reveal != .none,
                else => false,
            };
            if (newer_ask) {
                self.interrupted = false;
                self.generation += 1;
                self.queued = .none;
                self.reveal = .none;
            }
            switch (event) {
                .permission => self.interrupted = self.reveal != .none,
                .dropped, .scrolled => {},
                .message_sent => self.sent += 1,
                .reveal => |key| self.reveal = .{ .queued = key },
                .opened => |request| self.queued = .{ .ready = request },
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
                    if (completed) |now| if (reader_policy.answerShows(request.asked, now)) return .{ .show = request };
                },
                .reveal_settled => |completed| {
                    if (self.reveal != .reading) return .none;
                    self.interrupted = false;
                    const reveal_asked = self.reveal.reading;
                    self.reveal = .none;
                    if (completed) |now| if (reader_policy.answerShows(reveal_asked, now)) return .show_reveal;
                },
            }
            return .none;
        }
    };
}

const TestTarget = union(enum) { tool: struct { key: u64, open: bool } };
const Open = Opening(TestTarget, u64);

test "an open request waits for its frame or an idle reader, and shows only an answer to the current ask" {
    var open: Open = .{};
    const idle: Open.Event = .{ .reader_idle = .{ .covered = false } };
    const asked = open.asked(.feed);
    const tool: Open.Request = .{ .target = .{ .tool = .{ .key = 4, .open = true } }, .asked = asked };
    try std.testing.expect(open.update(idle) == .none);
    try std.testing.expect(open.update(.{ .read_settled = asked }) == .none);

    const current = open.asked(.feed);
    const opened: Open.Request = .{ .target = tool.target, .asked = current };
    _ = open.update(.{ .opened = opened });
    try std.testing.expectEqual(opened, open.update(idle).launch);
    try std.testing.expect(open.update(idle) == .none);
    try std.testing.expectEqual(opened, open.update(.{ .read_settled = current }).show);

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
    const asks = [_]Open.Event{ .dropped, .{ .reveal = 9 } };
    for (asks) |ask| {
        var open: Open = .{};
        const before = open.asked(.feed);
        _ = open.update(ask);
        try std.testing.expect(!reader_policy.answerShows(before, open.asked(.feed)));
    }
    var open: Open = .{};
    const before = open.asked(.feed);
    _ = open.update(.scrolled);
    try std.testing.expect(reader_policy.answerShows(before, open.asked(.feed)));
}

test "a reveal waits until nothing covers the feed and the reader is free, and shows only for the current ask" {
    const Case = struct { name: []const u8, between: ?Open.Event, settled: enum { complete, failed }, shows: bool };
    const cases = [_]Case{
        .{ .name = "completed under the same ask", .between = null, .settled = .complete, .shows = true },
        .{ .name = "failed", .between = null, .settled = .failed, .shows = false },
        .{ .name = "scrolled during the read", .between = .scrolled, .settled = .complete, .shows = false },
        .{ .name = "another ask during the read", .between = .dropped, .settled = .complete, .shows = false },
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
        .{ .name = "after a newer ask supersedes a reveal's read, a scroll no longer cancels the open it queues", .steps = &.{
            .{ .step = .{ .event = .{ .reveal = 3 } }, .effect = .none },
            .{ .step = .{ .idle = false }, .effect = .reveal },
            .{ .step = .{ .event = .dropped }, .effect = .none },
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
                .open => .{ .opened = .{ .target = .{ .tool = .{ .key = 5, .open = true } }, .asked = open.asked(.feed) } },
                .idle => |covered| .{ .reader_idle = .{ .covered = covered } },
                .settled => .{ .read_settled = open.asked(.feed) },
            });
            try std.testing.expectEqual(expect.effect, std.meta.activeTag(effect));
        }
    }
}

test "navigation drains rejected paste across retarget, removal, covers and all pointer actions" {
    const app_input = @import("app_input.zig");
    const origins = [_]Handoff{
        Handoff.start(.list, null).?,
        Handoff.start(.chat, null).?,
        Handoff.start(.chat, "aaaaaa".*).?,
    };
    for (origins) |origin| for ([_]bool{ false, true }) |replace| {
        var state: app_input.State = .{};
        var first = origin;
        try std.testing.expectEqual(Handoff.Effect.reject, Handoff.route(&state, &first, .paste_start));
        try std.testing.expect(state.inPaste());
        try std.testing.expectEqualStrings(@import("session_notice.zig").switch_rejection, first.notice(.waiting).?);
        var next = Handoff.start(.chat, "bbbbbb".*).?;
        const pending = if (replace) &next else null;
        for ([_]?*Handoff{ &first, pending }) |current| {
            for ([_]Handoff.Input{ .{ .pointer = true }, .{ .pointer = false }, .{ .key = .overview }, .{ .key = .escape }, .{ .key = .exit }, .{ .key = null } }) |input| {
                try std.testing.expectEqual(Handoff.Effect.ignore, Handoff.route(&state, current, input));
            }
        }
        _ = app_input.step(&state, .{}, .open_settings);
        try std.testing.expectEqual(Handoff.Effect.ignore, Handoff.route(&state, pending, .{ .key = null }));
        try std.testing.expectEqual(Handoff.Effect.drain, Handoff.route(&state, pending, .paste_end));
        try std.testing.expect(!state.inPaste());
        try std.testing.expectEqual(Handoff.Effect.pass, Handoff.route(&state, null, .{ .key = null }));
    };
}
