const std = @import("std");
const compose = @import("chat_compose.zig");
const chat_open = @import("chat_open.zig");
const feed_reads = @import("feed_reads.zig");
const draft_recall = @import("draft_recall.zig");
const activity = @import("activity_facts.zig");
const reading = @import("session_reading.zig");
const departure = @import("session_departure.zig");
const upgrade = @import("session_upgrade.zig");
const host_link = @import("host_link.zig");
const submission = @import("submission_core.zig");
const lifecycle = @import("queue_lifecycle.zig");
const Queue = @import("queue_horizon.zig");
const queued_line = @import("queued_line.zig");
const session_list = @import("session_list.zig");
const session_work = @import("session_work.zig");
const Policy = feed_reads.Policy(feed_reads.PageKey);

pub const Target = union(enum) {
    group: activity.StepRange,
    tool: struct { key: feed_reads.PageKey, open: bool, parts: @import("tool_fold.zig").Parts = .{} },
};

pub const Asks = chat_open.Opening(Target, feed_reads.PageKey);

pub const Launch = union(enum) {
    reveal: feed_reads.PageKey,
    open: Asks.Request,
    recall: draft_recall.Step,
    feed: struct { read: feed_reads.Read, page: ?Policy.Page },
    refresh: feed_reads.RowRefresh,
};

pub const Viewport = struct {
    need: @FieldType(Policy.State, "need") = .none,
    geometry_ready: bool = true,
    at_end: bool,
    low: ?feed_reads.PageKey = null,
    high: ?feed_reads.PageKey = null,
    high_continues: bool = false,
    low_continued: bool = false,
    selection_held: bool = false,
    refresh: ?feed_reads.RowRefresh = null,
};

pub const Demand = struct {
    tools_shown: bool = false,
    choice_open: bool = false,
    submission: bool = false,
    hint_owed: bool = false,
    line_known: bool = false,
    labelled: bool = false,
    first_message: bool = false,
    viewport: Viewport,
};

pub const Turn = struct {
    stage: enum { start, recheck, admitted, reading, waiting, active } = .start,
    after: ?reading.Tick.Step = null,
    changed: bool = false,

    pub const Facts = struct {
        upgrading: upgrade.Upgrade = .{},
        prospective: bool = false,
        reader: reading.Reader = .idle,
        host_held: bool = false,
        edit_queued: bool = false,
        command_queued: bool = false,
        consent_preparing: bool = false,
    };

    pub const Effect = union(enum) {
        quiesce,
        blocked,
        settle_upgrade,
        reopen,
        admit,
        resume_reveal: Asks.Acceptance,
        cancel,
        settle,
        diagnose,
        edit,
        command,
        read,
        done: reading.Progress,
    };

    pub fn deadline(state: *const State, facts: Facts, feed: Policy.State, recall: draft_recall.Recall, can_install: bool) ?i96 {
        var turn: Turn = .{};
        while (true) switch (turn.next(state, facts)) {
            .admit => turn.admitted(false),
            .blocked, .done => return null,
            .resume_reveal => return if (can_install) feed.now_ns else null,
            .read => {
                var asks = state.asks;
                var draft = recall;
                if (State.selectRead(&asks, &draft, 0, feed, .defer_margin) != null) return feed.now_ns;
                return if (feed.scan_due_ns == std.math.maxInt(i96)) null else feed.scan_due_ns;
            },
            .quiesce, .settle_upgrade, .reopen, .cancel, .settle, .diagnose, .edit, .command => return feed.now_ns,
        };
    }

    pub fn admitted(self: *Turn, changed: bool) void {
        std.debug.assert(self.stage == .admitted);
        self.changed = self.changed or changed;
    }

    fn done(self: Turn, phase: @FieldType(reading.Progress, "phase")) Effect {
        return .{ .done = .{ .phase = phase, .changed = self.changed } };
    }

    pub fn next(self: *Turn, state: *const State, facts: Facts) Effect {
        switch (self.stage) {
            .start => {
                self.stage = .waiting;
                switch (state.after_upgrade.phase(facts.upgrading)) {
                    .quiescing => {
                        self.changed = true;
                        return .quiesce;
                    },
                    .blocked => return .blocked,
                    .reobserving => switch (state.after_upgrade.reread(facts.upgrading, facts.reader)) {
                        .none => return self.done(.waiting),
                        .read => return .reopen,
                        .settle => {
                            self.changed = true;
                            self.stage = .recheck;
                            return .settle_upgrade;
                        },
                    },
                    .active => {
                        self.stage = .admitted;
                        return .admit;
                    },
                }
            },
            .recheck => {
                self.stage = .waiting;
                if (state.after_upgrade.reread(facts.upgrading, facts.reader) == .read) return .reopen;
                return self.done(.waiting);
            },
            .waiting => return self.done(.waiting),
            .active => return self.done(.active),
            .admitted => {
                if (facts.prospective) return self.done(.active);
                if (state.asks.reveal == .staged) return .{ .resume_reveal = state.asks.reveal.staged };
                self.stage = .reading;
            },
            .reading => if (state.asks.reveal == .staged) return self.done(.waiting),
        }
        const step = reading.nextStep(self.after, .{
            .reader = facts.reader,
            .inspection_queued = facts.edit_queued or facts.command_queued,
            .diagnostic_recoverable = state.diagnostic.recoverable(),
            .host_held = facts.host_held,
            .edit_queued = facts.edit_queued,
            .command_queued = facts.command_queued,
            .consent_preparing = facts.consent_preparing,
        }) orelse return self.done(.active);
        self.after = step;
        switch (step) {
            .hold => return self.done(.waiting),
            .settle, .diagnose => self.changed = true,
            .read => self.stage = .active,
            else => {},
        }
        return switch (step) {
            .cancel => .cancel,
            .settle => .settle,
            .diagnose => .diagnose,
            .edit => .edit,
            .command => .command,
            .read => .read,
            .hold => unreachable,
        };
    }
};

const ReadLedger = @import("ticket_ledger.zig").LedgerOf(enum { reader });
const ReadFailure = @import("mutation_answer.zig").ReadFailure;

pub const Visit = struct { resident: u64 = 0, selection: ?u64 = null };

pub const Origin = struct {
    visit: Visit,
    ticket: ReadLedger.Ticket,
    opening_epoch: u64,
    instance: ?[16]u8 = null,
};

pub const Purpose = union(enum) {
    feed: feed_reads.Read,
    reveal,
    tool,
    images,
    recall,
    inspection,

    pub fn phase(self: Purpose) departure.ReadPhase {
        return switch (self) {
            .feed => |read| read.phase(),
            .reveal => .fill,
            .tool => .tool,
            .images => .images,
            .recall => .recall,
            .inspection => .inspection,
        };
    }

    pub fn pageRead(self: Purpose) ?feed_reads.Read {
        return switch (self) {
            .feed => |read| switch (read) {
                .permission => .scan,
                .hint => null,
                else => read,
            },
            .reveal => .fill_below,
            else => null,
        };
    }
};

