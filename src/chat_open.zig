const std = @import("std");
const reader_policy = @import("session_reading.zig");
const Asked = reader_policy.Asked;

const Destination = @import("overview_search.zig").Destination;
pub const Landing = enum { waiting, permission, ready, unavailable };
pub const VisitEvent = union(enum) { select: Visit, restoring: bool, bound: Binding, unbound };
pub const Visit = struct {
    ticket: u64,
    goal: Destination,
    focus: enum { chat, search, list } = .chat,

    pub fn identity(self: Visit) u64 {
        return self.ticket;
    }
    pub fn requestedFocus(self: Visit) @FieldType(Visit, "focus") {
        return self.focus;
    }
    pub fn activity(self: Visit) ?@import("overview_search.zig").Activity {
        return self.goal.activity();
    }
    pub fn destination(self: Visit) [@import("session_id.zig").bytes]u8 {
        return self.goal.chat();
    }
    pub fn matches(self: Visit, reference: [@import("session_id.zig").bytes]u8) bool {
        return std.mem.eql(u8, &self.goal.chat(), &reference);
    }
};

pub const Binding = struct {
    visit: Visit,

    pub fn identity(self: Binding) u64 {
        return self.visit.identity();
    }
};

pub const Visits = struct {
    serial: u64 = 0,
    outgoing: ?Destination = null,

    pub fn request(self: *Visits, destination: ?Destination) void {
        self.outgoing = destination;
        if (destination == null) self.serial += 1;
    }

    pub fn bind(self: Visits, visit: Visit, actual_session: []const u8) ?Binding {
        if (visit.ticket != self.serial or !std.mem.eql(u8, &visit.goal.chat(), actual_session)) return null;
        return .{ .visit = visit };
    }

    pub fn retry(self: *Visits, previous: Visit) Visit {
        self.request(previous.goal);
        var visit = self.accept(previous.goal.chat());
        visit.focus = previous.focus;
        return visit;
    }
    pub fn accept(self: *Visits, reference: [@import("session_id.zig").bytes]u8) Visit {
        const goal = self.outgoing orelse Destination{ .session = reference };
        self.outgoing = null;
        self.serial += 1;
        return .{ .ticket = self.serial, .goal = if (std.mem.eql(u8, &goal.chat(), &reference)) goal else .{ .session = reference } };
    }
};

pub const Visible = enum { none, list, chat, transient_chat };

pub const Handoff = struct {
    pub const Origin = union(enum) { list, prospect, chat: [@import("session_id.zig").bytes]u8 };
    pub const List = enum { unfocused, sidebar, whole };
    origin: Origin,
    list: List,
    visit: ?Visit = null,
    resident: ?[@import("session_id.zig").bytes]u8 = null,

    started_ns: u64,
    rejection: enum { none, previous, current } = .none,

    pub const Interval = struct { started_ns: u64, input_rejected: bool };

    pub fn interval(self: Handoff) Interval {
        return .{ .started_ns = self.started_ns, .input_rejected = self.rejection != .none };
    }

    fn note(self: *Handoff, event: enum { selected, rejected }) void {
        self.rejection = switch (event) {
            .selected => if (self.rejection == .none) .none else .previous,
            .rejected => .current,
        };
    }

    pub fn update(self: *Handoff, event: VisitEvent) void {
        switch (event) {
            .select => |visit| {
                self.visit = visit;
                self.note(.selected);
            },
            .restoring => |search| if (self.visit) |*visit| {
                visit.focus = if (search) .search else if (self.list != .unfocused) .list else .chat;
            },
            .bound => {},
            .unbound => self.resident = null,
        }
    }

    pub fn start(visible: Visible, list_focused: bool, from: ?[@import("session_id.zig").bytes]u8, started_ns: u64) ?Handoff {
        if (visible == .none) return null;
        return .{
            .started_ns = started_ns,
            .resident = from,
            .list = if (visible == .list) .whole else if (list_focused) .sidebar else .unfocused,
            .origin = if (from) |id| .{ .chat = id } else if (visible == .list) .list else .prospect,
        };
    }

    pub const View = struct {
        destination_on_cancel: Origin,
        visit: ?Visit,
        resident: ?[@import("session_id.zig").bytes]u8,
        list: List,
        show_rejection: bool,
    };

    pub fn view(self: Handoff) View {
        return .{
            .destination_on_cancel = self.origin,
            .visit = self.visit,
            .resident = self.resident,
            .list = self.list,
            .show_rejection = self.rejection == .current,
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
            .pointer => |in_list| return if (self.list == .whole) .list else if (in_list) .pass else .ignore,
            .paste_start => {},
            .paste_end => return .pass,
            .key => |intent| if (intent) |action| switch (action) {
                .escape => return .cancel,
                .exit, .overview => return .pass,
                .next, .previous, .pane => {},
            },
        }
        self.note(.rejected);
        return .reject;
    }
};

