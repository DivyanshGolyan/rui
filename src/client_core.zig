const std = @import("std");
const overview = @import("overview_view.zig");
const chat = @import("chat_core.zig");
const input = @import("app_input.zig");
const visits = @import("chat_open.zig");
const Follow = @import("session_follow.zig").Follow;
const departure = @import("session_departure.zig");
const upgrade = @import("session_upgrade.zig");
const host_link = @import("host_link.zig");
const session_id = @import("session_id.zig");
const submission = @import("submission_core.zig");
const original_state = @import("submission_state.zig");
const Original = submission.Core(@import("draft_loan.zig").Handle);
const Reference = overview.Reference;

pub const Change = struct {
    effects: overview.Effects,
    supersede_search: bool,
    cancel_open: bool,
    release_host: bool,
};

pub const Connection = overview.State.ChatConnection;

pub const Chat = struct {
    state: *const chat.State,
    busy: bool,
    held: bool,
    demand: chat.Demand,
    recall: @import("draft_recall.zig").Recall = .{},
    can_install: bool = true,

    fn contribute(self: Chat, viewer: *const overview.State, now: Clock, result: *Schedule) void {
        if (viewer.conversing == null or self.busy or self.held) return;
        const feed = self.state.feedState(self.demand, now.awake_ns, viewer.chatReads());
        if (self.state.readDeadline(feed, self.recall, self.can_install)) |due| result.wake(due -| now.awake_ns);
    }

    pub fn attach(state: *const overview.State, reader: *chat.State) void {
        reader.update(.{ .bound = .{ .resident = state.resident_visit } });
    }

    pub fn bind(state: *const overview.State, reader: *chat.State, follow: *Follow, placement: overview.Opening.Placement) void {
        if (placement.clear_return) follow.return_to = null;
        reader.update(.{ .bound = .{ .resident = state.resident_visit, .selection = placement.binding.identity() } });
        if (placement.reveal) |activity| reader.update(.{ .reveal = .{ .position = activity.position, .ordinal = activity.ordinal } });
    }

    pub fn started(state: *overview.State, reader: *chat.State, reference: ?Reference, purpose: chat.Purpose) chat.Read {
        const current = reference != null and std.meta.eql(reference, state.conversing) and state.resident_visit == reader.visit.resident;
        const owed = if (current and chat.Read.answersOwed(reader, purpose)) state.takeChatRead() else null;
        return chat.Read.start(reader, purpose, if (owed) |read| read.instance else state.read_instance, if (owed) |read| read.ticket else null);
    }

    pub fn archive(state: *const overview.State, reference: Reference) @import("chat_info_save.zig").SaveState {
        return switch (overview.requestStatus(state, .archive, reference) orelse return .idle) {
            .pending => .pending,
            .done, .accepted => .saved,
            .failed, .unknown, .not_sent => .failed,
        };
    }
};

const ns_per_ms = 1_000_000;

pub const Clock = struct {
    wall_ms: u64,
    awake_ns: i96,
    ordinary_queued: bool = false,
    layer: input.State = .{},
    release_ms: ?u64 = null,
    settings_s: ?u64 = null,

    fn paused(self: Clock, state: *const overview.State) bool {
        return state.hasLeft() or self.layer.firstRunSignIn(state.defaultChoice() != null);
    }
};

pub const Schedule = struct {
    interest: host_link.Interest,
    tick: bool = false,
    wait_ns: ?u64 = null,

    fn wake(self: *Schedule, remaining: i128) void {
        const ns: u64 = @intCast(std.math.clamp(remaining, 0, std.math.maxInt(u64)));
        self.wait_ns = @min(self.wait_ns orelse ns, ns);
    }

    pub fn plan(state: *const overview.State, now: Clock, active: ?Chat) Schedule {
        if (now.paused(state)) return .{ .interest = .{} };
        var result: Schedule = .{ .interest = state.interest() };
        if (now.release_ms) |due| result.wake(@as(i128, due) * ns_per_ms - now.awake_ns);
        if (now.settings_s) |due| result.wake((@as(i128, due) * 1000 - now.wall_ms) * ns_per_ms);
        if (state.upgrading()) return result;
        if (state.wakeAt()) |at| {
            result.tick = at <= now.wall_ms;
            result.wake(@as(i96, at -| now.wall_ms) * ns_per_ms);
        }
        if (state.models.refresh.deadline(now.ordinary_queued)) |due| result.wake(due -| now.awake_ns);
        if (state.search) |search| if (search.deadline()) |at| {
            result.wake(@as(i96, at -| now.wall_ms) * ns_per_ms);
        };
        if (state.upgradeBlocks()) return result;
        if (active) |attached| attached.contribute(state, now, &result);
        return result;
    }
};

pub const Service = struct {
    mode: overview.PendingMode,
    answered: bool = false,
    checked: bool = false,

    pub const Effect = union(enum) {
        done,
        answer,
        tick: u64,
        upgrade,
        dispatch: overview.PendingMode,
    };

    pub fn next(self: *Service, state: *const overview.State, complete: bool, now: Clock, active: ?Chat) Effect {
        if (now.paused(state)) return .done;
        const ready = complete and !self.answered;
        if (self.mode == .all and ready) return self.answer();
        if (state.upgrading()) return .upgrade;
        if (!self.checked) {
            self.checked = true;
            if (Schedule.plan(state, now, active).tick) return .{ .tick = now.wall_ms };
        }
        if (ready) return self.answer();
        return .{ .dispatch = self.mode };
    }

    fn answer(self: *Service) Effect {
        self.answered = true;
        return .answer;
    }
};

pub const Activation = struct {
    event: overview.SignedIn,
    restore: enum { settings, main },
    first_run: bool,
    switch_store: bool,
};

pub const Composer = union(enum) { kept, fresh: ?overview.Default };

pub const Next = union(enum) {
    leave,
    upgrade_ended: upgrade.Outcome,
    open: overview.Opening.Destination,
    open_settings,
    open_search,
    choose_startup_model: overview.Provider,
    compose: Composer,
    focus_chat,
    new_session,
};

pub const Dispatch = struct {
    remaining: []const overview.Effect,
    destination: ?Next = null,

    pub fn take(self: *Dispatch) ?overview.Effect {
        while (self.remaining.len != 0) {
            const effect = self.remaining[0];
            self.remaining = self.remaining[1..];
            self.destination = switch (effect) {
                .open_settings => .open_settings,
                .open_search => .open_search,
                .choose_startup_model => |provider| .{ .choose_startup_model = provider },
                .compose => |binding| .{ .compose = .{ .fresh = binding } },
                .compose_kept => .{ .compose = .kept },
                .focus_chat => .focus_chat,
                .new_session => .new_session,
                .open => |value| .{ .open = value },
                .exit => {
                    self.remaining = &.{};
                    self.destination = .leave;
                    return null;
                },
                .drop_prospect, .list, .continue_list, .read_host, .link, .read_first_lines, .read_archived, .stop, .stop_action, .cancel_upgrade, .archive, .pin, .list_models => return effect,
            };
        }
        return null;
    }

    pub fn update(gpa: std.mem.Allocator, state: *overview.State, event: overview.Event) error{OutOfMemory}!Change {
        const held = state.holdsHost();
        const effects = try overview.stepWithAllocator(gpa, state, event);
        return .{
            .effects = effects,
            .supersede_search = state.upgrading(),
            .cancel_open = state.upgrading() or state.hasLeft(),
            .release_host = held and !state.holdsHost(),
        };
    }
};