pub const Read = struct {
    purpose: Purpose,
    origin: Origin,
    answers: ?host_link.Ticket = null,
    reveal: ?Asks.Reading = null,

    pub fn location(state: *const State, place: reading.Place, permission: bool, required: ?Key) Location {
        return .{
            .asked = state.asks.asked(place),
            .landing = state.asks.landing(state.opening.presentation(), permission, required),
        };
    }

    pub fn scan(state: *const State) Scan {
        return .{
            .read = state.opening.feedRead(true),
            .page = state.pace.scanCycle().page(),
            .cursor = state.pace.at(),
            .line_admission = state.queue.lineAdmission(),
        };
    }

    pub fn answersOwed(self: *const State, purpose: Purpose) bool {
        return purpose == .feed and purpose.feed == .scan and !self.pace.sweeping();
    }

    pub fn start(self: *State, purpose: Purpose, instance: ?[16]u8, answers: ?host_link.Ticket) Read {
        if (purpose == .inspection) {
            self.inspection.update(.launched);
            self.presenting = null;
        }
        self.retirePage();
        self.issued_visit = self.visit;
        self.tickets.supersede(.reader);
        return .{
            .purpose = purpose,
            .origin = .{
                .ticket = self.tickets.issue(.reader),
                .visit = self.issued_visit,
                .opening_epoch = self.opening.epoch,
                .instance = instance,
            },
            .answers = answers,
            .reveal = if (purpose == .reveal and self.asks.reveal == .reading) self.asks.reveal.reading else null,
        };
    }

    const Outcome = enum { current, retired };

    fn consume(read: Read, self: *State, report: Report, watch: Watch) ?Outcome {
        if (!std.meta.eql(read.origin.visit, self.issued_visit)) return null;
        if (self.tickets.admit(read.origin.ticket, .read) != .apply) return null;
        self.tickets.supersede(.reader);
        if (read.purpose == .reveal and (report.end != .failed or report.end.preparationFailure())) {
            if (!self.asks.owns(read.reveal orelse return null)) return null;
        }
        if (report.end == .failed and report.end.failed.err != error.CanonicalStoreFailure and retiredHost(read.origin, watch)) {
            if (report.transport_failed or (report.failure != null and report.failure.?.fenced())) return .retired;
        }
        if (report.failure) |diagnostic| self.diagnostic.update(.{ .joined = .{
            .failure = diagnostic,
            .phase = read.purpose.phase(),
            .recoverable = report.end.preparationFailure(),
        } });
        return .current;
    }

    pub fn finish(read: Read, self: *State, report: Report, watch: Watch) departure.ReadEnd {
        return switch (read.consume(self, report, watch) orelse return .absent) {
            .retired => .absent,
            .current => report.end,
        };
    }

    fn ownsPage(read: Read, self: *const State) bool {
        const current = self.installing orelse return false;
        return std.meta.eql(read.origin.ticket, current.ticket) and std.meta.eql(read.origin.visit, self.visit) and read.origin.opening_epoch == self.opening.epoch;
    }

    fn retiredHost(origin: Origin, watch: Watch) bool {
        return (origin.instance != null and !std.meta.eql(origin.instance, watch.instance)) or
            (watch.instance != null and watch.reply_instance != null and !std.meta.eql(watch.instance, watch.reply_instance));
    }

    fn validity(read: Read, self: *const State, watch: Watch) Validity {
        const origin = read.origin;
        const purpose = read.purpose;
        if (purpose == .inspection) return .current;
        if (!std.meta.eql(origin.visit, self.visit)) return .visit;
        if (retiredHost(origin, watch)) return .host;
        if (!watch.same_layout and (watch.page != null or purpose == .images or purpose == .tool)) return .layout;
        const feed = purpose.pageRead() orelse return .current;
        if (origin.opening_epoch != self.opening.epoch) return .message;
        if (purpose.phase() == .permission) return .current;
        if (!watch.same_message) return .message;
        if (watch.page) |page| if (!self.opening.current(feed, page)) return .message;
        return .current;
    }

    pub const Completion = struct {
        report: Report,
        watch: Watch,
        presentation: Presentation,
        application: reading.Application = .{},
        host_linked: bool = false,
        save: @FieldType(reading.Ended, "save") = .idle,
        configure_job: bool = false,
        copied: bool = false,
        status_read: bool = false,
        inspection: reading.Inspection = .other,
        reloads_skills: bool = false,
        quiescing: bool = false,
        inspection_queued: bool = false,
    };

    pub fn complete(read: Read, self: *State, result: Completion) ?Settlement {
        const watch = result.watch;
        const presentation = result.presentation;
        const outcome = read.consume(self, result.report, watch) orelse return null;
        const retired = outcome == .retired;
        const facts: reading.Ended = .{
            .phase = read.purpose.phase(),
            .end = result.report.end,
            .retired = retired and !(read.purpose == .inspection and result.report.end.preparationFailure()),
            .watch_valid = read.validity(self, watch) == .current,
            .fenced = !retired and self.diagnostic.fenced(),
            .transport_failed = result.report.transport_failed and !retired,
            .host_linked = result.host_linked,
            .save = result.save,
            .configure_job = result.configure_job,
            .copied = result.copied,
            .status_read = result.status_read,
            .reveal = read.purpose == .reveal,
            .inspection = result.inspection,
            .reloads_skills = result.reloads_skills,
            .quiescing = result.quiescing,
            .inspection_queued = result.inspection_queued,
        };
        const plan = reading.settle(facts);
        var decision: Settlement = .{ .plan = plan, .answer = read.answers };
        if (plan.settle_open) decision.opened = self.asks.settleTool(plan.retry, if (facts.end == .complete or plan.retry) presentation.asked else null);
        if (plan.failure != null) return decision;
        switch (plan.then) {
            .lost, .reveal => {
                if (read.reveal) |reveal| {
                    decision.reveal = self.asks.settleReveal(reveal, .{
                        .restoring = presentation.restoring and watch.same_layout,
                        .lost = plan.lose_host,
                        .retry = plan.retry,
                        .complete = plan.end == .complete,
                        .landed = presentation.landed,
                        .has_page = watch.page != null,
                        .current_request = presentation.asked,
                    });
                    if (decision.reveal == .retry) _ = self.asks.update(.{ .reveal = decision.reveal.retry });
                }
                if (plan.lose_host) {
                    self.diagnostic.update(.lost);
                    if (read.purpose == .inspection) self.inspection.update(.ended);
                    self.pace.update(.poll_now);
                }
            },
            .show => {
                if (read.purpose == .inspection) {
                    self.presenting = read.origin;
                    decision.acknowledge = read.origin;
                }
                decision.applied = result.application.plan(plan.end, facts.phase, self.diagnostic.owing() != null);
            },
        }
        if ((plan.then == .show and plan.then.show.shows == .staged) or decision.reveal == .install) {
            self.installing = .{ .ticket = read.origin.ticket, .stage = if (watch.page == null) .snapshot else .placement };
        } else if (facts.watch_valid and decision.applied == .unavailable and decision.applied.unavailable.fill) {
            self.installing = .{ .ticket = read.origin.ticket, .stage = .failed };
        }
        if (plan.retry) self.pace.update(.poll_now);
        return decision;
    }
};

pub const Report = struct {
    end: departure.ReadEnd,
    failure: ?ReadFailure = null,
    transport_failed: bool = false,
};

pub const Watch = struct {
    instance: ?[16]u8 = null,
    reply_instance: ?[16]u8 = null,
    page: ?Policy.Page = null,
    same_layout: bool = true,
    same_message: bool = true,
};

pub const Validity = enum { current, visit, host, layout, message };