pub fn Opening(comptime Target: type, comptime Key: type) type {
    return struct {
        const Self = @This();

        pub const Request = struct { target: Target, asked: Asked };
        pub const Reading = struct { request: Asked, key: Key };
        pub const Acceptance = struct { read: Reading };

        queued: union(enum) { none, ready: Request } = .none,
        reading: ?Request = null,
        reveal: union(enum) { none, queued: Key, reading: Reading, staged: Acceptance, landed: Acceptance, unavailable } = .none,
        generation: u64 = 0,
        sent: u64 = 0,

        pub const Event = union(enum) {
            dropped,
            installed: Acceptance,
            installation_failed: Acceptance,
            reveal: Key,
            scrolled,
            opened: Request,
            reader_idle: struct { covered: bool },
            message_sent,
            read_settled: ?Asked,
            reveal_settled: struct { read: Reading, completed: ?Asked },
        };

        pub const Effect = union(enum) {
            none,
            reveal: Key,
            launch: Request,
            show: Request,
            show_reveal: Acceptance,
        };

        pub fn asked(self: *const Self, place: reader_policy.Place) Asked {
            return .{ .place = place, .sent = self.sent, .generation = self.generation };
        }

        pub fn owns(self: *const Self, read: Reading) bool {
            return self.reveal == .reading and std.meta.eql(self.reveal.reading, read);
        }

        pub fn landing(self: *const Self, opening: @import("feed_reads.zig").Presentation, permission: bool, required: ?Key) Landing {
            if (permission) return .permission;
            switch (opening) {
                .waiting => return .waiting,
                .unavailable => return .unavailable,
                .ready => {},
            }
            if (required) |key| {
                const target = switch (self.reveal) {
                    .none, .unavailable => return .unavailable,
                    .queued => |queued| queued,
                    .reading => |read| read.key,
                    .staged, .landed => |accepted| accepted.read.key,
                };
                if (!std.meta.eql(key, target)) return .unavailable;
            }
            return switch (self.reveal) {
                .queued, .reading, .staged => .waiting,
                .unavailable => .unavailable,
                .none, .landed => .ready,
            };
        }

        pub const RevealResult = struct {
            restoring: bool,
            lost: bool,
            retry: bool,
            complete: bool,
            landed: bool,
            has_page: bool,
            current_request: Asked,
        };

        pub const RevealEffect = union(enum) { none, discard_pin, retry: Key, unavailable, install: Acceptance };

        pub fn settleTool(self: *Self, retry: bool, completed: ?Asked) ?Request {
            if (retry and self.queued == .none) {
                if (self.reading) |pending| {
                    if (reader_policy.answerShows(pending.asked, completed.?)) _ = self.update(.{ .opened = pending });
                }
            }
            return switch (self.update(.{ .read_settled = if (retry) null else completed })) {
                .show => |shown| shown,
                else => null,
            };
        }

        pub fn settleReveal(self: *Self, read: Reading, result: RevealResult) RevealEffect {
            if (!self.owns(read)) return .none;
            if (result.retry and !result.restoring) return .{ .retry = read.key };
            const ready = !result.lost and !result.retry and result.complete and result.landed and result.has_page;
            const effect = self.update(.{ .reveal_settled = .{ .read = read, .completed = if (ready) result.current_request else null } });
            if (effect == .show_reveal) return .{ .install = effect.show_reveal };
            if (result.restoring) return .discard_pin;
            return if (result.lost or ready) .none else .unavailable;
        }

        pub fn update(self: *Self, event: Event) Effect {
            const newer_ask = switch (event) {
                .dropped, .reveal => true,
                .scrolled => self.reveal != .none,
                else => false,
            };
            if (newer_ask) {
                self.generation += 1;
                self.queued = .none;
                self.reveal = .none;
            }
            switch (event) {
                .installed, .installation_failed => |accepted| {
                    if (self.reveal != .staged or !std.meta.eql(accepted, self.reveal.staged)) return .none;
                    self.reveal = if (event == .installed) .{ .landed = accepted } else .unavailable;
                },
                .dropped, .scrolled => {},
                .message_sent => self.sent += 1,
                .reveal => |key| self.reveal = .{ .queued = key },
                .opened => |request| self.queued = .{ .ready = request },
                .reader_idle => |idle| {
                    if (self.reveal == .queued and !idle.covered) {
                        const key = self.reveal.queued;
                        self.reveal = .{ .reading = .{ .request = self.asked(.feed), .key = key } };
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
                .reveal_settled => |result| {
                    if (!self.owns(result.read)) return .none;
                    if (result.completed) |now| if (reader_policy.answerShows(result.read.request, now)) {
                        const accepted: Acceptance = .{ .read = result.read };
                        self.reveal = .{ .staged = accepted };
                        return .{ .show_reveal = accepted };
                    };
                    self.reveal = .unavailable;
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
        const read = open.reveal.reading;
        if (case.between) |event| _ = open.update(event);
        const now = open.asked(.feed);
        const effect = open.update(.{ .reveal_settled = .{ .read = read, .completed = if (case.settled == .complete) now else null } });
        try std.testing.expectEqual(case.shows, effect == .show_reveal);
        if (effect == .show_reveal) _ = open.update(.{ .installed = effect.show_reveal });
        const failed = case.settled == .failed or (case.between != null and case.between.? == .message_sent);
        try std.testing.expectEqual(if (failed) Landing.unavailable else Landing.ready, open.landing(.ready, false, null));
    }
}

test "Activity reveal retries search but discards a failed upgrade reading position" {
    const Outcome = enum { landed, missing, no_page, stale, lost, sent, superseded };
    for ([_]bool{ false, true }) |restoring| for (std.enums.values(Outcome)) |outcome| {
        var open: Open = .{};
        _ = open.update(.{ .reveal = 7 });
        _ = open.update(.{ .reader_idle = .{ .covered = false } });
        const read = open.reveal.reading;
        if (outcome == .sent) _ = open.update(.message_sent);
        if (outcome == .superseded) _ = open.update(.{ .reveal = 8 });
        const effect = open.settleReveal(read, .{
            .restoring = restoring,
            .lost = outcome == .lost,
            .retry = outcome == .stale,
            .complete = outcome != .stale,
            .landed = outcome != .missing,
            .has_page = outcome != .no_page,
            .current_request = open.asked(.feed),
        });
        const expected: Open.RevealEffect = switch (outcome) {
            .landed => .{ .install = .{ .read = read } },
            .superseded => .none,
            .sent, .lost => if (restoring) .discard_pin else .none,
            .stale => if (restoring) .discard_pin else .{ .retry = 7 },
            .missing, .no_page => if (restoring) .discard_pin else .unavailable,
        };
        try std.testing.expectEqualDeep(expected, effect);
    };
}

test "late success and failure cannot settle a newer reader even for the same hit" {
    const idle: Open.Event = .{ .reader_idle = .{ .covered = false } };
    for ([_]u64{ 7, 8 }) |replacement| {
        var open: Open = .{};
        _ = open.update(.{ .reveal = 7 });
        _ = open.update(idle);
        const first = open.reveal.reading;
        _ = open.update(.dropped);
        _ = open.update(.{ .reveal = replacement });
        _ = open.update(idle);
        const second = open.reveal.reading;
        for ([_]?Asked{ first.request, null, second.request }) |completion| {
            try std.testing.expect(open.update(.{ .reveal_settled = .{ .read = first, .completed = completion } }) == .none);
            try std.testing.expectEqual(Landing.waiting, open.landing(.ready, false, replacement));
        }
        const accepted = open.update(.{ .reveal_settled = .{ .read = second, .completed = second.request } }).show_reveal;
        _ = open.update(.{ .installed = accepted });
        try std.testing.expectEqual(Landing.ready, open.landing(.ready, false, replacement));
    }
}

test "dropping a required hit revokes readiness even after installation" {
    var open: Open = .{};
    _ = open.update(.{ .reveal = 7 });
    const idle: Open.Event = .{ .reader_idle = .{ .covered = false } };
    try std.testing.expectEqual(@as(u64, 7), open.update(idle).reveal);
    const accepted = open.update(.{ .reveal_settled = .{ .read = open.reveal.reading, .completed = open.asked(.feed) } }).show_reveal;
    _ = open.update(.{ .installed = accepted });
    try std.testing.expectEqual(Landing.ready, open.landing(.ready, false, 7));
    _ = open.update(.dropped);
    try std.testing.expectEqual(Landing.unavailable, open.landing(.ready, false, 7));
    try std.testing.expectEqual(Landing.ready, open.landing(.ready, false, null));
    _ = open.update(.{ .installed = accepted });
    try std.testing.expectEqual(Landing.unavailable, open.landing(.ready, false, 7));
}

test "a joined reveal remains pending until installed, superseded or retried" {
    const idle: Open.Event = .{ .reader_idle = .{ .covered = false } };
    var open: Open = .{};
    try std.testing.expectEqual(Landing.permission, open.landing(.waiting, true, null));
    try std.testing.expectEqual(Landing.permission, open.landing(.unavailable, true, 4));
    try std.testing.expectEqual(Landing.unavailable, open.landing(.unavailable, false, null));
    try std.testing.expectEqual(Landing.waiting, open.landing(.waiting, false, null));
    try std.testing.expectEqual(Landing.ready, open.landing(.ready, false, null));
    try std.testing.expectEqual(Landing.unavailable, open.landing(.ready, false, 4));
    try std.testing.expectEqual(Landing.permission, open.landing(.ready, true, 4));
    var stale: Open.Acceptance = undefined;
    for ([_]u64{ 4, 4, 4 }, 0..) |key, index| {
        _ = open.update(.{ .reveal = key });
        try std.testing.expectEqual(Landing.permission, open.landing(.ready, true, key));
        try std.testing.expectEqual(Landing.waiting, open.landing(.ready, false, key));
        try std.testing.expectEqual(key, open.update(idle).reveal);
        const accepted = open.update(.{ .reveal_settled = .{ .read = open.reveal.reading, .completed = open.asked(.feed) } }).show_reveal;
        try std.testing.expectEqual(Landing.waiting, open.landing(.ready, false, key));
        switch (index) {
            0 => stale = accepted,
            1 => {
                _ = open.update(.{ .installation_failed = accepted });
                try std.testing.expectEqual(Landing.unavailable, open.landing(.ready, false, key));
            },
            else => {
                _ = open.update(.{ .installed = stale });
                try std.testing.expectEqual(Landing.waiting, open.landing(.ready, false, key));
                _ = open.update(.{ .installed = accepted });
                try std.testing.expectEqual(Landing.ready, open.landing(.ready, false, key));
                try std.testing.expectEqual(Landing.unavailable, open.landing(.ready, false, 5));
                try std.testing.expectEqual(Landing.permission, open.landing(.ready, true, 5));
            },
        }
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
            .{ .step = .{ .event = .{ .reveal_settled = .{ .read = .{ .key = 3, .request = .{ .place = .feed, .sent = 0, .generation = 1 } }, .completed = null } } }, .effect = .none },
            .{ .step = .{ .idle = false }, .effect = .launch },
            .{ .step = .settled, .effect = .show },
        } },
        .{ .name = "a reveal asked during a reveal's read waits for the reader; the older read does not end it", .steps = &.{
            .{ .step = .{ .event = .{ .reveal = 1 } }, .effect = .none },
            .{ .step = .{ .idle = false }, .effect = .reveal },
            .{ .step = .{ .event = .{ .reveal = 2 } }, .effect = .none },
            .{ .step = .{ .event = .{ .reveal_settled = .{ .read = .{ .key = 1, .request = .{ .place = .feed, .sent = 0, .generation = 1 } }, .completed = .{ .place = .feed, .sent = 0, .generation = 2 } } } }, .effect = .none },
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
        Handoff.start(.list, false, null, 0).?,
        Handoff.start(.chat, false, null, 0).?,
        Handoff.start(.chat, false, "aaaaaa".*, 0).?,
    };
    for (origins) |origin| for ([_]bool{ false, true }) |replace| {
        var state: app_input.State = .{};
        var first = origin;
        try std.testing.expectEqual(Handoff.Effect.reject, Handoff.route(&state, &first, .{ .key = .pane }));
        try std.testing.expectEqual(Handoff.Effect.cancel, Handoff.route(&state, &first, .{ .key = .escape }));
        first = origin;
        try std.testing.expectEqual(Handoff.Effect.reject, Handoff.route(&state, &first, .paste_start));
        try std.testing.expect(state.inPaste() and first.view().show_rejection);
        var next = Handoff.start(.chat, false, "bbbbbb".*, 0).?;
        const pending = if (replace) &next else null;
        for ([_]?*Handoff{ &first, pending }) |current| {
            for ([_]Handoff.Input{ .{ .pointer = true }, .{ .pointer = false }, .{ .key = .overview }, .{ .key = .pane }, .{ .key = .escape }, .{ .key = .exit }, .{ .key = null } }) |input| {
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

test "navigation replaces the visit without losing the original location or reusing a stale ticket" {
    var visits: Visits = .{};
    const a = "aaaaaa".*;
    const b = "bbbbbb".*;
    const goal: Destination = .{ .match = .{ .session = b, .position = 23, .ordinal = 2 } };
    for ([_]Visible{ .chat, .list }) |origin| {
        var pending = Handoff.start(origin, false, a, 0).?;
        visits.request(goal);
        const first = visits.accept(b);
        pending.update(.{ .select = first });
        visits.request(goal);
        pending.update(.{ .select = visits.accept(b) });
        const retry = pending.view().visit.?;
        try std.testing.expect(retry.identity() != first.identity());
        try std.testing.expectEqualDeep(goal, retry.goal);
        pending.update(.{ .select = visits.accept(a) });
        pending.update(.{ .restoring = true });
        const restored = pending.view();
        try std.testing.expectEqual(origin == .list, restored.list == .whole);
        try std.testing.expectEqual(a, restored.resident.?);
        try std.testing.expect(restored.visit.?.matches(a));
        try std.testing.expectEqual(.search, restored.visit.?.requestedFocus());
        try std.testing.expect(restored.visit.?.goal.activity() == null);
        pending.update(.unbound);
        try std.testing.expect(pending.view().resident == null);
        try std.testing.expectEqualDeep(restored.destination_on_cancel, pending.view().destination_on_cancel);
        try std.testing.expectEqual(a, pending.view().destination_on_cancel.chat);
        pending.update(.{ .restoring = false });
        const expected: @FieldType(Visit, "focus") = if (origin == .list) .list else .chat;
        try std.testing.expectEqual(expected, pending.view().visit.?.requestedFocus());
        visits.request(null);
        try std.testing.expect(visits.bind(restored.visit.?, &a) == null);
    }
}

pub const Projection = struct {
    const Frame = enum { held, permission, publish };
    const Controls = enum { none, permission, search, retry };
    pub const Surface = enum { none, retained, chat, list, search, permission };
    const Prepared = struct { ticket: u64, result: Landing };
    const Event = union(enum) {
        revoke,
        prepare: Landing,
        drawn: struct { result: Landing, surface: Surface },
    };
    resident: ?u64 = null,
    prepared: ?Prepared = null,
    controls: Controls = .none,

    pub fn update(self: *Projection, handoff: *Handoff, change: VisitEvent) void {
        handoff.update(change);
        switch (change) {
            .bound => |binding| self.resident = binding.identity(),
            .unbound => self.resident = null,
            .select, .restoring => {},
        }
        self.revoke();
    }

    fn targetTicket(handoff: Handoff) ?u64 {
        const target = handoff.view().visit orelse return null;
        return target.identity();
    }

    pub fn matches(self: Projection, handoff: Handoff) bool {
        const ticket = targetTicket(handoff) orelse return false;
        return self.resident == ticket;
    }

    pub fn revoke(self: *Projection) void {
        _ = self.step(null, .revoke);
    }

    pub fn prepare(self: *Projection, handoff: Handoff, input: @import("app_input.zig").State, result: Landing) void {
        _ = self.step(handoff, if (input.onMain() and !input.inPaste()) .{ .prepare = result } else .revoke);
    }

    pub fn drawn(self: *Projection, handoff: Handoff, input: @import("app_input.zig").State, result: Landing, surface: Surface) bool {
        if (!input.onMain() or input.inPaste()) {
            self.revoke();
            return false;
        }
        const focused = switch (surface) {
            .chat => input.mainFocused(),
            .search, .list => input.listFocused(),
            .none, .permission, .retained => true,
        };
        return self.step(handoff, .{ .drawn = .{ .result = result, .surface = if (focused) surface else .none } });
    }

    fn step(self: *Projection, handoff: ?Handoff, event: Event) bool {
        const previous = self.prepared;
        self.prepared = null;
        self.controls = .none;
        const pending = handoff orelse return false;
        const target = pending.view().visit orelse return false;
        const ticket = target.identity();
        switch (event) {
            .revoke => {},
            .prepare => |result| {
                if (result == .waiting or self.matches(pending)) self.prepared = .{ .ticket = ticket, .result = result };
            },
            .drawn => |draw| {
                const candidate = previous orelse return false;
                if (candidate.ticket != ticket or candidate.result != draw.result) return false;
                if (draw.result != .waiting and !self.matches(pending)) return false;
                self.controls = switch (draw.result) {
                    .ready => return switch (target.requestedFocus()) {
                        .chat => draw.surface == .chat,
                        .search => draw.surface == .search,
                        .list => draw.surface == .list,
                    },
                    .permission => if (draw.surface == .permission) .permission else .none,
                    .unavailable => switch (draw.surface) {
                        .retained, .list, .search => .retry,
                        .none, .permission, .chat => .none,
                    },
                    .waiting => if (draw.surface == .search and wantsSearch(pending.view())) .search else .none,
                };
            },
        }
        return false;
    }

    pub fn showing(self: Projection) Frame {
        const pending = self.prepared orelse return if (self.controls == .permission) .permission else .held;
        return switch (pending.result) {
            .waiting, .unavailable => .held,
            .permission => .permission,
            .ready => .publish,
        };
    }

    pub fn holdsList(self: Projection, handoff: Handoff, wide: bool) bool {
        if (self.showing() != .held) return false;
        const origin = handoff.view();
        return origin.list == .whole or (!wide and wantsSearch(origin));
    }

    fn wantsSearch(origin: Handoff.View) bool {
        const target = origin.visit orelse return false;
        return target.requestedFocus() == .search;
    }

    pub fn allowed(self: Projection, result: Landing) Controls {
        return switch (self.controls) {
            .permission => if (result == .permission) .permission else .none,
            .retry => if (result == .unavailable) .retry else .none,
            .search, .none => self.controls,
        };
    }
};

test "navigation projection interleaves retarget and rejected paste with every prepared and drawn result" {
    const Interruption = enum { none, retarget, paste_before, paste_during, paste_retarget, covered, failed_draw };
    for (std.enums.values(Landing)) |before| for (std.enums.values(Landing)) |after| for (std.enums.values(Interruption)) |interruption| {
        var input: @import("app_input.zig").State = .{};
        var visits: Visits = .{};
        var handoff = Handoff.start(.chat, false, "aaaaaa".*, 0).?;
        var projection: Projection = .{};
        const first = visits.accept("bbbbbb".*);
        projection.update(&handoff, .{ .select = first });
        projection.update(&handoff, .{ .bound = visits.bind(first, "bbbbbb").? });
        projection.update(&handoff, .{ .restoring = true });
        input.area = .list;
        if (interruption == .paste_before) try std.testing.expectEqual(.reject, Handoff.route(&input, &handoff, .paste_start));
        projection.prepare(handoff, input, before);
        try std.testing.expectEqual(.none, projection.allowed(before));
        switch (interruption) {
            .none => {},
            .retarget, .paste_retarget => {
                if (interruption == .paste_retarget) try std.testing.expectEqual(.reject, Handoff.route(&input, &handoff, .paste_start));
                const next = visits.accept("bbbbbb".*);
                projection.update(&handoff, .{ .select = next });
                try std.testing.expect(!projection.matches(handoff));
                projection.update(&handoff, .{ .bound = visits.bind(next, "bbbbbb").? });
                if (interruption == .paste_retarget) {
                    projection.prepare(handoff, input, after);
                    try std.testing.expectEqual(.ignore, Handoff.route(&input, &handoff, .{ .key = .overview }));
                    try std.testing.expectEqual(.drain, Handoff.route(&input, &handoff, .paste_end));
                }
            },
            .paste_before => try std.testing.expectEqual(.drain, Handoff.route(&input, &handoff, .paste_end)),
            .paste_during => try std.testing.expectEqual(.reject, Handoff.route(&input, &handoff, .paste_start)),
            .covered => input.layer = .settings,
            .failed_draw => projection.revoke(),
        }
        const matched = interruption == .none and before == after;
        const surface: Projection.Surface = switch (after) {
            .ready, .waiting => .search,
            .unavailable => .retained,
            .permission => .permission,
        };
        try std.testing.expectEqual(matched and after == .ready, projection.drawn(handoff, input, after, surface));
        const expected: Projection.Controls = if (!matched) .none else switch (after) {
            .permission => .permission,
            .waiting => .search,
            .unavailable => .retry,
            .ready => .none,
        };
        try std.testing.expectEqual(expected, projection.allowed(after));
        if (input.inPaste()) try std.testing.expectEqual(.drain, Handoff.route(&input, &handoff, .paste_end));
        input.layer = .main;
        projection.update(&handoff, .{ .restoring = false });
        input.area = .main;
        projection.prepare(handoff, input, .ready);
        try std.testing.expect(projection.drawn(handoff, input, .ready, .chat));
    };
}

test "navigation binds only the current resident and rejects delayed restoration to the same chat" {
    const a = "aaaaaa".*;
    const b = "bbbbbb".*;
    var visits: Visits = .{};
    for ([_][6]u8{ a, b }) |source| for ([_][6]u8{ a, b }) |destination| {
        const previous = visits.accept(source);
        const restoration = visits.accept(source);
        visits.request(.{ .match = .{ .session = destination, .position = 11, .ordinal = 2 } });
        const hit = visits.accept(destination);
        for ([_][6]u8{ a, b }) |resident| {
            try std.testing.expect(visits.bind(previous, &resident) == null);
            try std.testing.expect(visits.bind(restoration, &resident) == null);
            const current = visits.bind(hit, &resident);
            try std.testing.expectEqual(std.mem.eql(u8, &resident, &destination), current != null);
        }
        const retry = visits.retry(hit);
        try std.testing.expect(visits.bind(hit, &destination) == null);
        try std.testing.expectEqual(retry.identity(), visits.bind(retry, &destination).?.identity());
    };
}

test "navigation projection requires the requested live surface and permits Search before binding" {
    const ui = @import("app_input.zig");
    var handoff = Handoff.start(.chat, false, "aaaaaa".*, 0).?;
    var visits: Visits = .{};
    var projection: Projection = .{};
    var input: ui.State = .{};
    projection.prepare(handoff, input, .ready);
    try std.testing.expect(!projection.drawn(handoff, input, .ready, .chat));
    const target = visits.accept("aaaaaa".*);
    projection.update(&handoff, .{ .select = target });
    projection.update(&handoff, .{ .restoring = true });
    _ = ui.step(&input, .{}, .focus_search);
    projection.prepare(handoff, input, .waiting);
    try std.testing.expect(projection.holdsList(handoff, false));
    try std.testing.expect(!projection.drawn(handoff, input, .waiting, .search));
    try std.testing.expectEqual(.search, projection.allowed(.waiting));
    projection.prepare(handoff, input, .ready);
    try std.testing.expect(!projection.drawn(handoff, input, .ready, .search));
    projection.update(&handoff, .{ .bound = visits.bind(target, "aaaaaa").? });
    for ([_]bool{ true, false }) |search| {
        projection.update(&handoff, .{ .restoring = search });
        for ([_]bool{ false, true }) |list| for (std.enums.values(Projection.Surface)) |surface| {
            _ = ui.step(&input, .{}, if (list) .focus_search else .focus_input);
            projection.prepare(handoff, input, .ready);
            const expected = if (search) list and surface == .search else !list and surface == .chat;
            try std.testing.expectEqual(expected, projection.drawn(handoff, input, .ready, surface));
        };
    }
}

test "navigation a visible recovery notice grants retry even after Search takes sidebar focus" {
    const ui = @import("app_input.zig");
    var handoff = Handoff.start(.chat, false, "aaaaaa".*, 0).?;
    var visits: Visits = .{};
    var projection: Projection = .{};
    var input: ui.State = .{};
    visits.request(.{ .match = .{ .session = "bbbbbb".*, .position = 13, .ordinal = 7 } });
    const visit = visits.accept("bbbbbb".*);
    projection.update(&handoff, .{ .select = visit });
    projection.update(&handoff, .{ .bound = visits.bind(visit, "bbbbbb").? });
    for ([_]Projection.Surface{ .retained, .search, .list }) |surface| {
        if (surface != .retained) {
            _ = ui.step(&input, .{ .wide = true, .session_open = true }, .{ .mouse = .list_click });
            try std.testing.expect(input.listFocused());
        }
        projection.prepare(handoff, input, .unavailable);
        try std.testing.expect(!projection.drawn(handoff, input, .unavailable, surface));
        try std.testing.expectEqual(.retry, projection.allowed(.unavailable));
        try std.testing.expectEqual(.none, projection.allowed(.waiting));
    }
}