pub const Surface = struct {
    switching: bool,
    attached: bool,
    resident: bool,
    draft: bool,
    list_focused: bool,
};

pub const Navigation = struct {
    destination: Next,
    supersede_search: bool = false,
    cancel_open: bool = false,
    show_main: bool = false,

    pub fn plan(next: Next, surface: Surface) ?Navigation {
        if (next == .new_session and !surface.resident) return null;
        var result: Navigation = .{ .destination = next };
        switch (next) {
            .open_search, .upgrade_ended => {},
            .open_settings => result.cancel_open = !surface.switching,
            .choose_startup_model => {
                result.supersede_search = true;
                result.cancel_open = !surface.switching;
                if (surface.draft) result.destination = .focus_chat;
            },
            .focus_chat => result.supersede_search = true,
            .open => {
                result.supersede_search = true;
                result.show_main = !surface.attached or !surface.list_focused;
            },
            .compose, .new_session => {
                result.supersede_search = true;
                result.cancel_open = !surface.resident;
                result.show_main = true;
                if (next == .compose and surface.attached) result.destination = .focus_chat;
            },
            .leave => {
                result.supersede_search = true;
                result.cancel_open = true;
            },
        }
        return result;
    }

    pub fn signedIn(layer: input.State, first_run: bool, same_store: bool, event: overview.SignedIn) Activation {
        const settings = layer.settingsOpen();
        return .{
            .event = .{ .at_s = event.at_s, .default_failed = event.default_failed, .binding = if (settings) null else event.binding },
            .restore = if (settings) .settings else .main,
            .first_run = !settings and first_run,
            .switch_store = !same_store,
        };
    }

    pub fn canInstall(layer: input.State, resident_matches: bool) bool {
        return layer.onMain() and !layer.inPaste() and resident_matches;
    }
};

pub const Draft = enum { none, prospect, session };

pub const Leaving = struct {
    prospective: bool,
    empty: bool,
    keeps_prospect: bool,
    keeps_session: bool,
    approval: bool,
    command: bool,

    pub fn keep(self: Leaving) Draft {
        if (self.prospective) return if (self.keeps_prospect) .prospect else .none;
        return if (self.keeps_session) .session else .none;
    }

    pub fn ask(presence: *departure.Presence, request: departure.Presence.Ask, current: []const u8, peer: ?Reference, sent: Original.Facts, facts: Leaving) Leave {
        if (request == .follow) {
            const id = peer orelse return .ignored;
            if (!session_id.valid(&id) or std.mem.eql(u8, &id, current)) return .ignored;
        }
        const first = facts.prospective and sent.view != null;
        return switch (presence.update(request, .{
            .held = if (sent.view) |held| held.state else null,
            .published = !first and sent.published,
            .draft_empty = !first and (facts.empty or facts.keep() != .none),
            .action = facts.approval,
            .command = facts.command,
        })) {
            .ignored => .ignored,
            .stay => |why| .{ .stay = why },
            .leave => .{ .leave = if (request == .follow) peer else null },
        };
    }

    pub fn returning(settled: departure.Settled, sent: Original.Facts, diagnostic: bool, room: bool) Return {
        const plan = departure.exit(settled, .detached, .{});
        if (plan.failure) |err| return .{ .back = .{ .ended = err } };
        if (diagnostic) return .{ .back = .{ .ended = .detached } };
        const rejected = if (sent.view) |held| held.state == .rejected else false;
        const recovery: original_state.Recovery = if (!rejected and sent.view != null) sent.recovery else .none;
        if (recovery != .none and !room) return .{ .back = .{ .ended = .detached } };
        return .{ .discard = rejected, .back = .{ .overview = recovery } };
    }
};

pub const Leave = union(enum) { ignored, stay: []const u8, leave: ?Reference };

pub const Back = union(enum) {
    overview: original_state.Recovery,
    ended: anyerror!departure.Outcome,
};

pub const Return = struct { discard: bool = false, back: Back };

pub const Handoff = struct {
    hold: enum { begin, keep, end },
    next: union(enum) { none, create, open: Reference, follow: Reference } = .none,

    pub fn opening(state: *overview.State, links: *Follow, change: overview.Opening.Change, surface: overview.Opening.Facts) overview.Opening.Decision {
        var facts = surface;
        facts.peer_pending = links.pending != null;
        facts.return_to = links.return_to;
        const decision = state.stepOpening(change, facts);
        if (decision.clear_return) links.return_to = null;
        return decision;
    }

    pub fn cancel(links: *Follow, held: ?visits.Handoff.View, current: ?Reference, searching: bool) overview.Opening.Cancellation {
        const decision = overview.Opening.cancelDestination(held, current, searching);
        if (decision == .restore) links.* = .{ .return_to = decision.restore.return_to };
        return decision;
    }

    pub fn action(self: Handoff) ?overview.Event {
        return switch (self.next) {
            .none => null,
            .open => |reference| .{ .open = reference },
            .follow => |reference| .{ .follow = reference },
            .create => .{ .clicked = .{ .target = .new_session } },
        };
    }

    pub fn after(links: *Follow, outcome: departure.Outcome, from: ?Reference, switching: ?visits.Handoff.View, presented: bool) Handoff {
        if (outcome != .returned) {
            links.* = .{};
            return .{ .hold = .end, .next = if (outcome == .new_session) .create else .none };
        }
        const source = if (switching) |held| overview.Opening.returnTo(held) else from;
        const target = links.next(source) orelse return .{ .hold = .end };
        const hold = presented or switching != null;
        return .{
            .hold = if (presented) .begin else if (hold) .keep else .end,
            .next = if (hold) .{ .follow = target } else .{ .open = target },
        };
    }
};

fn activeChat(state: *const chat.State) Chat {
    return .{ .state = state, .busy = false, .held = false, .demand = .{ .viewport = .{ .at_end = true } } };
}