pub const Settlement = struct {
    plan: reading.Settle,
    applied: reading.Apply = .none,
    answer: ?host_link.Ticket = null,
    acknowledge: ?Origin = null,
    opened: ?Asks.Request = null,
    reveal: Asks.RevealEffect = .none,
};

pub const Presentation = struct {
    asked: reading.Asked,
    restoring: bool,
    landed: bool,
};

pub const Reveal = struct {
    accepted: Asks.Acceptance,
    read: Read,
    watch: Watch,
    asked: Key,
    shown: reading.Asked,
    restoring: bool,
    target: Key,
    near: bool,

    pub fn installation(reveal: Reveal, self: *State) Installation {
        const accepted = reveal.accepted;
        if (self.asks.reveal != .staged or !std.meta.eql(accepted, self.asks.reveal.staged)) return .unavailable;
        if (!std.meta.eql(accepted.read.key, reveal.asked)) return .unavailable;
        if (!reveal.read.ownsPage(self) or reveal.read.validity(self, reveal.watch) != .current) {
            if (reveal.restoring and reveal.watch.same_layout) return .discard_pin;
            _ = self.asks.update(.{ .reveal = accepted.read.key });
            return .retry;
        }
        if (!reading.answerShows(accepted.read.request, reveal.shown)) return .unavailable;
        if (reveal.near and reveal.target.order(reveal.asked) != .lt) return .unavailable;
        return .install;
    }
};

pub const Installation = enum { install, retry, discard_pin, unavailable };

const Handle = @import("draft_loan.zig").Handle;
const Original = submission.Core(Handle);
const Key = feed_reads.PageKey;

const PendingPage = struct {
    ticket: ReadLedger.Ticket,
    stage: union(enum) {
        placement,
        rows: struct { next: usize = 0, count: usize },
        snapshot,
        failed,
    },
};

pub const Page = struct {
    source: Read,
    asked: Policy.Page,
    reveal: ?Key = null,
    window: Policy.Window,
    low: ?Key = null,
    high: ?Key = null,
    at_start: bool = false,
    at_end: bool = false,
    new_rows: usize = 0,
    following: bool,

    pub fn place(page: Page, self: *State, rows: anytype) error{ActivityTargetMissing}!Placement {
        if (!page.source.ownsPage(self) or self.installing.?.stage != .placement) return .skip;
        const requested = page.source.purpose.pageRead() orelse return .skip;
        const pending = self.installing.?;
        self.installing = null;
        const opened = self.opening.receive(requested, page.asked, rows.len == 0, page.at_start, page.low, page.high);
        const read = switch (opened) {
            .ordinary => requested,
            .stale => return .skip,
            .unavailable => return .unavailable,
            .waiting => {
                if (requested == .opening) {
                    self.queue.update(.opening);
                    self.placed(pending, page.source, 0);
                }
                return .skip;
            },
            .replace => .opening,
        };
        const placement = try Policy.land(read, page.asked, page.reveal, page.window, rows);
        if (placement == .stale) return .skip;
        if (requested == .scan) self.unseen.update(.{ .scanned = .{ .rows = page.new_rows, .following = page.following } });
        self.placed(pending, page.source, if (placement == .count_only) 0 else rows.len);
        if (placement == .count_only) return .count_only;
        const stage = placement.stage;
        switch (stage.start) {
            .append => {},
            .reveal => self.fills = .{},
            .opening => {
                if (requested == .opening) self.queue.update(.opening);
                self.unseen.update(.jumped);
            },
        }
        return .{ .stage = .{
            .order = stage,
            .high = if (opened == .replace) opened.replace else page.high,
            .at_end = opened == .replace or page.at_end,
        } };
    }
};

pub const Placement = union(enum) {
    skip,
    unavailable,
    count_only,
    stage: struct { order: Policy.Stage, high: ?Key, at_end: bool },
};

pub const Item = struct {
    step: usize,
    excluded: ?lifecycle.Key = null,
    applied: ?lifecycle.Key = null,
    terminal: ?Key = null,
};

pub const Delivery = union(enum) { item: Item, landed: Landing };

pub const Evidence = struct {
    observed: ?Observation = null,
    release: ?Handle = null,
    notice: ?submission.Verdict = null,
};

pub const Snapshot = struct {
    cutoff: ?u64 = null,
    queued: activity.Queued = .{},
    line: ?queued_line.Shown = null,
    admission: ?lifecycle.WatchedAdmission = null,
    preview: ?queued_line.Line = null,
    probe: ?submission.Probe = null,
    verdict: ?submission.Verdict = null,
    at_end: bool,
};

pub const Landing = struct {
    snapshot: Snapshot,
    work: session_list.Snapshot,
    calls: activity.CallActivity,
    scan: @FieldType(Policy.Pace.Event, "landed"),
};

pub const Observation = struct { snapshot: session_list.Snapshot, opening: bool };

pub const Status = struct {
    work: session_work.Work,
    opening_owed: bool,
    inspecting: bool,
    inspection: Inspection,
    command_pending: bool,
    diagnostic: ?*const Diagnostic.Pending,
    reports_canonical: bool,
    revealing: bool,
    after: upgrade.Chat,
    staged: bool,

    pub fn phase(self: Status, current: upgrade.Upgrade) upgrade.Phase {
        return self.after.phase(current);
    }

    pub fn composer(self: Status, submitted: Original.Facts, input: compose.Facts) compose.Facts {
        var facts = input;
        facts.inspecting = self.inspecting;
        facts.opening = self.opening_owed;
        facts.original = submitted.view;
        facts.unconfirmed = submitted.unconfirmed;
        facts.settled = submitted.message_settled;
        facts.awaited = self.work.awaited();
        facts.retry = self.work.retry();
        return facts;
    }
};

const Location = struct {
    asked: reading.Asked,
    landing: chat_open.Landing,
};

const Scan = struct {
    read: feed_reads.Read,
    page: Policy.Page,
    cursor: Policy.At,
    line_admission: u64,
};

pub const Queued = struct { newest: u64, waiting: queued_line.Waiting };

pub const View = struct {
    opening: feed_reads.Presentation,
    work: session_work.Work,
    queue: lifecycle.Presentation,
    before_send: ?lifecycle.Queue,
    queued: ?Queued,
    calls: activity.CallActivity,
    unseen: usize,
    cursor: Policy.At,
};

const Inspection = @import("slash_route.zig").Inspection;
const Diagnostic = @import("read_diagnostic.zig").Owed(ReadFailure);

pub const Event = union(enum) {
    bound: Visit,
    retry_opening,
    draft,
    created,
    accepted_message,
    message_sent,
    poll_now,
    quiesced: bool,
    inspect: Inspection,
    diagnostic_presented,
    presented: Origin,
    reveal: Key,
    open: Asks.Request,
    dropped,
    installed: Asks.Acceptance,
    installation_failed: Asks.Acceptance,
    scrolled: ?struct { has_rows: bool, down: bool, state: Policy.State, following: bool },
    measured: struct { state: Policy.State, following: bool },
    expanded,
    interrupted: struct { source: Read, page: Policy.Page, reason: State.Interruption },
};