fn testWork(state: *chat.State, original: *Original, offer: u64) void {
    var work = @import("session_work.zig").Work.idle;
    work.actions = .{ .retry_offer = offer, .stop = true };
    work.turn = 7;
    const read = chat.Read.start(state, .{ .feed = .opening }, null, null);
    _ = read.complete(state, .{
        .report = .{ .end = .complete },
        .watch = .{},
        .presentation = .{ .asked = .{ .place = .feed, .sent = 0, .generation = 0 }, .restoring = false, .landed = false },
    }).?;
    _ = state.receive(original, read, .{ .landed = .{
        .snapshot = .{ .at_end = true },
        .work = .{ .work = work },
        .calls = .{},
        .scan = .{
            .asked = (@import("feed_reads.zig").Policy(@import("feed_reads.zig").PageKey).Cycle{}).page(),
            .position = offer,
            .ordinal = null,
            .end = null,
            .now_ns = 10,
            .status_owed = false,
            .tools_shown = false,
            .tools_received = false,
        },
    } });
}

test "client_core two viewers of the same Session isolate visits, stale pages, retry targets and departure" {
    const gpa = std.testing.allocator;
    const storage = try overview.Storage.create(gpa);
    defer storage.destroy(gpa);
    const second = try overview.Storage.create(gpa);
    defer second.destroy(gpa);
    var left: overview.State = undefined;
    var right: overview.State = undefined;
    left.init(storage, .{ .home = "" });
    right.init(second, .{ .home = "" });
    const session: Reference = "k7m2qx".*;
    const other: Reference = "m3n4p5".*;
    const now: Clock = .{ .wall_ms = 5000, .awake_ns = 10 };
    var reader: chat.State = .{};
    var peer: chat.State = .{};
    var original: Original = .{ .destination = .{ .existing = &session } };
    var separate: Original = .{ .destination = .{ .existing = &session } };
    for ([_]*overview.State{ &left, &right }) |viewer| {
        _ = try Dispatch.update(gpa, viewer, .{ .conversation = session });
        const work = Schedule.plan(viewer, now, null);
        try std.testing.expect(work.interest.list);
        try std.testing.expectEqual(1, work.interest.chats.len);
        try std.testing.expectEqualStrings(&session, &work.interest.chats.items[0]);
    }
    Chat.attach(&left, &reader);
    Chat.attach(&right, &peer);
    testWork(&reader, &original, 91);
    testWork(&peer, &separate, 91);
    const offered = reader.status().composer(original.facts(), .{}).view();
    const before = Schedule.plan(&right, now, activeChat(&peer));
    const page = Chat.started(&left, &reader, session, .{ .feed = .scan });
    _ = try Dispatch.update(gpa, &left, .{ .conversation = other });
    try std.testing.expectEqualStrings(&other, &Schedule.plan(&left, now, null).interest.chats.items[0]);
    try std.testing.expect(left.chatConnection(session).pacing == .own);
    _ = try Dispatch.update(gpa, &left, .{ .conversation = session });
    var links: Follow = .{};
    const selection = Handoff.opening(&left, &links, .{ .request = .{ .reference = session } }, .{ .current = session, .attached = true }).selection.?;
    const placement = left.bindVisit(selection.visit, &session, false).?;
    Chat.bind(&left, &reader, &links, placement);
    const result = page.complete(&reader, .{
        .report = .{ .end = .complete },
        .watch = .{ .instance = @splat(2) },
        .presentation = .{ .asked = .{ .place = .feed, .sent = 0, .generation = 0 }, .restoring = false, .landed = false },
    }).?;
    try std.testing.expect(result.applied == .none and result.plan.retry);
    try std.testing.expectEqual(91, reader.view(original.facts(), true).cursor.position);
    testWork(&reader, &original, 92);
    const current = reader.status().composer(original.facts(), .{});
    try std.testing.expectEqual(92, current.view().retry.?.offer);
    try std.testing.expectEqual(91, current.step(.{ .retry = offered.retry.?.offer }).submit.session_retry);
    var approval: @import("ActionConsent.zig") = .{};
    approval.apply(.{ .adopt = .{ .action = 19, .complete = false } });
    try std.testing.expect(approval.choose(.{ .action = 19, .choice = .deny }) == null);
    try std.testing.expect(approval.draw());
    const gated = reader.status().composer(original.facts(), .{ .approvals = approval.offers() });
    try std.testing.expect(gated.step(.{ .retry = offered.retry.?.offer }) == .nothing);
    try std.testing.expect(approval.choose(.{ .action = 19, .choice = .allow_once }).? == .preview_limit);
    const denied = approval.choose(.{ .action = 19, .choice = .deny }).?;
    try std.testing.expectEqual(19, gated.step(.{ .approval = denied }).submit.decision.action);
    try std.testing.expect(reader.view(original.facts(), true).work.stoppable());
    _ = try Dispatch.update(gpa, &left, .leave);
    const closed = Schedule.plan(&left, now, null);
    try std.testing.expect(!closed.interest.list and closed.interest.chats.len == 0 and closed.wait_ns == null);
    for (0..3) |_| {
        const still = Schedule.plan(&right, now, activeChat(&peer));
        try std.testing.expectEqual(before.wait_ns, still.wait_ns);
        try std.testing.expectEqual(1, still.interest.chats.len);
        try std.testing.expectEqualStrings(&session, &still.interest.chats.items[0]);
        try std.testing.expectEqual(91, peer.status().composer(separate.facts(), .{}).view().retry.?.offer);
    }
}

test "client_core a late receipt wins over recovery and leaving preserves an unresolved original" {
    const held: @import("draft_loan.zig").Handle = .{ .generation = 1, .serial = 2 };
    const next: @import("draft_loan.zig").Handle = .{ .generation = 1, .serial = 3 };
    const key: [36]u8 = @splat('K');
    for ([_]bool{ false, true }) |late| {
        var original: Original = .{ .destination = .{ .existing = "k7m2qx" } };
        var reader: chat.State = .{};
        reader.update(.draft);
        const message = reader.status().composer(original.facts(), .{}).step(.{ .message = .{ .loan = held, .first = null, .defaults_revision = null } });
        _ = try original.step(.{ .begin = .{ .intent = message.submit, .before = reader.view(original.facts(), false).before_send } });
        const launch = (try original.step(.{ .reserved = key })).launch.?;
        for (0..2) |_| {
            _ = try original.step(.{ .recover = &key });
            try std.testing.expect((try original.step(.busy)).launch == null);
        }
        const receipt: submission.Joined = .{
            .attempt = launch.attempt,
            .capture = .published,
            .sealed = true,
            .result = if (late) .{ .answer = .{ .replayed = false, .result = .{ .accepted = .{ .message = .{ .admission = 3 } } } }, .session = "k7m2qx", .store = .{} } else error.ConnectionResetByPeer,
        };
        const answer = try original.step(.{ .joined = receipt });
        const retry = try original.step(.idle);
        try std.testing.expectEqual(!late, retry.launch != null);
        if (late) {
            try std.testing.expectEqualDeep(held, answer.release.?);
        } else {
            try std.testing.expectEqualStrings("k7m2qx", retry.launch.?.reference);
            try std.testing.expectEqual(key, retry.launch.?.attempt.key);
            try std.testing.expectEqualDeep(held, retry.launch.?.intent.message);
            const typed = reader.status().composer(original.facts(), .{}).step(.{ .message = .{ .loan = next, .first = null, .defaults_revision = null } });
            try std.testing.expectEqualDeep(next, typed.restore);
            _ = try original.step(.{ .joined = .{ .attempt = retry.launch.?.attempt, .result = error.Cancelled, .sealed = true } });
            const finished: departure.Settled = .{ .restored = {}, .reader = .absent, .admission_error = null };
            try std.testing.expectEqual(key, Leaving.returning(finished, original.facts(), false, true).back.overview.saved.original.key);
            try std.testing.expect(try Leaving.returning(finished, original.facts(), false, false).back.ended == .detached);
        }
        try std.testing.expect((try original.step(.idle)).launch == null);
    }
}

test "client_core only the current search target can be bound, staged and installed over the main view" {
    const search_core = @import("overview_search.zig");
    var search: search_core.Search = .{};
    defer search.deinit(std.testing.allocator);
    const session: Reference = "k7m2qx".*;
    const row: search_core.Row = .{ .target = .{ .session = session, .position = 15, .ordinal = 2 }, .kind = .call, .label = null, .snippet = try .from("tool"), .archived = false };
    _ = search.step(.{ .open = false });
    _ = search.step(.{ .typed = .{ .text = "too", .cursor = 3 } });
    const previous = search.step(.take_work).work.?;
    _ = search.step(.{ .typed = .{ .text = "tool", .cursor = 4 } });
    const latest = search.step(.take_work).work.?;
    const page: search_core.Page = .{ .rows = &.{row}, .next = null, .catching_up = false };
    try std.testing.expect(search.step(.{ .answered = .{ .work = latest, .answer = .{ .ready = page } } }).accepted);
    const storage = try overview.Storage.create(std.testing.allocator);
    defer storage.destroy(std.testing.allocator);
    var viewer: overview.State = undefined;
    viewer.init(storage, .{ .home = "" });
    const now: Clock = .{ .wall_ms = 5000, .awake_ns = 10 };
    try overview.testPolling(&viewer, now.wall_ms, .{ .instance = @splat(3), .started_at = 1, .slots = 2, .slots_in_use = 0 });
    _ = try Dispatch.update(std.testing.allocator, &viewer, .{ .conversation = session });
    viewer.search = &search;
    const click = try Dispatch.update(std.testing.allocator, &viewer, .{ .clicked = .{ .target = .{ .search_result = .{ .generation = latest.generation, .target = row.target } } } });
    try std.testing.expect(click.effects.follow_search);
    try std.testing.expect(!search.step(.{ .answered = .{ .work = previous, .answer = .failed } }).accepted);
    const activate: overview.Event = .{ .activate_search = .{ .layer = .{}, .presented = true, .switching = false } };
    const chosen = try Dispatch.update(std.testing.allocator, &viewer, activate);
    var run: Dispatch = .{ .remaining = chosen.effects.slice() };
    while (run.take()) |_| {}
    const target = run.destination.?.open;
    try std.testing.expectEqualDeep(row.target, target.landing.?.match);
    const repeated = try Dispatch.update(std.testing.allocator, &viewer, activate);
    var again: Dispatch = .{ .remaining = repeated.effects.slice() };
    while (again.take()) |_| {}
    try std.testing.expect(again.destination == null);
    var links: Follow = .{};
    var reader: chat.State = .{};
    Chat.attach(&viewer, &reader);
    var original: Original = .{ .destination = .{ .existing = &session } };
    testWork(&reader, &original, 91);
    const owed = viewer.takeChatRead().?;
    _ = try Dispatch.update(std.testing.allocator, &viewer, .{ .conversed = .{ .reference = session, .work = .idle, .input = .{ .chat_read = .{ .ticket = owed.ticket, .read = true } } } });
    try std.testing.expectEqual(.linked, viewer.chatConnection(session).pacing);
    try std.testing.expect(Schedule.plan(&viewer, now, activeChat(&reader)).wait_ns.? > 0);
    const change: overview.Opening.Change = .{ .request = target };
    const facts: overview.Opening.Facts = .{ .attached = true, .current = session, .presented = .chat };
    const old = viewer.stepOpening(change, facts).selection.?;
    const current = viewer.stepOpening(change, facts).selection.?;
    try std.testing.expect(viewer.bindVisit(old.visit, &session, true) == null);
    Chat.bind(&viewer, &reader, &links, viewer.bindVisit(current.visit, &session, true).?);
    var attached = activeChat(&reader);
    attached.demand.choice_open = true;
    try std.testing.expectEqualDeep(Schedule.plan(&viewer, now, null), Schedule.plan(&viewer, now, attached));
    attached.demand.choice_open = false;
    for (0..2) |_| try std.testing.expectEqual(0, Schedule.plan(&viewer, now, attached).wait_ns.?);
    const launch = reader.next(&attached.recall, 0, reader.feedState(attached.demand, now.awake_ns, viewer.chatReads()), .defer_margin).?;
    try std.testing.expectEqual(15, launch.reveal.position);
    try std.testing.expectEqual(2, launch.reveal.ordinal);
    const read = chat.Read.start(&reader, .reveal, null, null);
    const asked = read.reveal.?.request;
    const watch: chat.Watch = .{ .page = .{ .direction = .forward, .kinds = .visible, .from = null, .started_from = null } };
    const staged = read.complete(&reader, .{
        .report = .{ .end = .complete },
        .watch = watch,
        .presentation = .{ .asked = asked, .restoring = false, .landed = true },
    }).?.reveal.install;
    var layer: input.State = .{};
    _ = input.step(&layer, .{}, .open_settings);
    try std.testing.expect(!Navigation.canInstall(layer, true));
    _ = input.step(&layer, .{}, .show_main);
    _ = layer.framePaste(.forward);
    try std.testing.expect(!Navigation.canInstall(layer, true));
    _ = layer.framePaste(.finish);
    try std.testing.expect(!Navigation.canInstall(layer, false));
    try std.testing.expect(Navigation.canInstall(layer, true));
    attached.can_install = false;
    const waiting = Schedule.plan(&viewer, now, attached);
    try std.testing.expect(waiting.wait_ns.? > 0);
    try std.testing.expectEqualDeep(waiting, Schedule.plan(&viewer, now, null));
    attached.can_install = true;
    try std.testing.expectEqual(0, Schedule.plan(&viewer, now, attached).wait_ns.?);
    const placement: chat.Reveal = .{ .accepted = staged, .read = read, .watch = watch, .asked = launch.reveal, .shown = asked, .restoring = false, .target = launch.reveal, .near = false };
    try std.testing.expectEqual(.install, placement.installation(&reader));
    reader.update(.{ .installation_failed = staged });
    try std.testing.expectEqual(.unavailable, placement.installation(&reader));
}