pub const State = struct {
    visit: Visit = .{},
    tickets: ReadLedger = .{},
    issued_visit: Visit = .{},
    presenting: ?Origin = null,
    installing: ?PendingPage = null,
    asks: Asks = .{},
    inspection: Inspecting(Inspection) = .{ .inspected = .requests },
    diagnostic: Diagnostic = .{},
    after_upgrade: upgrade.Chat = .{},
    opening: Policy.Opening = .{},
    fills: Policy.Fills = .{},
    pace: Policy.Pace = .{},
    queue: Queue = .{},
    unseen: feed_reads.Unseen = .{},
    live: struct { calls: activity.CallActivity = .{}, work: session_work.Work = .idle } = .{},

    fn retirePage(self: *State) void {
        self.installing = null;
        if (self.asks.reveal == .staged) _ = self.asks.update(.{ .reveal = self.asks.reveal.staged.read.key });
    }

    pub fn status(self: *const State) Status {
        const inspecting = self.inspection.running();
        return .{
            .work = self.live.work,
            .opening_owed = self.opening.owing(),
            .inspecting = inspecting,
            .inspection = self.inspection.kind(),
            .command_pending = inspecting and self.inspection.kind() == .command,
            .diagnostic = if (self.diagnostic.pending) |*pending| pending else null,
            .reports_canonical = self.diagnostic.reportsCanonicalFailure(),
            .revealing = self.asks.reveal != .none,
            .after = self.after_upgrade,
            .staged = self.asks.reveal == .staged,
        };
    }

    pub fn view(self: *const State, original: Original.Facts, at_latest: bool) View {
        const facts = self.queue.facts();
        const queue = original.queueView(facts, at_latest);
        return .{
            .opening = self.opening.presentation(),
            .work = self.live.work,
            .queue = queue,
            .before_send = if (queue.durable == .none) null else facts,
            .queued = if (self.queue.waiting(queue.durable)) |waiting| .{ .newest = facts.?.newest, .waiting = waiting } else null,
            .calls = self.live.calls,
            .unseen = if (at_latest) 0 else self.unseen.rows(),
            .cursor = self.pace.at(),
        };
    }

    pub fn update(self: *State, event: Event) void {
        switch (event) {
            .bound => |visit| {
                if (!std.meta.eql(self.visit, visit)) {
                    self.installing = null;
                    _ = self.asks.update(.dropped);
                }
                self.visit = visit;
                _ = self.opening.retry();
            },
            .retry_opening => _ = self.opening.retry(),
            .draft => self.opening.on(.draft),
            .created => self.opening.on(.created),
            .accepted_message => {
                self.opening.on(.accepted_message);
                self.fills = .{};
                self.pace.update(.poll_now);
            },
            .message_sent => {
                self.installing = null;
                _ = self.asks.update(.message_sent);
                _ = self.asks.update(.dropped);
            },
            .poll_now => self.pace.update(.poll_now),
            .quiesced => |addressed| {
                self.retirePage();
                self.after_upgrade.update(.{ .quiesced = .{ .addressed = addressed } });
            },
            .inspect => |kind| self.inspection.update(.{ .chose = kind }),
            .diagnostic_presented => self.diagnostic.update(.presented),
            .presented => |origin| if (self.presenting) |pending| {
                if (std.meta.eql(origin, pending)) {
                    self.presenting = null;
                    self.inspection.update(.ended);
                }
            },
            .reveal => |key| _ = self.asks.update(.{ .reveal = key }),
            .open => |pending| _ = self.asks.update(.{ .opened = pending }),
            .dropped => _ = self.asks.update(.dropped),
            .installed => |accepted| _ = self.asks.update(.{ .installed = accepted }),
            .installation_failed => |accepted| _ = self.asks.update(.{ .installation_failed = accepted }),
            .scrolled => |on_feed| {
                _ = self.asks.update(.scrolled);
                if (on_feed) |scroll| {
                    self.opening.scrolled(scroll.has_rows);
                    self.fills = self.fills.scrolled(scroll.state, scroll.down);
                    self.unseen.update(.{ .viewed = .{ .following = scroll.following } });
                }
            },
            .measured => |geometry| {
                self.fills = self.fills.observe(geometry.state);
                self.unseen.update(.{ .viewed = .{ .following = geometry.following } });
            },
            .expanded => self.fills = .{},
            .interrupted => |failed| self.interrupted(failed.source, failed.page, failed.reason),
        }
    }

    pub fn jumpToEnd(self: *State, at_end: bool) feed_reads.Jump {
        self.unseen.update(.jumped);
        self.fills = .{};
        return self.opening.jumpToEnd(at_end);
    }

    pub const Interruption = enum { expand, full, empty, unavailable };

    fn placed(self: *State, pending: PendingPage, source: Read, rows: usize) void {
        if (rows == 0 and !source.purpose.phase().readsFeed()) {
            self.installing = null;
            return;
        }
        self.installing = pending;
        self.installing.?.stage = if (rows == 0) .snapshot else .{ .rows = .{ .count = rows } };
    }

    fn interrupted(self: *State, source: Read, page: Policy.Page, reason: Interruption) void {
        if (!source.ownsPage(self)) return;
        const stage = self.installing.?.stage;
        switch (stage) {
            .failed => if (reason != .unavailable) return,
            .rows => if (reason == .unavailable) return,
            .placement, .snapshot => return,
        }
        const read = source.purpose.pageRead() orelse return;
        self.placed(self.installing.?, source, 0);
        switch (reason) {
            .expand => self.fills = .{},
            .full => {},
            .empty, .unavailable => {
                if (reason == .unavailable) self.opening.failed(page);
                self.fills = self.fills.failed(read, page);
            },
        }
    }

    pub fn receive(self: *State, original: *Original, source: Read, delivery: Delivery) Evidence {
        if (!source.ownsPage(self)) return .{};
        switch (delivery) {
            .item => |item| {
                const stage = &self.installing.?.stage;
                if (stage.* != .rows or item.step != stage.rows.next) return .{};
                stage.rows.next += 1;
                if (stage.rows.next == stage.rows.count) self.placed(self.installing.?, source, 0);
                return self.installed(original, item);
            },
            .landed => |landed| {
                if (self.installing.?.stage != .snapshot or !source.purpose.phase().readsFeed()) return .{};
                self.installing = null;
                return self.adopt(original, source.purpose.pageRead().?, landed);
            },
        }
    }

    fn installed(self: *State, original: *Original, item: Item) Evidence {
        var result: Evidence = .{};
        if (item.excluded) |key| {
            const effect = original.step(.{ .observe = .{ .excluded = key } }) catch unreachable;
            result.release = effect.release;
            if (effect.stopped) result.notice = .stopped;
        }
        if (item.applied) |key| {
            const effect = original.step(.{ .observe = .{ .applied = key } }) catch unreachable;
            if (effect.release) |loan| result.release = loan;
        }
        if (item.terminal) |key| self.queue.update(.{ .terminal = key.position });
        return result;
    }

    fn snapshot(self: *State, original: *Original, seen: Snapshot) Evidence {
        self.queue.update(.{ .landed = .{ .cutoff = seen.cutoff, .queued = seen.queued, .line = seen.line } });
        if (seen.admission) |admission| _ = original.step(.{ .observe = .{ .admission = admission } }) catch unreachable;
        const observed = original.step(.{ .observe = .{ .snapshot = .{ .queue = self.queue.facts(), .preview = seen.preview } } }) catch unreachable;
        var result: Evidence = .{ .release = observed.release };
        const probe = seen.probe orelse return result;
        const verdict = seen.verdict orelse return result;
        if (!seen.at_end and (verdict == .taken or verdict == .stopped)) return result;
        const effect = original.step(.{ .settle = .{ .probe = probe, .verdict = verdict } }) catch unreachable;
        if (effect.release) |loan| result.release = loan;
        if (effect.settled) result.notice = verdict;
        return result;
    }

    fn adopt(self: *State, original: *Original, read: feed_reads.Read, adopted: Landing) Evidence {
        var evidence = self.snapshot(original, adopted.snapshot);
        self.live = .{ .calls = adopted.calls, .work = adopted.work.work };
        self.after_upgrade.update(.read_landed);
        self.pace.update(.{ .landed = adopted.scan });
        self.opening.landed(read, self.pace.scanCycle());
        evidence.observed = .{ .snapshot = adopted.work, .opening = read == .opening };
        return evidence;
    }

    pub fn feedState(self: *const State, facts: Demand, now_ns: i96, pacing: feed_reads.Pacing) Policy.State {
        const viewport = facts.viewport;
        return .{
            .now_ns = now_ns,
            .scan_due_ns = self.pace.due(pacing, facts.tools_shown),
            .opening = self.opening.presentation(),
            .opening_before = self.opening.before(),
            .opening_epoch = self.opening.epoch,
            .geometry_ready = viewport.geometry_ready,
            .hint_due = facts.hint_owed and facts.line_known and !facts.labelled and facts.first_message,
            .need = viewport.need,
            .at_end = viewport.at_end,
            .low = viewport.low,
            .high = viewport.high,
            .scan = self.pace.scanCycle(),
            .high_continues = viewport.high_continues,
            .low_continued = viewport.low_continued,
            .selection_held = viewport.selection_held,
            .refresh = viewport.refresh,
            .fills = self.fills,
            .choice_open = facts.choice_open,
            .action_named = self.live.work.awaited() != null,
            .submission = facts.submission,
        };
    }

    pub fn next(self: *State, recall: *draft_recall.Recall, revision: u64, feed: Policy.State, prefetch: feed_reads.Prefetch) ?Launch {
        return selectRead(&self.asks, recall, revision, feed, prefetch);
    }

    fn selectRead(asks: *Asks, recall: *draft_recall.Recall, revision: u64, feed: Policy.State, prefetch: feed_reads.Prefetch) ?Launch {
        switch (asks.update(.{ .reader_idle = .{ .covered = feed.choice_open or feed.opening != .ready } })) {
            .reveal => |key| return .{ .reveal = key },
            .launch => |request| return .{ .open = request },
            .none => {},
            else => unreachable,
        }
        if (feed.opening == .ready) if (recall.next(revision)) |step| return .{ .recall = step };
        if (Policy.nextRead(feed, prefetch)) |read| return .{ .feed = .{ .read = read, .page = Policy.request(read, feed) } };
        if (feed.selection_held) return null;
        return .{ .refresh = feed.refresh orelse return null };
    }
};