test "client_core settings retain their edit across a cancelled sign-in and discard a late result" {
    const requests = @import("settings_requests.zig");
    const sign_in = @import("sign_in.zig");
    const landing = @import("sign_in_landing.zig");
    var layer: input.State = .{};
    _ = input.step(&layer, .{}, .open_settings);
    var settings: requests.Requests = .{};
    const caps: requests.Capabilities = .{ .backend = true };
    const save = settings.update(.{ .choose = .{ .revision = 7, .edit = .{ .model = @import("model_picker.zig").Target.init(@import("connection.zig").Name.parse("codex").?, "chosen").? } } }, caps, null).write;
    _ = input.step(&layer, .{}, .open_sign_in);
    var dialog: sign_in.State = .init(.{ .again = .device });
    const start = landing.choose(dialog, .{ .attempt = dialog.attemptNumber(), .page = dialog.current(), .action = .{ .method = .device } }, .{}).ready;
    dialog = start.next;
    const attempt = dialog.attemptNumber();
    const back = landing.choose(dialog, .{ .attempt = attempt, .page = dialog.current(), .action = .back }, .{ .worker = true }).ready;
    try std.testing.expect(back.effect == .cancel);
    dialog = back.next;
    try std.testing.expect(landing.settle(&dialog, .{ .screen = .{ .attempt = attempt, .outcome = .cancelled } }).present.action == .none);
    try std.testing.expect(landing.settle(&dialog, .{ .screen = .{ .attempt = attempt, .outcome = .{ .published = .{ .connection = null, .host = .active, .default_failed = false, .saved = true } } } }) == .retain);
    const restored = Navigation.signedIn(layer, false, true, .{ .at_s = 10, .binding = null, .default_failed = false });
    try std.testing.expectEqual(.settings, restored.restore);
    _ = input.step(&layer, .{}, .close_sign_in);
    try std.testing.expect(layer.settingsOpen() and !layer.signInOpen());
    const refreshed = settings.update(.{ .observed = .{ .ticket = save.origin.ticket, .state = .saved, .startup_open = false } }, caps, null).refresh;
    const reread: requests.Event = .{ .refreshed = .{ .ticket = refreshed.origin.ticket, .failed = false } };
    try std.testing.expectEqualDeep(save.origin, settings.update(reread, caps, null).result.origin);
    try std.testing.expect(settings.update(reread, caps, null) == .none);
}

test "client_core a follow needs draft custody and returns to the original Session just once" {
    const current: Reference = "k7m2qx".*;
    const other: Reference = "m3n4p5".*;
    const original: Original = .{ .destination = .{ .existing = &current } };
    var presence: departure.Presence = .here;
    var facts: Leaving = .{ .prospective = false, .keeps_prospect = false, .keeps_session = false, .approval = false, .command = false, .empty = false };
    try std.testing.expect(Leaving.ask(&presence, .follow, &current, current, original.facts(), facts) == .ignored);
    try std.testing.expect(Leaving.ask(&presence, .follow, &current, other, original.facts(), facts) == .stay);
    facts.keeps_session = true;
    try std.testing.expectEqual(.session, facts.keep());
    const accepted = Leaving.ask(&presence, .follow, &current, other, original.facts(), facts);
    var links: Follow = .{ .pending = accepted.leave };
    try std.testing.expect(Leaving.ask(&presence, .follow, &current, other, original.facts(), facts) == .ignored);
    const first = Handoff.after(&links, presence.leaving, current, null, true);
    try std.testing.expectEqual(.begin, first.hold);
    try std.testing.expectEqual(other, first.next.follow);
    try std.testing.expectEqual(current, Handoff.after(&links, .returned, other, null, true).next.follow);
    try std.testing.expect(Handoff.after(&links, .returned, current, null, true).next == .none);
}

test "client_core a new visit alone can answer an owed scan and schedules no further work after leaving" {
    const gpa = std.testing.allocator;
    const storage = try overview.Storage.create(gpa);
    defer storage.destroy(gpa);
    var state: overview.State = undefined;
    state.init(storage, .{ .home = "" });
    const reference: Reference = "k7m2qx".*;
    const instance: [16]u8 = @splat(3);
    const watch: chat.Watch = .{ .instance = instance };
    const now: Clock = .{ .wall_ms = 5000, .awake_ns = 10 };
    try overview.testPolling(&state, now.wall_ms, .{ .instance = instance, .started_at = 1, .slots = 2, .slots_in_use = 0 });
    var old: chat.State = .{};
    _ = try Dispatch.update(gpa, &state, .{ .conversation = reference });
    Chat.attach(&state, &old);
    for (0..3) |_| {
        _ = try Dispatch.update(gpa, &state, .{ .conversation = null });
        try std.testing.expectEqual(0, Schedule.plan(&state, now, null).interest.chats.len);
        _ = try Dispatch.update(gpa, &state, .{ .conversation = reference });
        var fresh: chat.State = .{};
        Chat.attach(&state, &fresh);
        const scan: chat.Purpose = .{ .feed = .scan };
        for (0..2) |_| {
            try std.testing.expect(state.chatConnection(reference).pacing == .owed);
            try std.testing.expectEqual(1, Schedule.plan(&state, now, activeChat(&fresh)).interest.chats.len);
        }
        const late = Chat.started(&state, &old, reference, scan);
        try std.testing.expect(late.answers == null);
        _ = late.finish(&old, .{ .end = .complete }, watch);
        const wrong = Chat.started(&state, &fresh, "m3n4p5".*, scan);
        try std.testing.expect(wrong.answers == null);
        _ = wrong.finish(&fresh, .{ .end = .complete }, watch);
        const tool = Chat.started(&state, &fresh, reference, .tool);
        try std.testing.expect(tool.answers == null);
        _ = tool.finish(&fresh, .{ .end = .complete }, watch);
        const accepted = Chat.started(&state, &fresh, reference, scan);
        try std.testing.expectEqual(instance, accepted.origin.instance.?);
        try std.testing.expectEqual(.linked, state.chatConnection(reference).pacing);
        try std.testing.expect(accepted.finish(&fresh, .{ .end = .complete }, watch) == .complete);
        try std.testing.expect(accepted.finish(&fresh, .{ .end = .complete }, watch) == .absent);
        _ = try Dispatch.update(gpa, &state, .{ .conversed = .{ .reference = reference, .work = .idle, .input = .{ .chat_read = .{ .ticket = accepted.answers.?, .read = true } } } });
        try std.testing.expectEqual(.linked, state.chatConnection(reference).pacing);
        const idle = Schedule.plan(&state, now, null);
        try std.testing.expect(!idle.tick and idle.wait_ns.? > 0 and idle.wait_ns.? <= 250 * ns_per_ms);
    }
    _ = try Dispatch.update(gpa, &state, .leave);
    const closed = Schedule.plan(&state, now, null);
    try std.testing.expect(closed.wait_ns == null and !closed.interest.list and closed.interest.chats.len == 0);
}

test "client_core the earliest model, search and archive timers wake without a frame or a spurious Host read" {
    const gpa = std.testing.allocator;
    const storage = try overview.Storage.create(gpa);
    defer storage.destroy(gpa);
    var state: overview.State = undefined;
    state.init(storage, .{ .home = "" });
    const instance: [16]u8 = @splat(4);
    const ms = ns_per_ms;
    var now: Clock = .{ .wall_ms = 5000, .awake_ns = 9 * ms };
    try overview.testPolling(&state, now.wall_ms, .{ .instance = instance, .started_at = 1, .slots = 2, .slots_in_use = 0 });
    overview.checkConnection(&state, @import("connection.zig").Name.parse("codex").?);
    try std.testing.expectEqual(0, Schedule.plan(&state, now, null).wait_ns.?);
    const begin = state.modelRefreshOpportunity(now.awake_ns, false).?;
    _ = try Dispatch.update(gpa, &state, .{ .model_refresh = .{
        .work = begin,
        .at_ns = now.awake_ns,
        .reply = .{ .ticket = .{ .instance = instance, .generation = 8 }, .status = .accepted, .cause = .none, .menu = .{ .catalog_refreshing = true } },
    } });
    for (0..2) |_| {
        const wait = Schedule.plan(&state, now, null);
        try std.testing.expect(!wait.tick);
        try std.testing.expectEqual(100 * ms, wait.wait_ns.?);
    }
    now.awake_ns += 99 * ms;
    try std.testing.expectEqual(ms, Schedule.plan(&state, now, null).wait_ns.?);
    try std.testing.expect(state.modelRefreshOpportunity(now.awake_ns, false) == null);
    now.awake_ns += ms;
    now.ordinary_queued = true;
    try std.testing.expect(Schedule.plan(&state, now, null).wait_ns.? > 0);
    now.ordinary_queued = false;
    try std.testing.expectEqual(0, Schedule.plan(&state, now, null).wait_ns.?);
    const observe = state.modelRefreshOpportunity(now.awake_ns, false).?;
    try std.testing.expectEqual(8, observe.observe.ticket.generation);
    var search: @import("overview_search.zig").Search = .{};
    defer search.deinit(gpa);
    state.search = &search;
    _ = search.step(.{ .open = false });
    _ = search.step(.{ .typed = .{ .text = "tool", .cursor = 4 } });
    const work = search.step(.take_work).work.?;
    _ = search.step(.{ .answered = .{ .work = work, .answer = .building, .at_ms = 4060 } });
    try std.testing.expectEqual(60 * ms, Schedule.plan(&state, now, null).wait_ns.?);
    state.archived.retry = .{ .at_ms = now.wall_ms + 25, .failed = true };
    try std.testing.expectEqual(25 * ms, Schedule.plan(&state, now, null).wait_ns.?);
    now.wall_ms += 25;
    try std.testing.expect(Schedule.plan(&state, now, null).tick);
    const fired = try Dispatch.update(gpa, &state, .{ .tick = now.wall_ms });
    for (fired.effects.slice()) |effect| try std.testing.expect(effect != .read_host);
    try std.testing.expectEqual(35 * ms, Schedule.plan(&state, now, null).wait_ns.?);
    now.wall_ms += 35;
    const due = Schedule.plan(&state, now, null);
    try std.testing.expect(!due.tick and due.wait_ns.? == 0);
    try std.testing.expect(search.step(.{ .poll = .{ .busy = false, .upgrading = false, .at_ms = now.wall_ms } }).work != null);
    try std.testing.expect(Schedule.plan(&state, now, null).wait_ns.? > 0);
}

test "client_core navigation retains operations in order and requires a live resident before leaving for a new chat" {
    var dispatch: Dispatch = .{ .remaining = &.{ .open_settings, .drop_prospect, .continue_list, .new_session } };
    try std.testing.expect(dispatch.take().? == .drop_prospect);
    try std.testing.expect(dispatch.take().? == .continue_list);
    try std.testing.expect(dispatch.take() == null);
    var surface: Surface = .{ .resident = false, .attached = false, .switching = false, .list_focused = true, .draft = false };
    try std.testing.expect(Navigation.plan(dispatch.destination.?, surface) == null);
    surface.resident = true;
    surface.attached = true;
    const next = Navigation.plan(dispatch.destination.?, surface).?;
    try std.testing.expect(next.destination == .new_session and next.show_main and next.supersede_search);
    try std.testing.expect(Navigation.plan(.{ .compose = .kept }, surface).?.destination == .focus_chat);
    dispatch = .{ .remaining = &.{ .open_search, .exit, .continue_list } };
    try std.testing.expect(dispatch.take() == null);
    try std.testing.expect(Navigation.plan(dispatch.destination.?, surface).?.cancel_open);
}

test "client_core a turn orders due work around one completion and hands an upgrade exclusive control" {
    const gpa = std.testing.allocator;
    const storage = try overview.Storage.create(gpa);
    defer storage.destroy(gpa);
    var state: overview.State = undefined;
    state.init(storage, .{ .home = "" });
    const now: Clock = .{ .wall_ms = 5000, .awake_ns = 10 };
    try std.testing.expect(Schedule.plan(&state, now, null).tick);
    for ([_]overview.PendingMode{ .all, .lent }) |mode| {
        var turn: Service = .{ .mode = mode };
        if (mode == .all) try std.testing.expect(turn.next(&state, true, now, null) == .answer);
        try std.testing.expectEqual(now.wall_ms, turn.next(&state, true, now, null).tick);
        if (mode == .lent) try std.testing.expect(turn.next(&state, true, now, null) == .answer);
        try std.testing.expectEqual(mode, turn.next(&state, true, now, null).dispatch);
    }
    var turn: Service = .{ .mode = .all };
    try std.testing.expect(turn.next(&state, true, now, null) == .answer);
    const started = try Dispatch.update(gpa, &state, .{ .start_upgrade = .{ .switching = false, .busy = .{} } });
    try std.testing.expect(started.cancel_open and started.supersede_search);
    try std.testing.expect(turn.next(&state, false, now, null) == .upgrade);
    var attached: Service = .{ .mode = .lent };
    try std.testing.expect(attached.next(&state, true, now, null) == .upgrade);
    try std.testing.expect(Schedule.plan(&state, now, null).wait_ns == null);
    _ = try Dispatch.update(gpa, &state, .{ .upgrade = .{ .ended = .{ .how = .cancelled, .outcome = .unchanged } } });
    try std.testing.expect(Schedule.plan(&state, now, null).wait_ns != null);
    _ = try Dispatch.update(gpa, &state, .leave);
    try std.testing.expect(attached.next(&state, false, now, null) == .done);
}