pub fn Inspecting(comptime Kind: type) type {
    return struct {
        inspected: Kind,
        busy: bool = false,

        const Self = @This();
        pub const Event = union(enum) { chose: Kind, launched, ended };

        pub fn update(self: *Self, event: Self.Event) void {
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
    const key: Key = .{ .position = 7 };
    const shown: draft_recall.Recalled = .{ .position = 3, .end = 9 };
    const request: Asks.Request = .{ .target = .{ .tool = .{ .key = key, .open = true } }, .asked = (Asks{}).asked(.feed) };
    const Want = enum { reveal, open, older, newer_nothing_shown };
    const Feed = enum { quiet, opening, scan };
    const Tag = std.meta.Tag(Launch);
    const Case = struct { wants: []const Want, choice_open: bool = false, feed: Feed, first: ?Tag, then: ?Tag, pending: i32 = 0, refresh: bool = false };
    const cases = [_]Case{
        .{ .wants = &.{}, .feed = .quiet, .first = null, .then = null },
        .{ .wants = &.{.older}, .feed = .quiet, .refresh = true, .first = .recall, .then = .refresh },
        .{ .wants = &.{}, .feed = .scan, .refresh = true, .first = .feed, .then = .feed },
        .{ .wants = &.{.reveal}, .feed = .quiet, .first = .reveal, .then = null },
        .{ .wants = &.{ .reveal, .open }, .feed = .quiet, .first = .reveal, .then = .open },
        .{ .wants = &.{ .reveal, .open }, .choice_open = true, .feed = .quiet, .first = .open, .then = null },
        .{ .wants = &.{ .reveal, .open }, .feed = .opening, .first = .open, .then = .feed },
        .{ .wants = &.{.reveal}, .feed = .opening, .first = .feed, .then = .feed },
        .{ .wants = &.{ .reveal, .older }, .feed = .scan, .first = .reveal, .then = .recall },
        .{ .wants = &.{ .open, .older }, .feed = .scan, .first = .open, .then = .recall },
        .{ .wants = &.{.older}, .feed = .opening, .first = .feed, .then = .feed, .pending = -1 },
        .{ .wants = &.{.older}, .feed = .scan, .first = .recall, .then = .feed },
        .{ .wants = &.{.older}, .choice_open = true, .feed = .quiet, .first = .recall, .then = null },
        .{ .wants = &.{.newer_nothing_shown}, .feed = .scan, .first = .feed, .then = .feed },
        .{ .wants = &.{.newer_nothing_shown}, .feed = .quiet, .first = null, .then = null },
        .{ .wants = &.{.reveal}, .choice_open = true, .feed = .quiet, .first = null, .then = null },
    };
    for (cases, 0..) |case, row| {
        errdefer std.debug.print("row {d}\n", .{row});
        var state: State = .{};
        var draft: draft_recall.Recall = .{};
        for (case.wants) |want| switch (want) {
            .reveal => _ = state.asks.update(.{ .reveal = key }),
            .open => _ = state.asks.update(.{ .opened = request }),
            .older => draft = .{ .shown = shown, .pending = -1 },
            .newer_nothing_shown => draft = .{ .pending = 1 },
        };
        const feed: Policy.State = .{
            .opening = if (case.feed == .opening) .waiting else .ready,
            .now_ns = 0,
            .scan_due_ns = if (case.feed == .scan or case.feed == .opening) 0 else 1,
            .at_end = true,
            .choice_open = case.choice_open,
            .refresh = if (case.refresh) .{ .key = key, .inserted = 91 } else null,
        };
        for ([_]?Tag{ case.first, case.then }) |want| {
            try std.testing.expectEqual(if (want != null) feed.now_ns else feed.scan_due_ns, Turn.deadline(&state, .{}, feed, draft, true).?);
            const launch = state.next(&draft, 23, feed, .allow_margin);
            try std.testing.expectEqual(want, if (launch) |got| std.meta.activeTag(got) else null);
            if (launch) |got| switch (got) {
                .reveal => |revealed| try std.testing.expectEqual(key, revealed),
                .refresh => |row_refresh| try std.testing.expectEqual(feed.refresh.?, row_refresh),
                .open => |opened| try std.testing.expectEqual(request, opened),
                .recall => |read| try std.testing.expectEqual(draft_recall.Step{ .from = shown, .older = true, .revision = 23 }, read),
                .feed => |read| {
                    const expected: feed_reads.Read = switch (case.feed) {
                        .quiet => unreachable,
                        .opening => .opening,
                        .scan => .scan,
                    };
                    try std.testing.expectEqual(expected, read.read);
                    try std.testing.expectEqual(Policy.request(expected, feed) != null, read.page != null);
                },
            };
            if (launch) |got| if (got == .recall) {
                _ = draft.update(.abandoned);
            };
        }
        try std.testing.expectEqual(case.pending, draft.pending);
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

fn completedScan(instance: [16]u8) Read.Completion {
    return .{
        .report = .{ .end = .complete },
        .host_linked = true,
        .watch = .{ .instance = instance, .reply_instance = instance, .page = (Policy.Cycle{}).page() },
        .presentation = .{ .asked = (Asks{}).asked(.feed), .restoring = false, .landed = false },
    };
}

test "chat_core only a current read can offer adoption, and answers each Host ticket once" {
    const instance: [16]u8 = @splat(1);
    const ticket: host_link.Ticket = .{ .slot = .target0, .epoch = 8 };
    for (std.enums.values(Validity)) |valid| {
        var state: State = .{};
        state.update(.{ .bound = .{ .resident = 1 } });
        state.update(.draft);
        const read = Read.start(&state, .{ .feed = .scan }, instance, ticket);
        var reply = completedScan(instance);
        switch (valid) {
            .current => {},
            .visit => state.update(.{ .bound = .{ .resident = 2 } }),
            .host => reply.watch.instance = @splat(2),
            .layout => reply.watch.same_layout = false,
            .message => reply.watch.same_message = false,
        }
        try std.testing.expectEqual(valid, read.validity(&state, reply.watch));
        const settlement = read.complete(&state, reply).?;
        try std.testing.expectEqualDeep(ticket, settlement.answer.?);
        try std.testing.expectEqual(valid != .current, settlement.plan.retry);
        try std.testing.expectEqual(valid == .current, settlement.applied == .result and settlement.applied.result.adopt);
        try std.testing.expect(read.complete(&state, reply) == null);
        const next = Read.start(&state, .{ .feed = .scan }, instance, null);
        try std.testing.expect(read.complete(&state, reply) == null);
        try std.testing.expect(next.finish(&state, reply.report, reply.watch) == .complete);
        try std.testing.expect(next.complete(&state, reply) == null);
    }
}

test "chat_core a retired Host cannot disconnect its replacement or hide a canonical failure" {
    const instance: [16]u8 = @splat(1);
    for ([_]bool{ false, true }) |known| for ([_]bool{ false, true }) |new_visit| for ([_]anyerror{ error.ConnectionResetByPeer, error.HostInvocationFailed, error.CanonicalStoreFailure }) |failure| {
        var state: State = .{};
        const launch = if (known) instance else null;
        const read = Read.start(&state, .{ .feed = .scan }, launch, null);
        var reply = completedScan(@splat(2));
        if (!known) reply.watch.reply_instance = instance;
        if (new_visit) state.update(.{ .bound = .{ .resident = 2 } });
        reply.report.end = .{ .failed = .{ .err = failure, .progress = .{ .phase = .activity, .rendering = false } } };
        reply.status_read = true;
        reply.report.transport_failed = failure == error.ConnectionResetByPeer;
        if (failure == error.HostInvocationFailed) {
            reply.report.failure = .{ .status = 503, .diagnostic = .{ .type = .{}, .code = try .from("dispatch_fenced") } };
        }
        const settlement = read.complete(&state, reply).?;
        try std.testing.expectEqual(failure == error.CanonicalStoreFailure, settlement.plan.capture_failed);
        try std.testing.expect(!settlement.plan.lose_host and settlement.applied == .none);
        try std.testing.expectEqual(@as(?anyerror, if (failure == error.CanonicalStoreFailure) failure else null), settlement.plan.failure);
        try std.testing.expect(state.diagnostic.owing() == null);
        const leaving = Read.start(&state, .{ .feed = .scan }, launch, null);
        const joined = leaving.finish(&state, reply.report, reply.watch);
        try std.testing.expectEqual(failure == error.CanonicalStoreFailure, joined == .failed);
        try std.testing.expect(state.diagnostic.owing() == null);
    };
}

test "chat_core a late reply cannot consume a replacement reader's first ticket" {
    const instance: [16]u8 = @splat(1);
    for ([_]bool{ false, true }) |departing| {
        var previous: State = .{};
        var current: State = .{};
        previous.update(.{ .bound = .{ .resident = 1 } });
        current.update(.{ .bound = .{ .resident = 2 } });
        const old = Read.start(&previous, .{ .feed = .opening }, instance, null);
        const next = Read.start(&current, .{ .feed = .opening }, instance, null);
        const reply = completedScan(instance);
        if (departing) {
            try std.testing.expect(old.finish(&current, reply.report, reply.watch) == .absent);
        } else {
            try std.testing.expect(old.complete(&current, reply) == null);
        }
        try std.testing.expect(next.complete(&current, reply).?.applied == .result);
        try std.testing.expect(old.finish(&previous, reply.report, reply.watch) == .complete);
    }
}

test "chat_core a presentation from another visit cannot dismiss this visit's command" {
    var previous: State = .{};
    var current: State = .{};
    previous.update(.{ .bound = .{ .resident = 1 } });
    current.update(.{ .bound = .{ .resident = 2 } });
    const old = Read.start(&previous, .inspection, null, null);
    const next = Read.start(&current, .inspection, null, null);
    var reply = completedScan(@splat(1));
    reply.inspection = .command;
    const stale = old.complete(&previous, reply).?.acknowledge.?;
    const shown = next.complete(&current, reply).?.acknowledge.?;
    current.update(.{ .presented = stale });
    try std.testing.expect(current.inspection.running());
    current.update(.{ .presented = shown });
    try std.testing.expect(!current.inspection.running());
}

test "chat_core command output is owed until its own presentation succeeds" {
    var state: State = .{};
    state.update(.{ .inspect = .command });
    const read = Read.start(&state, .inspection, null, null);
    var reply = completedScan(@splat(1));
    reply.inspection = .command;
    const first = read.complete(&state, reply).?.acknowledge.?;
    try std.testing.expect(state.inspection.running());
    const scan = Read.start(&state, .{ .feed = .scan }, null, null);
    try std.testing.expect(scan.complete(&state, completedScan(@splat(1))).?.acknowledge == null);
    try std.testing.expect(state.inspection.running());
    state.update(.{ .presented = first });
    try std.testing.expect(!state.inspection.running());
    const next = Read.start(&state, .inspection, null, null);
    const second = next.complete(&state, reply).?.acknowledge.?;
    state.update(.{ .presented = first });
    try std.testing.expect(state.inspection.running());
    state.update(.{ .presented = second });
    try std.testing.expect(!state.inspection.running());
}

test "chat_core a turn admits, drains a busy reader, gives an edit priority and respects permission and upgrade waits" {
    var state: State = .{};
    var turn: Turn = .{};
    var facts: Turn.Facts = .{ .reader = .running, .edit_queued = true, .command_queued = true };
    const feed = state.feedState(.{ .viewport = .{ .at_end = true } }, 7, .linked);
    try std.testing.expect(Turn.deadline(&state, .{ .reader = .running }, feed, .{}, true) == null);
    try std.testing.expect(Turn.deadline(&state, .{ .host_held = true }, feed, .{}, true) == null);
    try std.testing.expect(Turn.deadline(&state, .{ .prospective = true }, feed, .{}, true) == null);
    try std.testing.expectEqual(feed.now_ns, Turn.deadline(&state, facts, feed, .{}, true).?);
    try std.testing.expect(turn.next(&state, facts) == .admit);
    try std.testing.expect(turn.next(&state, facts) == .cancel);
    facts.reader = .cancelling;
    try std.testing.expect(Turn.deadline(&state, facts, feed, .{}, true) == null);
    facts.reader = .done;
    try std.testing.expectEqual(feed.now_ns, Turn.deadline(&state, facts, feed, .{}, true).?);
    try std.testing.expect(turn.next(&state, facts) == .settle);
    facts.reader = .idle;
    try std.testing.expect(turn.next(&state, facts) == .edit);
    facts.reader = .running;
    try std.testing.expect(turn.next(&state, facts).done.changed);
    for ([_]bool{ false, true }) |permission| {
        turn = .{};
        facts = .{ .consent_preparing = permission };
        try std.testing.expectEqual(!permission, Turn.deadline(&state, facts, feed, .{}, true) != null);
        try std.testing.expect(turn.next(&state, facts) == .admit);
        try std.testing.expectEqual(!permission, turn.next(&state, facts) == .read);
    }
    turn = .{};
    facts = .{};
    try std.testing.expect(facts.upgrading.start());
    try std.testing.expect(turn.next(&state, facts) == .quiesce);
    state.update(.{ .quiesced = true });
    turn = .{};
    try std.testing.expect(turn.next(&state, .{ .reader = .running }).done.phase == .waiting);
    turn = .{};
    try std.testing.expect(turn.next(&state, .{}) == .reopen);
}

test "chat_core a queued original survives incomplete pages and leaves once in either receipt order" {
    const key: lifecycle.Key = @splat('A');
    const loan: Handle = .{ .generation = 2, .serial = 3 };
    const line = try queued_line.Line.from("original");
    const answered: submission.Answered = .{ .answer = .{ .replayed = false, .result = .{ .accepted = .{ .message = .{ .admission = 7 } } } }, .session = "k7m2qx", .store = try .from("origin") };
    for ([_]bool{ false, true }) |receipt_first| for ([_]bool{ false, true }) |stopped| {
        var state: State = .{};
        var original: Original = .{ .destination = .{ .existing = "k7m2qx" }, .retain_message = true };
        _ = try original.step(.{ .begin = .{ .intent = .{ .message = loan }, .before = state.view(original.facts(), false).before_send } });
        const work = (try original.step(.{ .reserved = key })).launch.?;
        const receipt: submission.Joined = .{ .attempt = work.attempt, .result = answered, .sealed = true };
        if (receipt_first) try std.testing.expect((try original.step(.{ .joined = receipt })).release == null);
        const read = Read.start(&state, .{ .feed = .opening }, null, null);
        var response = completedScan(@splat(1));
        response.watch.page = null;
        _ = read.complete(&state, response).?;
        const adopted = state.receive(&original, read, .{ .landed = .{
            .work = .{ .work = .idle },
            .calls = .{},
            .scan = .{ .asked = (Policy.Cycle{}).page(), .position = 10, .ordinal = null, .end = null, .now_ns = 0, .status_owed = false, .tools_shown = false, .tools_received = false },
            .snapshot = .{
                .cutoff = 10,
                .queued = .{ .count = 1, .oldest_position = 10, .newest_admission = 7, .newest_position = 10 },
                .line = .{ .admission = 7, .line = line },
                .admission = .{ .key = key, .admission = 7, .position = 10, .state = .queued, .end = 10 },
                .preview = line,
                .at_end = true,
            },
        } });
        try std.testing.expectEqualDeep(@as(?Handle, if (receipt_first) loan else null), adopted.release);
        if (!receipt_first) try std.testing.expectEqualDeep(loan, (try original.step(.{ .joined = receipt })).release.?);
        const represented = state.view(original.facts(), true);
        try std.testing.expect(represented.queue.durable == .line and !represented.queue.local);
        try std.testing.expectEqual(10, represented.cursor.position);
        const repeated = state.view(original.facts(), true);
        try std.testing.expectEqualDeep(represented.queue, repeated.queue);
        try std.testing.expectEqualDeep(represented.cursor, repeated.cursor);
        const probe = original.facts().queue.openingProbe().?;
        const verdict: submission.Verdict = if (stopped) .stopped else .taken;
        for ([_]submission.Verdict{ .elsewhere, .unverified, .queued, verdict }) |observed| {
            const reply = state.snapshot(&original, .{ .probe = probe, .verdict = observed, .at_end = observed != verdict });
            try std.testing.expect(reply.release == null);
            try std.testing.expectEqualDeep(probe, original.facts().queue.openingProbe().?);
        }
        const row: Item = if (stopped) .{ .step = 0, .excluded = key, .terminal = .{ .position = 12 } } else .{ .step = 0, .applied = key, .terminal = .{ .position = 12 } };
        const attached = state.installed(&original, row);
        try std.testing.expectEqual(stopped, attached.notice == .stopped);
        try std.testing.expectEqualDeep(Evidence{}, state.installed(&original, row));
        try std.testing.expectEqualDeep(Evidence{}, state.snapshot(&original, .{ .probe = probe, .verdict = verdict, .at_end = true }));
        try std.testing.expect(original.facts().queue.openingProbe() == null);
        const terminal = state.view(original.facts(), true).queue;
        try std.testing.expect(!terminal.local and terminal.durable == .none);
    };
}

test "chat_core delayed installation cannot overwrite a different selection or replay an accepted page" {
    const instance: [16]u8 = @splat(1);
    var state: State = .{};
    var original: Original = .{ .destination = .{ .existing = "k7m2qx" } };
    state.update(.{ .bound = .{ .resident = 1, .selection = 1 } });
    const previous = Read.start(&state, .{ .feed = .scan }, instance, null);
    var response = completedScan(instance);
    response.watch.page = null;
    _ = previous.complete(&state, response).?;
    const obsolete: Delivery = .{ .landed = .{
        .work = .{ .work = .idle },
        .calls = .{},
        .scan = .{ .asked = (Policy.Cycle{}).page(), .position = 9, .ordinal = null, .end = null, .now_ns = 0, .status_owed = false, .tools_shown = false, .tools_received = false },
        .snapshot = .{ .at_end = true },
    } };
    state.update(.{ .bound = .{ .resident = 1, .selection = 2 } });
    try std.testing.expect(state.receive(&original, previous, obsolete).observed == null);
    const current = Read.start(&state, .{ .feed = .scan }, instance, null);
    _ = current.complete(&state, response).?;
    try std.testing.expect(state.receive(&original, previous, obsolete).observed == null);
    var replacement = obsolete;
    replacement.landed.scan.position = 13;
    try std.testing.expect(state.receive(&original, current, replacement).observed != null);
    try std.testing.expect(state.receive(&original, current, obsolete).observed == null);
    try std.testing.expect(state.receive(&original, previous, obsolete).observed == null);
    try std.testing.expectEqual(13, state.view(original.facts(), true).cursor.position);
}

test "chat_core a staged reveal is requested again when an upgrade needs the reader" {
    const instance: [16]u8 = @splat(1);
    const key: Key = .{ .position = 9 };
    var state: State = .{};
    state.update(.draft);
    var recall: draft_recall.Recall = .{};
    state.update(.{ .reveal = key });
    const feed = state.feedState(.{ .viewport = .{ .at_end = true } }, 0, .own);
    try std.testing.expectEqual(key, state.next(&recall, 0, feed, .defer_margin).?.reveal);
    const read = Read.start(&state, .reveal, instance, null);
    var result = completedScan(instance);
    result.presentation.asked = read.reveal.?.request;
    result.presentation.landed = true;
    const staged = read.complete(&state, result).?.reveal.install;
    try std.testing.expect(state.status().staged);
    state.update(.{ .quiesced = true });
    try std.testing.expect(!state.status().staged);
    var turn: Turn = .{};
    try std.testing.expect(turn.next(&state, .{ .upgrading = .{ .after = .reobserving } }) == .reopen);
    const reread = Read.start(&state, .{ .feed = .scan }, instance, null);
    _ = reread.complete(&state, completedScan(instance)).?;
    state.update(.{ .installed = staged });
    try std.testing.expectEqual(key, state.next(&recall, 0, feed, .defer_margin).?.reveal);
}

test "chat_core a snapshot without a page belongs to the opening and original at launch" {
    const instance: [16]u8 = @splat(3);
    for ([_]bool{ false, true }) |sent| for ([_]bool{ false, true }) |same| {
        var state: State = .{};
        var original: Original = .{ .destination = .{ .existing = "k7m2qx" } };
        const opening = Read.start(&state, .{ .feed = .opening }, instance, null);
        if (sent) state.update(.accepted_message);
        var reply = completedScan(instance);
        reply.watch.page = null;
        reply.watch.same_message = same;
        const result = opening.complete(&state, reply).?;
        const accepted = !sent and same;
        try std.testing.expectEqual(!accepted, result.plan.retry);
        const arrival = state.receive(&original, opening, .{ .landed = .{
            .work = .{ .work = .idle },
            .calls = .{},
            .snapshot = .{ .at_end = true },
            .scan = .{ .asked = (Policy.Cycle{}).page(), .position = 13, .ordinal = null, .end = null, .now_ns = 17, .status_owed = false, .tools_shown = false, .tools_received = false },
        } });
        try std.testing.expectEqual(accepted, arrival.observed != null);
        const current = state.view(original.facts(), true);
        try std.testing.expectEqual(!accepted, current.opening == .waiting);
        try std.testing.expectEqual(if (accepted) @as(u64, 13) else 0, current.cursor.position);
    };
}

test "chat_core only an opening that still belongs to the current request can publish a snapshot" {
    const instance: [16]u8 = @splat(3);
    var original: Original = .{ .destination = .{ .existing = "k7m2qx" } };
    for ([_]bool{ false, true }) |sent| {
        var state: State = .{};
        const opening = Read.start(&state, .{ .feed = .opening }, instance, null);
        var reply = completedScan(instance);
        const page = Policy.request(.opening, state.feedState(.{ .viewport = .{ .at_end = true } }, 0, .own)).?;
        reply.watch.page = page;
        _ = opening.complete(&state, reply).?;
        if (sent) state.update(.accepted_message);
        const plan: Page = .{ .source = opening, .asked = page, .window = .{ .low = null, .high = null }, .at_start = true, .following = true };
        const rows: []const struct { key: Key } = &.{};
        const placement = try plan.place(&state, rows);
        try std.testing.expectEqual(sent, placement == .skip);
        const arrival = state.receive(&original, opening, .{ .landed = .{
            .work = .{ .work = .idle },
            .calls = .{},
            .snapshot = .{ .at_end = true },
            .scan = .{ .asked = page, .position = 13, .ordinal = null, .end = null, .now_ns = 17, .status_owed = false, .tools_shown = false, .tools_received = false },
        } });
        try std.testing.expectEqual(!sent, arrival.observed != null);
        const current = state.view(original.facts(), true);
        try std.testing.expectEqual(sent, current.opening == .waiting);
        try std.testing.expectEqual(if (sent) @as(u64, 0) else 13, current.cursor.position);
    }
}

test "chat_core a scan contributes to unread rows once even when a placement is repeated before adoption" {
    const instance: [16]u8 = @splat(3);
    var original: Original = .{ .destination = .{ .existing = "k7m2qx" } };
    for ([_]bool{ false, true }) |count_only| {
        var state: State = .{};
        state.update(.draft);
        const scan = Read.start(&state, .{ .feed = .scan }, instance, null);
        const reply = completedScan(instance);
        _ = scan.complete(&state, reply).?;
        const page: Page = .{ .source = scan, .asked = reply.watch.page.?, .window = .{ .low = null, .high = null, .high_continues = count_only }, .new_rows = 2, .following = false };
        const rows = [_]struct { key: Key }{ .{ .key = .{ .position = 3 } }, .{ .key = .{ .position = 4 } } };
        const placement = try page.place(&state, &rows);
        try std.testing.expectEqual(count_only, placement == .count_only);
        try std.testing.expect((try page.place(&state, &rows)) == .skip);
        try std.testing.expectEqual(2, state.view(original.facts(), false).unseen);
        const arrival: Delivery = .{ .landed = .{
            .work = .{ .work = .idle },
            .calls = .{},
            .snapshot = .{ .at_end = false },
            .scan = .{ .asked = page.asked, .position = 4, .ordinal = null, .end = null, .now_ns = 17, .status_owed = false, .tools_shown = false, .tools_received = false },
        } };
        if (!count_only) {
            for ([_]usize{ 1, 0, 0 }) |step| _ = state.receive(&original, scan, .{ .item = .{ .step = step } });
            try std.testing.expect(state.receive(&original, scan, arrival).observed == null);
            _ = state.receive(&original, scan, .{ .item = .{ .step = 1 } });
        }
        try std.testing.expect(state.receive(&original, scan, arrival).observed != null);
        try std.testing.expect(state.receive(&original, scan, arrival).observed == null);
    }
}

test "chat_core an interrupted fill blocks only until the next scroll toward that edge" {
    const instance: [16]u8 = @splat(3);
    for ([_]bool{ false, true }) |down| {
        var state: State = .{};
        state.update(.draft);
        const kind: feed_reads.Read = if (down) .fill_below else .fill_above;
        const window: Policy.Window = .{ .low = .{ .position = 5 }, .high = .{ .position = 8 } };
        const demand: Demand = .{ .viewport = .{ .at_end = false, .low = window.low, .high = window.high, .need = .{ .viewport = if (down) .below else .above } } };
        const read = Read.start(&state, .{ .feed = kind }, instance, null);
        const page = Policy.request(kind, state.feedState(demand, 3, .own)).?;
        var reply = completedScan(instance);
        reply.watch.page = page;
        _ = read.complete(&state, reply).?;
        const plan: Page = .{ .source = read, .asked = page, .window = window, .following = false };
        const rows = [_]struct { key: Key }{.{ .key = .{ .position = if (down) 9 else 4 } }};
        try std.testing.expect((try plan.place(&state, &rows)) == .stage);
        const interrupted: Event = .{ .interrupted = .{ .source = read, .page = page, .reason = .empty } };
        state.update(interrupted);
        const blocked = state.feedState(demand, 3, .own);
        try std.testing.expect(!blocked.fills.allows(blocked));
        state.update(.{ .scrolled = .{ .has_rows = true, .down = down, .state = blocked, .following = false } });
        state.update(interrupted);
        const resumed = state.feedState(demand, 3, .own);
        try std.testing.expect(resumed.fills.allows(resumed));
    }
}