test "client_core a retired viewer keeps one late receipt and never wakes its replacement" {
    const gpa = std.testing.allocator;
    const storage = try overview.Storage.create(gpa);
    defer storage.destroy(gpa);
    var state: overview.State = undefined;
    state.init(storage, .{ .home = "" });
    const now: Clock = .{ .wall_ms = 5000, .awake_ns = 10 };
    const reference: Reference = "k7m2qx".*;
    const instance: [16]u8 = @splat(3);
    try overview.testPolling(&state, now.wall_ms, .{ .instance = instance, .started_at = 1, .slots = 2, .slots_in_use = 0 });
    _ = try Dispatch.update(gpa, &state, .{ .composer_admitted = reference });
    const sent = try Dispatch.update(gpa, &state, .{ .conversed = .{ .reference = reference, .work = .idle, .input = .{ .archive = .active } } });
    var pending: Dispatch = .{ .remaining = sent.effects.slice() };
    const issued = pending.take().?.archive;
    try std.testing.expectEqual(instance, issued.origin.instance.?);
    try std.testing.expectEqual(reference, issued.target.reference);
    try std.testing.expect(Chat.archive(&state, reference) == .pending);
    _ = try Dispatch.update(gpa, &state, .{ .host = .{ .instance = @splat(4), .started_at = 5, .slots = 2, .slots_in_use = 0 } });
    _ = try Dispatch.update(gpa, &state, .{ .conversation = null });
    _ = try Dispatch.update(gpa, &state, .{ .conversation = reference });
    _ = try Dispatch.update(gpa, &state, .leave);
    for ([_]overview.MutationOutcome{ .{ .accepted = "archive-receipt" }, .{ .failed = "duplicate" } }) |outcome| {
        const result = try Dispatch.update(gpa, &state, .{ .mutation = .{ .origin = issued.origin, .outcome = outcome } });
        try std.testing.expect(result.effects.archive_answered == null);
        var dispatch: Dispatch = .{ .remaining = result.effects.slice() };
        try std.testing.expect(dispatch.take() == null and dispatch.destination == null);
        try std.testing.expect(Chat.archive(&state, reference) == .saved);
        const closed = Schedule.plan(&state, now, null);
        try std.testing.expect(!closed.interest.list and closed.interest.chats.len == 0 and closed.wait_ns == null);
    }
    var report: std.Io.Writer.Allocating = .init(gpa);
    defer report.deinit();
    try overview.writeDeparture(&state, null, &report.writer);
    try std.testing.expectEqualStrings("rui: Archive for k7m2qx was accepted and is pending. Check with rui request inspect archive-receipt\n", report.written());
}

test "client_core binding another search hit preserves the current panel's archive result exactly once" {
    const gpa = std.testing.allocator;
    const storage = try overview.Storage.create(gpa);
    defer storage.destroy(gpa);
    var state: overview.State = undefined;
    state.init(storage, .{ .home = "" });
    const reference: Reference = "k7m2qx".*;
    try overview.testPolling(&state, 5000, .{ .instance = @splat(3), .started_at = 1, .slots = 2, .slots_in_use = 0 });
    _ = try Dispatch.update(gpa, &state, .{ .composer_admitted = reference });
    var reader: chat.State = .{};
    Chat.attach(&state, &reader);
    var links: Follow = .{};
    const sent = try Dispatch.update(gpa, &state, .{ .conversed = .{ .reference = reference, .work = .idle, .input = .{ .archive = .active } } });
    var pending: Dispatch = .{ .remaining = sent.effects.slice() };
    const issued = pending.take().?.archive;
    const selection = Handoff.opening(&state, &links, .{ .request = .{ .reference = reference, .landing = .{ .match = .{ .session = reference, .position = 15, .ordinal = 2 } } } }, .{ .current = reference, .attached = true, .presented = .chat }).selection.?;
    Chat.bind(&state, &reader, &links, state.bindVisit(selection.visit, &reference, true).?);
    const receipt: overview.Event = .{ .mutation = .{ .origin = issued.origin, .outcome = .{ .accepted = "archive-receipt" } } };
    const current = try Dispatch.update(gpa, &state, receipt);
    try std.testing.expectEqual(reference, current.effects.archive_answered.?.request.reference);
    try std.testing.expect(current.effects.archive_answered.?.outcome == .accepted);
    try std.testing.expect(Chat.archive(&state, reference) == .idle);
    try std.testing.expect((try Dispatch.update(gpa, &state, receipt)).effects.archive_answered == null);
}

const TestPending = overview.Pending(struct {
    pub const Defaults = u64;
    pub const Mcp = u64;
    pub const Detail = u64;
    pub const Check = u64;
    pub const Edit = u64;
    pub const SignOut = u64;
});

test "client_core a blocked upgrade still dispatches an accepted settings save before departure" {
    const gpa = std.testing.allocator;
    for ([_]overview.PendingMode{ .all, .lent }) |mode| {
        const storage = try overview.Storage.create(gpa);
        defer storage.destroy(gpa);
        var state: overview.State = undefined;
        state.init(storage, .{ .home = "" });
        if (mode == .lent) _ = try Dispatch.update(gpa, &state, .{ .conversation = "k7m2qx".* });
        _ = try Dispatch.update(gpa, &state, .{ .start_upgrade = .{ .switching = false, .busy = .{} } });
        _ = try Dispatch.update(gpa, &state, .{ .upgrade = .{ .ended = .{ .how = .{ .incompatible = .{ .schema = 61, .patch = 0 } }, .outcome = .incompatible } } });
        var queue: TestPending.Queue = .{};
        try std.testing.expect(TestPending.admits(&state, &queue, null, false, .sign_out));
        try queue.add(.{ .sign_out = 7 });
        const now: Clock = .{ .wall_ms = 5000, .awake_ns = 10, .ordinary_queued = true };
        state.archived.retry = .{ .at_ms = now.wall_ms, .failed = true };
        var turn: Service = .{ .mode = mode };
        const expired = turn.next(&state, false, now, null).tick;
        _ = try Dispatch.update(gpa, &state, .{ .tick = expired });
        try std.testing.expect(state.archived.retry == null);
        const selected = turn.next(&state, false, now, null).dispatch;
        const poll: TestPending.Observation = .{ .poll = .{ .at_ns = now.awake_ns, .busy = false } };
        const start = TestPending.dispatch(&state, &queue, selected, poll, &.{});
        try std.testing.expectEqual(7, start.launch.sign_out);
        try std.testing.expect(queue.empty());
    }
}

test "client_core retrying an incompatible upgrade drains the requested Host probe" {
    const gpa = std.testing.allocator;
    const storage = try overview.Storage.create(gpa);
    defer storage.destroy(gpa);
    var state: overview.State = undefined;
    state.init(storage, .{ .home = "" });
    try overview.testPolling(&state, 5000, .{ .instance = @splat(3), .started_at = 1, .slots = 2, .slots_in_use = 0 });
    const start: overview.Event = .{ .start_upgrade = .{ .switching = false, .busy = .{} } };
    _ = try Dispatch.update(gpa, &state, start);
    const finished = try Dispatch.update(gpa, &state, .{ .upgrade = .{ .ended = .{ .how = .cancelled, .outcome = .incompatible } } });
    var queue: TestPending.Queue = .{};
    for (finished.effects.slice()) |effect| if (effect == .read_host) {
        try queue.add(.{ .host = effect.read_host });
    };
    try std.testing.expect(state.upgradeBlocks() and queue.holds(.host));
    _ = try Dispatch.update(gpa, &state, start);
    try std.testing.expect(state.upgrading());
    const next = TestPending.dispatch(&state, &queue, .all, .{ .poll = .{ .at_ns = 1, .busy = false } }, &.{});
    try std.testing.expect(next == .launch and next.launch == .host);
    try std.testing.expect(queue.empty());
}

test "client_core an accepted connection check can finish or expire while upgrades block chat" {
    const gpa = std.testing.allocator;
    const name = @import("connection.zig").Name.parse("codex").?;
    for ([_]overview.PendingMode{ .all, .lent }) |mode| for ([_]bool{ false, true }) |busy| {
        const storage = try overview.Storage.create(gpa);
        defer storage.destroy(gpa);
        var state: overview.State = undefined;
        state.init(storage, .{ .home = "" });
        if (mode == .lent) _ = try Dispatch.update(gpa, &state, .{ .conversation = "k7m2qx".* });
        _ = try Dispatch.update(gpa, &state, .{ .start_upgrade = .{ .switching = false, .busy = .{} } });
        _ = try Dispatch.update(gpa, &state, .{ .upgrade = .{ .ended = .{ .how = .cancelled, .outcome = .incompatible } } });
        try std.testing.expect(state.upgradeBlocks());
        overview.checkConnection(&state, name);
        try std.testing.expect(overview.connectionCheck(&state, name) == .checking);
        var queue: TestPending.Queue = .{};
        const next = TestPending.dispatch(&state, &queue, mode, .{ .poll = .{ .at_ns = 0, .busy = busy } }, &.{});
        if (busy) {
            try std.testing.expect(next == .idle);
            _ = TestPending.dispatch(&state, &queue, mode, .{ .poll = .{ .at_ns = 20_000 * ns_per_ms, .busy = true } }, &.{});
        } else {
            try std.testing.expect(next == .launch and next.launch == .models and next.launch.models == .refresh);
            _ = try Dispatch.update(gpa, &state, .{ .model_refresh = .{ .work = next.launch.models.refresh, .at_ns = 1, .reply = null } });
        }
        const outcome = overview.connectionCheck(&state, name);
        try std.testing.expect(outcome == .done and outcome.done == .unanswered);
        try std.testing.expect(state.holdsHost());
    };
}

test "client_core Settings and sidebar upgrades require the same current chat and switching facts" {
    const gpa = std.testing.allocator;
    const update: overview.Click = .{ .update = .{ .available = null, .run = null } };
    for ([_]bool{ false, true }) |sidebar| for ([_]overview.UpgradeRequest{
        .{ .switching = true, .busy = .{} },
        .{ .switching = false, .busy = .{ .queued = true } },
        .{ .switching = false, .busy = .{ .inspecting = true } },
        .{ .switching = false, .busy = .{ .reading = true } },
        .{ .switching = false, .busy = .{} },
    }, 0..) |request, index| {
        const storage = try overview.Storage.create(gpa);
        defer storage.destroy(gpa);
        var state: overview.State = undefined;
        state.init(storage, .{ .home = "" });
        _ = try Dispatch.update(gpa, &state, .{ .clicked = .{ .target = update } });
        try std.testing.expect(!state.upgrading());
        const change = try Dispatch.update(gpa, &state, if (sidebar) .{ .clicked = .{ .target = update, .upgrade = request } } else .{ .start_upgrade = request });
        try std.testing.expectEqual(index < 3, change.effects.intent_admission == .refused);
        try std.testing.expectEqual(index >= 3, state.upgrading());
        if (!state.upgrading()) continue;
        state.notice = .{ .colour = .attention };
        const running: overview.Click = .{ .update = .{ .available = null, .run = .checking } };
        const repeated = try Dispatch.update(gpa, &state, if (sidebar) .{ .clicked = .{ .target = running, .upgrade = request } } else .{ .start_upgrade = request });
        try std.testing.expect(repeated.effects.intent_admission == .refused);
        try std.testing.expect(state.upgrade.run.? == .checking and state.notice != null);
    };
}

test "client_core first-run sign-in pauses work and only active release and settings clocks shorten a wait" {
    const gpa = std.testing.allocator;
    const storage = try overview.Storage.create(gpa);
    defer storage.destroy(gpa);
    var state: overview.State = undefined;
    state.init(storage, .{ .home = "" });
    const ms = ns_per_ms;
    var now: Clock = .{ .wall_ms = 5975, .awake_ns = 850 * ms, .release_ms = 900, .settings_s = 6 };
    _ = input.step(&now.layer, .{}, .open_sign_in);
    const paused = Schedule.plan(&state, now, null);
    try std.testing.expect(!paused.interest.list and paused.wait_ns == null and !paused.tick);
    var turn: Service = .{ .mode = .all };
    try std.testing.expect(turn.next(&state, true, now, null) == .done);
    _ = input.step(&now.layer, .{}, .close_sign_in);
    try std.testing.expect(Schedule.plan(&state, now, null).tick);
    try overview.testPolling(&state, now.wall_ms, .{ .instance = @splat(3), .started_at = 1, .slots = 2, .slots_in_use = 0 });
    const connections: @import("connections_refresh.zig").State = .{ .asked_at = 1 };
    now.settings_s = connections.deadline(now.wall_ms / 1000);
    try std.testing.expectEqual(25 * ms, Schedule.plan(&state, now, null).wait_ns.?);
    now.settings_s = null;
    try std.testing.expectEqual(50 * ms, Schedule.plan(&state, now, null).wait_ns.?);
    const release: @import("release_schedule.zig").Schedule = .{ .reading = true };
    now.release_ms = release.deadline();
    try std.testing.expect(Schedule.plan(&state, now, null).wait_ns.? > 50 * ms);
    var panel: @import("settings_requests.zig").McpRefresh = .{ .ready = true, .linking = true, .last_read = 4, .page = .detail };
    try std.testing.expectEqual(.wait, panel.poll(5));
    now.settings_s = panel.deadline();
    try std.testing.expectEqual(25 * ms, Schedule.plan(&state, now, null).wait_ns.?);
    now.wall_ms += 25;
    const refresh = Schedule.plan(&state, now, null);
    try std.testing.expect(!refresh.tick and refresh.wait_ns == 0);
    try std.testing.expectEqual(.get, panel.poll(6));
    panel.page = .other;
    try std.testing.expect(panel.deadline() == null);
    panel.page = .list;
    panel.ready = false;
    try std.testing.expect(panel.poll(7) == .wait and panel.deadline() == null);
    panel.ready = true;
    panel.linking = false;
    try std.testing.expect(panel.poll(8) == .wait and panel.poll(9) == .list);
    panel.last_read = null;
    try std.testing.expect(panel.poll(20) == .start);
}
