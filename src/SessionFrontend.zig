const frames = @import("tui_profile.zig");
const timing = @import("profile.zig");
const std = @import("std");
const Caps = @import("terminal.zig").Caps;
const activity_facts = @import("activity_facts.zig");
const provider_route = @import("provider_route.zig");
const host_endpoint = @import("host_endpoint.zig");
const session_list = @import("session_list.zig");
const vaxis = @import("vaxis");
const image_tiles = @import("image_tiles.zig");
const image_viewer = @import("image_viewer.zig");
const vxfw = vaxis.vxfw;
const AppScreen = @import("AppScreen.zig");
const InputArea = @import("InputArea.zig");
const Composer = @import("Composer.zig");
const DocumentView = @import("DocumentView.zig");
const FeedView = @import("FeedView.zig");
const Root = @import("Root.zig");
const ActionConsent = @import("ActionConsent.zig");
const PermissionCard = @import("PermissionCard.zig");
const Palette = @import("Palette.zig");
const background_list = @import("background_list.zig");
const disclosure = @import("widgets/disclosure.zig");
const BackgroundTools = @import("BackgroundTools.zig");
const SessionChrome = @import("SessionChrome.zig");
const ActivityBlock = @import("ActivityBlock.zig");
const viewport = @import("ConversationViewport.zig");
const style = @import("widget_style.zig");
const session_chrome = @import("session_chrome.zig");
const Say = session_chrome.Say;
const say_text = @import("testing/say_text.zig");
const client = @import("client.zig");
const protocol_reply = @import("protocol_reply.zig");
const activity_reply = @import("activity_reply.zig");
const protocol = @import("protocol.zig");
const content_value = @import("content_value.zig");
const Input = @import("SessionInput.zig");
const pending_command = @import("pending_command.zig");
const clipboard_image = @import("os/clipboard_image.zig");
const Submission = @import("SessionSubmission.zig");
const original_state = @import("submission_state.zig");
const Task = @import("ClientTask.zig");
const Screen = @import("SessionScreen.zig");
const keymap = @import("keymap.zig");
const keypress = @import("keypress.zig");
const overview_view = @import("overview_view.zig");
const host_link = @import("host_link.zig");
const test_poll = @import("test_poll");
const View = @import("session_view.zig");
const departure = @import("session_departure.zig");
const ConsentPolicy = @import("session_consent.zig");
const reader_policy = @import("session_reading.zig");
const chat_core = @import("chat_core.zig");
const client_core = @import("client_core.zig");
const feed_reads = @import("feed_reads.zig");
const tool_fold = @import("tool_fold.zig");
const feed_window = @import("feed_window.zig");
const draft_image_store = @import("draft_image_store.zig");
const FeedPolicy = feed_reads.Policy(feed_window.Key);
const session_notice = @import("session_notice.zig");
const held_failure = @import("held_failure.zig");
const session_id = @import("session_id.zig");
const session_drafts = @import("session_drafts.zig");
const session_keys = @import("session_keys.zig");
const tui_keys = @import("tui_keys.zig");
const stderr = @import("stderr.zig");
const TerminalText = @import("TerminalText.zig");
const configure_outcome = @import("configure_outcome.zig");
const session_action = @import("session_action.zig");
const session_upgrade = @import("session_upgrade.zig");
const Self = @This();
const empty_app_text: vxfw.Text = .{ .text = "" };

const reads = @import("session_reads.zig");
const session_line = @import("session_line.zig");
const slash_commands_shared = @import("slash_commands.zig");
const slash_route = @import("slash_route.zig");
const skill_completion = @import("skill_completion.zig");
const slash_menu = @import("slash_menu.zig");
const skill_suggestions = @import("skill_suggestions.zig");
const slash_commands = slash_commands_shared.conversation;
const model_capability = @import("model_capability.zig");
const work_line = @import("work_line.zig");
const queued_line = @import("queued_line.zig");
const composer_thumbnails = @import("composer_thumbnails.zig");
const queue_lifecycle = @import("queue_lifecycle.zig");
const status_page = @import("status_page.zig");
const screen_view = @import("screen_view.zig");
const chat_compose = @import("chat_compose.zig");
const chat_panel = @import("chat_panel.zig");
const ChatInfo = @import("chat_info.zig");
const info_save = @import("chat_info_save.zig");
const ModelChoice = @import("model_choice.zig");
pub const Command = reads.Command;
pub const Requests = reads.Requests;
pub const Status = reads.Status;
const Job = reads.Job;
pub const Files = reads.Files;
const Inspection = reads.Inspection;
const ReadPhase = departure.ReadPhase;
const ReadEnd = departure.ReadEnd;
const AdmissionEnd = Submission.End;
pub const FirstCreation = Submission.FirstCreation;
pub const Created = Submission.Created;
const Settled = departure.Settled;
init: std.process.Init,
home: []const u8 = "",
store: []const u8,
session: []const u8,
address: overview_view.Reference = undefined,
prospective: ?FirstCreation = null,
directory: []const u8,
files: Files,
command: Command,
requests: Requests = undefined,
status: Status = undefined,
screen: *Screen = undefined,
app_content: FeedView = .{ .window = undefined, .anchor = undefined },
app_document: DocumentView = .{},
app_body: AppScreen.Content = undefined,
app_input: InputArea = undefined,
thumbnails_shown: composer_thumbnails.Shown = @splat(null),
held_thumbnails: composer_thumbnails.Holding = .{},
viewer: image_viewer.Viewer = .{},
history_viewing: ?FeedView.Opened = null,
tiles: image_tiles.Selection = .{},
image_view: @import("ImageViewer.zig") = .{},
app_screen: AppScreen.Session = undefined,
app_preview: DocumentView = undefined,
app_consent: ActionConsent = .{},
app_card: PermissionCard = undefined,
app_palette: Palette = .{ .menu = undefined },
tools: background_list.State = .{},
tool_rows: background_list.Rows = .{},
app_tools: BackgroundTools = undefined,
app_info: ChatInfo = undefined,
pending: pending_command.Pending(feed_window.MessageCopy) = .{},
app_hooks: AppHooks = .{ .caps = undefined, .root = undefined, .context = undefined, .leave = undefined, .copy = undefined, .on_open = undefined },
interrupted: *client.Cancellation = undefined,
lender: Lender = quiet_overview,
input: Input = undefined,
footer: session_chrome.Footer = .{},
submission: Submission = undefined,
saved_requests: reads.SavedRequests = .{},
recover_line: [slash_commands_shared.recover_line_bytes]u8 = undefined,
reader: Task = .{},
skills: skill_completion.Reads = .{},
menu: slash_menu.Menu = .{},
skill_task: Task = .{},
skill_job: SkillJob = .{},
skill_read: SkillRead = clientSkills,
chat: chat_core.State = .{},
read: chat_core.Read = undefined,
job: Job = .{},
configure_origin: ?overview_view.RequestOrigin = null,
pieces: reads.Env.Pieces = .{},
restoring_pin: ?feed_window.Feed.Pin = null,
panel: chat_panel.Panel = .{},
open_group: @import("activity_group.zig").OpenGroup = .{},
presence: departure.Presence = .here,
clock_frames: @import("overview_frames.zig") = .{},
notice: session_chrome.Board(notice_capacity) = .{},
clear_arm: session_keys.ClearArm = .{},
failures: held_failure.Hold(failure_capacity) = .{},
chrome: SessionChrome = undefined,
line: reads.Line = .{},
hint: session_line.Hint = .{},

const too_large_advice = "\nUnset or shorten them in another shell, then run rui request recover there.";
const failure_capacity = @max(
    session_notice.max_line_bytes,
    "! ".len + client.Environment.too_large_bytes + too_large_advice.len,
);
const notice_capacity = 2048;

test "a read freezes the screen's width method, borrows HOME and asks for history tiles as the caps say" {
    const screen = try std.testing.allocator.create(Screen);
    defer std.testing.allocator.destroy(screen);
    var environment = try std.testing.environ.createMap(std.testing.allocator);
    defer environment.deinit();
    try screen.init(std.testing.io, &environment, false);
    defer screen.deinit();
    const home = "/home/a b";
    var self: Self = .{ .init = undefined, .home = home, .store = "unused", .session = "unused", .directory = "unused", .files = undefined, .command = undefined, .screen = screen };
    var caps: Caps = .{ .images = true };
    self.app_hooks.caps = &caps;
    self.init.io = std.testing.io;
    self.app_content = .{ .window = &screen.feed, .anchor = &screen.anchor };
    self.submission = .{ .io = std.testing.io, .store = "unused", .directory = "unused", .input = &self.input, .environment = .empty, .core = .{ .destination = .{ .existing = "unused" } } };
    screen.setWidth(.no_zwj);
    const job = self.freeze(readOf(&self, .tool));
    self.home = "/changed-after-freeze";
    try std.testing.expectEqual(.no_zwj, job.request.width_method);
    try std.testing.expectEqual(home.ptr, job.env.home.ptr);
    try std.testing.expect(job.request.tiles);
}

test "an opened chat of any tool profile, active or archived, in ask mode starts no Configure and sends no Message while its settings land and frames tick" {
    const Configure = struct {
        var calls: usize = 0;
        fn run(_: std.process.Init, _: client.ReadContext, _: []const u8, _: []const u8, _: reads.ConfigureAttempt) !@import("configure_outcome.zig").Completion {
            calls += 1;
            return .{ .outcome = .rejected };
        }
    };
    const profiles = [_]struct { allowed: []const []const u8, loaded: []const []const u8 }{
        .{ .allowed = &.{}, .loaded = &.{} },
        .{ .allowed = &.{"bash"}, .loaded = &.{"bash"} },
        .{ .allowed = &.{ "bash", "web_search" }, .loaded = &.{ "bash", "web_search" } },
        .{ .allowed = &.{ "bash", "find_tools" }, .loaded = &.{"find_tools"} },
    };
    for (profiles) |profile| for ([_]@import("session_archive.zig").State{ .active, .archived }) |archive_state| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        Configure.calls = 0;
        self.app_hooks.configure = Configure.run;
        const session = self.panel.status.taking().page;
        status_page.sample(session);
        session.permission = .ask;
        session.archive_state = archive_state;
        session.tools = try @import("command_input.zig").ToolsField.of(profile.allowed);
        session.loaded_tools = try @import("command_input.zig").ToolsField.of(profile.loaded);
        self.job.env.status_taken = session;
        self.job.result.status = true;
        try self.applyStatus();
        for (0..3) |_| try held.settle();
        try std.testing.expectEqual(@as(usize, 0), Configure.calls);
        try std.testing.expectEqual(.idle, self.panel.saveEffect());
        try std.testing.expect(self.pending.edit() == null);
        try std.testing.expect(!self.chat.status().inspecting);
        try std.testing.expectEqual(@as(u64, 0), self.chat.asks.sent);
        try std.testing.expect(self.submission.facts().view == null);
    };
}

fn piecesRoom(self: *Self) ?reads.Env.Pieced {
    const file = self.files.pieces orelse return null;
    return .{ .file = file, .cache = &self.pieces };
}

fn watchedMessageKey(self: *const Self) ?[36]u8 {
    const submission = self.submission.facts();
    return submission.message_key orelse submission.last_key;
}

fn scanRead(self: *Self, page: FeedPolicy.Page) @import("session_read_job.zig").Scan {
    const status = self.panel.statusRead();
    return .{
        .page = page,
        .end = self.scanCursor().end,
        .queued_line = chat_core.Read.scan(&self.chat).line_admission,
        .line_read = self.line.moment(),
        .open_status = status.owed,
        .watch_status = self.statusShown(),
        .read_tools = self.tools.shown(),
    };
}

fn scheduledRead(self: *Self, read: feed_reads.Read, page: ?FeedPolicy.Page) reads.Read {
    return switch (read) {
        .opening, .scan => .{ .activity = .{ .scan = self.scanRead(page.?), .accepted = if (read == .opening) self.submission.facts().queue.openingProbe() else null } },
        .permission => .{ .permission = .{ .scan = self.scanRead(chat_core.Read.scan(&self.chat).page), .opening_owed = self.chat.status().opening_owed } },
        .fill_above, .fill_below => if (self.screen.feed.beforeContinuation(page, self.screen.vx.caps.unicode)) |refresh|
            .{ .images = refresh }
        else
            .{ .fill = .{ .page = page.?, .members = self.screen.feed.pageMembers(read) } },
        .hint => .{ .hint = self.line.firstMessage().? },
    };
}

fn activityRead(self: *Self) reads.Read {
    const read = chat_core.Read.scan(&self.chat).read;
    return self.scheduledRead(read, FeedPolicy.request(read, self.feedState()));
}

fn freeze(self: *Self, read: reads.Read) *Job {
    std.debug.assert(self.reader.thread == null);

    self.job = .{
        .env = .{ .init = self.init, .home = self.home, .store = self.store, .session = self.session, .files = self.files, .command = self.command, .configure = self.app_hooks.configure, .requests = self.requests, .status = self.status, .interrupted = self.interrupted, .images = if (self.lender.image_store) |get| get(self.lender.context) else null, .pieces = self.piecesRoom() },
        .request = .{ .colour = self.screen.colour, .unicode_script = self.viewCaps().drawsUnicode(), .width_method = self.screen.vx.caps.unicode, .tiles = self.screen.feed.pageTiles(if (read == .fill) read.fill.page else null, self.viewCaps().placesImages()), .provider = if (self.line.connectionName()) |name| name.* else null, .expansions = self.screen.feed.expansions(), .local_message_key = self.watchedMessageKey(), .read = read },
    };

    const job = &self.job;
    if (self.app_hooks.diagrams) |diagrams| {
        job.env.diagrams = diagrams.beginRead();
    }
    if (read.activityPage() != null) {
        const status = self.panel.statusRead();
        job.env.status_shown = status.shown;
        job.env.status_taken = status.taking;
        job.env.status_actions = self.files.actions[status.slot];
    }
    return job;
}

test "a scheduled feed read builds a Read with that feed read and page, and a fill at a continued group carries its steps" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    const settled: FeedPolicy.State = .{ .opening = .ready, .now_ns = 0, .scan_due_ns = 0, .at_end = false, .low = .{ .position = 10 }, .high = .{ .position = 20 } };
    var seeking = settled;
    seeking.opening = .waiting;
    seeking.opening_before = .{ .position = 30 };
    var pieced = settled;
    pieced.low_continued = true;
    pieced.high_continues = true;
    const Case = struct { read: feed_reads.Read, state: FeedPolicy.State, opening_fill: bool = false, piece: bool = false };
    for ([_]Case{
        .{ .read = .opening, .state = settled },
        .{ .read = .scan, .state = settled },
        .{ .read = .fill_above, .state = settled },
        .{ .read = .fill_above, .state = seeking, .opening_fill = true },
        .{ .read = .fill_above, .state = pieced, .piece = true },
        .{ .read = .fill_below, .state = settled },
        .{ .read = .fill_below, .state = pieced, .piece = true },
    }) |case| {
        const page = FeedPolicy.request(case.read, case.state).?;
        try std.testing.expectEqual(case.opening_fill, page.opening_fill);
        try std.testing.expectEqual(case.piece, page.piece);
        const built = self.scheduledRead(case.read, page);
        try std.testing.expectEqual(case.read, built.purpose().pageRead().?);
        try std.testing.expectEqualDeep(page, if (built == .fill) built.fill.page else built.activity.scan.page);
    }
    const permission = self.scheduledRead(.permission, FeedPolicy.request(.permission, settled));
    try std.testing.expectEqual(ReadPhase.permission, permission.purpose().phase());
    try std.testing.expectEqual(feed_reads.Read.scan, permission.purpose().pageRead().?);
    try std.testing.expectEqualDeep(FeedPolicy.request(.scan, self.feedState()).?, permission.permission.scan.page);

    const steps: feed_window.StepRange = .{ .first = .{ .position = 2, .ordinal = 1 }, .last = .{ .position = 9, .ordinal = 1 }, .count = 8, .first_at = 1, .last_at = 9 };
    for ([_]feed_reads.Read{ .fill_above, .fill_below }) |read| {
        self.screen.feed.reopen_above = if (read == .fill_above) steps else null;
        self.screen.feed.reopen_below = if (read == .fill_below) steps else null;
        const built = self.scheduledRead(read, FeedPolicy.request(read, settled));
        try std.testing.expectEqualDeep(steps, built.fill.members.?);
    }
}

test "Enter on a feed row naming another chat follows it, as a click does" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    held.self.app_hooks.on_open = HeldFrontend.recordPeerOpen;
    try seedFeed(held.screen, "\x1b[2;8m← Received message from " ++ TerminalText.link_open ++ TerminalText.session_link ++ "m3n4p5" ++ TerminalText.link_end ++ "\x1b[4mPlan" ++ TerminalText.link_close ++ "\x1b[0m\n");
    _ = try held.draw();
    try held.keys("\x1b[Z");
    try held.keys("\r");
    try held.settle();
    try std.testing.expectEqual(@as(usize, 1), held.peer_opened);
    try std.testing.expectEqualStrings("m3n4p5", &held.peer_id);
    try std.testing.expectEqual(Outcome.returned, held.left.?);
}

test "Enter on a peer's collapsed message opens it in place instead of following the chat" {
    const summary = "preview\n" ++ View.Mark.summary ++ "┄ 9 more lines" ++ View.Mark.reset ++ "\n";
    const peer_summary = "\x1b[2;8m← Received message from " ++ TerminalText.link_open ++ TerminalText.session_link ++ "m3n4p5" ++ TerminalText.link_end ++ "\x1b[4mPlan" ++ TerminalText.link_close ++ "\x1b[0m\n" ++ summary;
    const long: View.Collapsed = .{ .position = 70, .ordinal = 0, .content = .{ .text = .{ .length = 2000, .digest = @splat(9) } } };
    const fixture = try FeedFixture.create();
    defer fixture.destroy();
    const held = fixture.held;
    held.self.app_hooks.on_open = HeldFrontend.recordPeerOpen;
    try fixture.page(.opening, &.{.{ .key = 70, .text = peer_summary, .target = long }}, true, true);
    try held.keys("\x1b[Z");
    try held.keys("\r");
    try std.testing.expectEqual(@as(usize, 0), held.peer_opened);
    try std.testing.expectEqualDeep(reads.Target{ .tool = .{ .key = .{ .position = 70 }, .open = true } }, held.self.chat.asks.queued.ready.target);
}

pub const SkillRead = *const fn (client.ReadContext, std.mem.Allocator, []const u8, skill_suggestions.Scope, []const u8) anyerror!skill_suggestions.Page;

fn clientSkills(read: client.ReadContext, gpa: std.mem.Allocator, store: []const u8, scope: skill_suggestions.Scope, prefix: []const u8) !skill_suggestions.Page {
    return read.requests().skillSuggestions(gpa, store, scope, prefix);
}

const SkillJob = struct {
    run: SkillRead = clientSkills,
    gpa: std.mem.Allocator = undefined,
    store: []const u8 = "",
    scope: skill_suggestions.Scope = undefined,
    ask: skill_completion.Ask = .{ .read = 0, .prefix = .{} },
    page: ?skill_suggestions.Page = null,

    fn work(raw: *anyopaque, task: *Task) !void {
        const job: *SkillJob = @ptrCast(@alignCast(raw));
        job.page = try job.run(task.readContext(), job.gpa, job.store, job.scope, job.ask.name());
    }
};

fn serviceSkills(self: *Self) !bool {
    var changed = false;
    if (self.skill_task.thread != null) {
        if (!self.skill_task.completed()) return false;
        const outcome = self.skill_task.join();
        const started = self.skill_task.result.started;
        timing.end(started, .skills_wait, 0);
        const applying = timing.begin();
        defer timing.end(applying, .task_apply, 0);
        const job = &self.skill_job;
        const ended: skill_completion.Reads.Ended = if (outcome) |_| .{ .answered = job.page.? } else |err| .{ .failed = .{
            .cancelled = err == error.Cancelled,
            .transport = self.skill_task.result.failure_origin == .host_transport,
            .host_linked = self.app_hooks.host != null,
        } };
        job.page = null;
        const draft = self.input.composition();
        const word = skill_completion.skillWordAt(draft.bytes, draft.cursor);
        switch (self.skills.end(job.ask, ended, if (word) |at| at.name(draft.bytes) else null)) {
            .none => {},
            .free => |unheld| {
                var freed = unheld;
                freed.deinit(self.init.gpa);
            },
            .host_lost => _ = self.hostFailure(),
        }
        outcome catch |err| if (err == error.CanonicalStoreFailure) return err;
        if (self.skills.accepted(job.ask)) frames.skills(started);
        changed = true;
    }
    const draft = self.input.composition();
    const word = skill_completion.skillWordAt(draft.bytes, draft.cursor);
    const ask = self.skills.next(if (word) |at| at.name(draft.bytes) else null, self.upgradeHeld() or self.hostHeld()) orelse return changed;
    const scope: skill_suggestions.Scope = if (self.prospective) |*draft_session| .{ .workspace = draft_session.workspacePath() } else .{ .session = self.session };
    self.skill_job = .{ .run = self.skill_read, .gpa = self.init.gpa, .store = self.store, .scope = scope, .ask = ask };
    self.skill_task.start(self.init.io, &self.skill_job, SkillJob.work) catch |err| {
        _ = self.skills.end(ask, .{ .failed = .{} }, null);
        return err;
    };
    return changed;
}

fn dropSkills(self: *Self) ?anyerror {
    self.menu.reset(self.init.gpa);
    self.skill_task.cancel();
    const ended = self.skill_task.join();
    if (self.skill_job.page) |*page| page.deinit(self.init.gpa);
    self.skill_job.page = null;
    if (self.skills.reset()) |page| {
        var held = page;
        held.deinit(self.init.gpa);
    }
    ended catch |err| if (err == error.CanonicalStoreFailure) return err;
    return null;
}

fn launch(self: *Self, job: *const Job) !void {
    try self.launchWith(job, reads.run);
}

pub fn launchWith(self: *Self, job: *const Job, worker: Task.Run) !void {
    std.debug.assert(self.reader.thread == null and job == &self.job);
    try self.startTask(job.request.read.purpose(), &self.job, worker);
}

fn attachedReference(self: *const Self) ?overview_view.Reference {
    return if (self.session.len == session_id.bytes) self.session[0..session_id.bytes].* else null;
}

fn chatReference(self: *const Self) overview_view.Reference {
    return self.attachedReference() orelse @splat(0);
}

fn reportToOverview(self: *Self, input: overview_view.ConversationInput) !overview_view.IntentAdmission {
    return self.lender.step(self.lender.context, .{ .work = self.shownWork(), .reference = self.chatReference(), .input = input });
}

fn connectionFacts(self: *const Self) client_core.Connection {
    return self.lender.connection(self.lender.context, self.attachedReference());
}

fn startTask(self: *Self, purpose: chat_core.Purpose, context: *anyopaque, worker: Task.Run) !void {
    try self.reader.start(self.init.io, context, worker);
    self.read = if (self.lender.read_started) |started|
        started(self.lender.context, &self.chat, self.attachedReference(), purpose)
    else
        chat_core.Read.start(&self.chat, purpose, self.connectionFacts().instance, null);
}

pub fn wakeFacts(self: *Self) client_core.Chat {
    return .{
        .state = &self.chat,
        .turn = self.turnFacts(),
        .demand = self.readDemand(),
        .recall = self.input.recall,
        .can_install = !self.chat.status().staged or self.app_hooks.root.canInstall(),
    };
}

pub fn heldHistoryImages(self: *const Self) feed_window.Window.HeldImages {
    return self.screen.feed.heldImages();
}

pub const Lender = struct {
    context: *anyopaque,
    image_directory: []const u8 = "",
    step: *const fn (context: *anyopaque, event: overview_view.Conversed) anyerror!overview_view.IntentAdmission,
    line: *const fn (context: *anyopaque, reference: overview_view.Reference, can_stop: bool) Said,
    observed: *const fn (context: *anyopaque, event: overview_view.Observed) anyerror!void,

    connection: *const fn (*anyopaque, ?overview_view.Reference) client_core.Connection,
    archive_state: ?*const fn (*anyopaque, overview_view.Reference) ChatInfo.SaveState = null,
    configure_keys: ?*const fn (*anyopaque, overview_view.Reference, *[overview_view.max_requests]@import("configure_outcome.zig").Original) usize = null,
    configure_latest: ?*const fn (*anyopaque, overview_view.Reference) ?@import("configure_outcome.zig").Original = null,
    models: ?*const fn (*anyopaque) ModelChoice.Snapshot = null,
    ask_models: ?*const fn (*anyopaque, overview_view.ModelRequest) void = null,
    image_store: ?*const fn (*anyopaque) ?draft_image_store.Store = null,
    read_started: ?*const fn (*anyopaque, *chat_core.State, ?overview_view.Reference, chat_core.Purpose) chat_core.Read = null,

    pub const Said = overview_view.Said;
};

const Viewing = union(image_viewer.Shown) { draft: usize, history: FeedView.Opened };

pub const Outcome = departure.Outcome;

pub fn begin(self: *Self, init: std.process.Init, store: []const u8, session: []const u8, directory: []const u8, files: Files, command: Command, requests: Requests, status: Status, screen: *Screen, interrupted: *client.Cancellation, lender: Lender) void {
    self.* = .{ .init = init, .home = init.environ_map.get("HOME") orelse "", .store = store, .session = session, .directory = directory, .files = files, .command = command, .requests = requests, .status = status, .screen = screen, .interrupted = interrupted, .lender = lender };
    if (session.len == session_id.bytes) {
        self.address = session[0..session_id.bytes].*;
        self.session = &self.address;
    }
    self.startInput();
    self.submission = .{ .io = init.io, .store = store, .directory = directory, .image_directory = lender.image_directory, .input = &self.input, .environment = .{ .map = init.environ_map }, .core = .{ .destination = if (session.len == 0) .prospective else .{ .existing = self.session }, .retain_message = true } };
    self.app_content = .{ .window = &screen.feed, .anchor = &screen.anchor, .clipboard = &self.app_hooks.clipboard, .handler = .{ .userdata = self, .on_open = appOpen, .on_external = appExternal, .on_copy = appCopyMessage, .on_error_copy = appCopyError, .on_notice = appNotice, .on_scroll = appDragScroll, .on_action = appAction, .on_focus = appFocusFeed, .on_retry = appRetry, .on_image = appImage, .quote = .{ .begin = appQuoteBegin, .insert = appQuoteInsert } } };
    self.app_input = .{ .composer = .{ .editor = self.input.editor() } };
    self.app_document = .{ .clipboard = &self.app_hooks.clipboard, .handler = .{ .userdata = self, .on_open = appOpen, .on_notice = appNotice, .on_scroll = appDragScroll } };
    self.app_body = .{ .shown = self.app_content.widget() };
    self.app_screen = .{ .content = &self.app_body, .input = self.app_input.widget(), .userdata = self, .on_event = appEvent };
}

pub fn attachVisit(self: *Self, state: *const overview_view.State) void {
    client_core.Chat.attach(state, &self.chat);
}

pub fn bindVisit(self: *Self, state: *overview_view.State, links: *@import("session_follow.zig").Follow, placed: overview_view.Opening.Placement) void {
    self.restoring_pin = null;
    client_core.Chat.bind(state, &self.chat, links, placed);
}

pub fn retryOpening(self: *Self) void {
    self.chat.update(.retry_opening);
}

pub const ReadingPosition = @import("relaunch_window.zig").ReadingPosition;

pub fn readingPosition(self: *const Self) ?ReadingPosition {
    if (self.session.len != session_id.bytes) return null;
    const saved: ReadingPosition = .{ .session = self.session[0..session_id.bytes].*, .pin = self.restoring_pin orelse switch (self.screen.anchor.anchor) {
        .end => return null,
        .at => |pin| pin,
    } };
    return if (saved.valid()) saved else null;
}

pub fn restoreReadingPosition(self: *Self, saved: ReadingPosition) void {
    if (!saved.valid() or !std.mem.eql(u8, &saved.session, self.session) or self.chat.status().revealing) return;
    self.revealActivity(saved.pin.key);
    self.restoring_pin = saved.pin;
}

fn cancelReadingPosition(self: *Self) void {
    if (self.restoring_pin != null) self.dropOpenRequest();
}

fn installReadingPosition(self: *Self) bool {
    const pin = self.restoring_pin orelse return false;
    const window = &self.screen.feed;
    if (window.indexOf(pin.key) == null) return false;
    const anchor = &self.screen.anchor;
    anchor.* = .{ .anchor = .{ .at = pin } };
    const entries = window.anchored(anchor, self.screen.textLayout(), self.app_content.presentation());
    anchor.replace(entries[window.indexOf(anchor.anchor.at.key).?]);
    self.cancelReadingPosition();
    return true;
}

pub fn revealActivity(self: *Self, key: feed_window.Key) void {
    self.restoring_pin = null;
    self.chat.update(.{ .reveal = key });
}

pub fn cancelReveal(self: *Self) void {
    if (self.chat.status().revealing) self.dropOpenRequest();
}

pub fn openDraft(self: *Self, creation: FirstCreation, retained: ?session_drafts.Draft) void {
    std.debug.assert(self.session.len == 0);
    self.prospective = creation;
    self.chat.update(.draft);
    if (retained) |draft| {
        defer self.init.gpa.free(draft.snapshot.bytes);
        self.input.restoreWithImages(draft.snapshot, draft.images);
    }
}

pub fn isDraft(self: *const Self) bool {
    return self.prospective != null;
}

pub fn draftCreation(self: *const Self) ?FirstCreation {
    return self.prospective;
}

pub const HostAccess = struct {
    context: *anyopaque,
    held: *const fn (*anyopaque) bool,
    lost: *const fn (*anyopaque) void,
    startable: *const fn (*anyopaque) bool,
    start: *const fn (*anyopaque, *vxfw.EventContext) anyerror!bool,
    notice: *const fn (*anyopaque) ?vxfw.Widget,
};

pub const AppHooks = struct {
    clipboard: @import("Clipboard.zig") = .{},
    host: ?HostAccess = null,
    configure: ?reads.Configure = null,
    drafts: ?*session_drafts.Drafts = null,
    caps: *const Caps,
    root: Root.Link,
    context: *anyopaque,
    leave: *const fn (*anyopaque, *vxfw.EventContext, Outcome) anyerror!void,
    copy: *const fn (*anyopaque, std.Io.File, u64, u64) anyerror!void,
    on_open: *const fn (*anyopaque, *vxfw.EventContext, *const [session_id.bytes]u8) anyerror!void,
    created: ?*const fn (*anyopaque, Created) anyerror!void = null,
    defaults_revision: ?*const fn (*anyopaque) anyerror!u64 = null,
    connections: ?*const fn (*anyopaque) @import("connection_names.zig").NameSet = null,
    keep_prospect: ?*const fn (*anyopaque, *const FirstCreation, Input.Snapshot, []const Input.Image) anyerror!void = null,
    keep_image: ?*const fn (*anyopaque, Input.Image, []const u8) anyerror!void = null,
    thumbnails: ?*const fn (*anyopaque, []const feed_window.Image) composer_thumbnails.Shown = null,
    thumbnails_retry: ?*const fn (*anyopaque) void = null,
    diagrams: ?*@import("diagram_feed.zig").Diagrams = null,
    thumbnail_at: ?*const fn (*anyopaque, [32]u8) ?vaxis.Image = null,
    notice: ?Say = null,
};

fn viewCaps(self: *const Self) Caps {
    return self.app_hooks.caps.*;
}

fn cancelSelections(self: *Self, scope: enum { selection, interaction }) bool {
    const content = switch (scope) {
        .selection => self.app_content.cancelSelection(),
        .interaction => self.app_content.cancelInteraction(),
    };
    const document = self.app_document.cancelSelection();
    const preview = self.app_preview.cancelSelection();
    return content or document or preview;
}

fn cancelPointerSelection(raw: *anyopaque) void {
    const self: *Self = @ptrCast(@alignCast(raw));
    _ = self.cancelSelections(.selection);
}

const Landing = @import("chat_open.zig").Landing;

fn landing(raw: *anyopaque, required: ?@import("overview_search.zig").Activity) Landing {
    const self: *Self = @ptrCast(@alignCast(raw));
    const key = if (required) |hit| feed_window.Key.init(hit.position, hit.ordinal) else null;
    return chat_core.Read.location(&self.chat, self.pagePlace(), self.app_consent.asking(), key).landing;
}

fn permissionSelector(raw: *anyopaque) ?Root.PermissionSelector {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (!self.app_consent.asking() or self.app_consent.focus() != .selector) return null;
    return .{ .widget = self.app_card.widget(), .origin = .{ .row = self.app_card.choice_row orelse return null, .col = 0 } };
}

fn hiddenFrame(raw: *anyopaque) void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (self.history_viewing == null) if (self.app_hooks.diagrams) |diagrams| {
        _ = diagrams.finishFrame(null, .{}, true);
    };
    self.app_content.retireFrame();
    self.app_info.retireFrame();
    self.clock_frames.dueAt(null);
    _ = self.cancelSelections(.interaction);
}

fn cancelFooterChoice(raw: *anyopaque) void {
    const self: *Self = @ptrCast(@alignCast(raw));
    _ = self.footer.update(.drop);
}

fn focusChanged(raw: *anyopaque) void {
    const self: *Self = @ptrCast(@alignCast(raw));
    _ = self.cancelSelections(.selection);
    cancelFooterChoice(raw);
    self.notice.update(.dismiss);
    self.feedEntered();
}

fn feedEntered(self: *Self) void {
    if (self.app_hooks.root.input().mainField() == .feed and self.app_content.selectedSpot() == null) _ = self.feedKey(.next);
}

fn modalFocus(raw: *anyopaque) bool {
    const self: *Self = @ptrCast(@alignCast(raw));
    return self.keptViewing() != null or self.panel.covers(self.app_info.standaloneOpen());
}

fn acceptsTab(raw: *anyopaque) bool {
    const self: *Self = @ptrCast(@alignCast(raw));
    const source = self.menuSource();
    const row = self.menu.refreshing(source) or if (self.drawnRow(source)) |offer| offer == .accepted else false;
    return (slash_menu.Tab{ .row = row, .typed = self.input.textTyped(), .asking = self.app_consent.asking() }).takes();
}

fn focusCandidates(raw: *anyopaque, items: *[std.enums.values(@import("app_input.zig").Target).len]Root.Candidate) Root.Projection {
    const self: *Self = @ptrCast(@alignCast(raw));
    const candidates = [_]Root.Candidate{
        .{ .target = .feed, .widget = self.app_content.widget() },
        .{ .target = .input, .widget = self.app_input.composer.widget(), .pointer_cover = self.app_input.facts },
        .{ .target = .back, .widget = self.chrome.focusWidget(.back).?, .activate = @import("Chip.zig").activate },
        .{ .target = .connection, .widget = self.chrome.focusWidget(.connection).?, .activate = @import("Chip.zig").activate },
        .{ .target = .model, .widget = self.chrome.focusWidget(.model).?, .activate = @import("Chip.zig").activate },
        .{ .target = .effort, .widget = self.chrome.focusWidget(.effort).?, .activate = @import("Chip.zig").activate },
        .{ .target = .info, .widget = self.chrome.focusWidget(.info).?, .activate = @import("Chip.zig").activate },
        .{ .target = .latest, .widget = self.chrome.focusWidget(.latest).?, .activate = @import("Chip.zig").activate },
        .{ .target = .details, .widget = self.chrome.focusWidget(.details).?, .activate = @import("Chip.zig").activate },
        .{ .target = .needs, .widget = self.chrome.focusWidget(.needs).?, .activate = @import("Chip.zig").activate },
        .{ .target = .tools, .widget = self.chrome.focusWidget(.tools).?, .activate = @import("Chip.zig").activate },
        .{ .target = .stop, .widget = self.chrome.focusWidget(.stop).?, .activate = @import("Chip.zig").activate },
    };
    @memcpy(items[0..candidates.len], &candidates);
    return .{ .len = candidates.len, .modal = modalFocus(self) };
}

pub fn attach(self: *Self, hooks: AppHooks) Root.Attachment {
    self.app_hooks = hooks;
    if (hooks.notice) |said| self.notice.update(.{ .post = said }) else self.notice.update(.withdraw);
    hooks.root.ownSessionFocus(.{ .context = self, .changed = focusChanged, .cancel_footer_choice = cancelFooterChoice, .hidden_frame = hiddenFrame, .cancel_pointer = cancelPointerSelection, .accepts_tab = acceptsTab, .modal = modalFocus, .cover = imageCover, .candidates = focusCandidates, .permission_selector = permissionSelector, .clipboard = .{ .target = clipboardTarget, .paste = pasteClipboard } });
    self.app_info = .{ .backend = self.infoBackend(), .home = self.home };
    if (self.prospective == null) if (hooks.drafts) |drafts| if (drafts.take(self.init.gpa, self.session)) |draft| {
        defer self.init.gpa.free(draft.snapshot.bytes);
        self.input.restoreWithImages(draft.snapshot, draft.images);
    };
    self.screen.setWidth(self.viewCaps().measure());
    self.app_preview = .{ .clipboard = &self.app_hooks.clipboard, .more = true, .handler = .{ .userdata = self, .on_notice = appNotice, .on_scroll = appDragScroll, .on_continue = appPreviewClick } };
    self.app_card = .{ .consent = &self.app_consent, .body = self.app_preview.widget(), .userdata = self, .on_outcome = appConsentOutcome };
    self.app_input.card = &self.app_card;
    self.app_palette = .{ .menu = &self.menu, .userdata = self, .on_select = appSelectCommand };
    self.app_tools = .{ .state = &self.tools, .rows = &self.tool_rows, .userdata = self, .on_stop = toolStopClick };
    self.chrome = .init(.{ .userdata = self, .recovery = .init(.{ .retry = chromeClick(.{ .recovery = .retry }), .discard = chromeClick(.{ .recovery = .discard }), .status = chromeClick(.{ .recovery = .status }) }), .stop = chromeClick(.{ .action = .stop }), .back = chromeClick(.{ .action = .close }), .latest = chromeClick(.{ .action = .latest }), .status_page = chromeClick(.status), .details = chromeClick(.details), .tools = chromeClick(.tools), .pick = chromeClick(.footer_pick), .close = chromeClick(.footer_close), .connection = chromeClick(.{ .footer = .connection }), .model = chromeClick(.{ .footer = .model }), .effort = chromeClick(.{ .footer = .effort }) });
    return self.rootAttachment();
}

fn rootAttachment(self: *Self) Root.Attachment {
    return .{ .widget = self.widget(), .readiness = .{ .staged = landing }, .keys = self.keyOwner() };
}

fn toPanel(self: *Self, event: chat_panel.Panel.Event) void {
    if (self.panel.update(event) == .poll_now) self.chat.update(.poll_now);
}

fn openInfo(self: *Self, ctx: *vxfw.EventContext) !void {
    if (self.panel.shown() or self.prospective != null) return;
    self.closePresentation();
    self.toPanel(.open);
    self.app_hooks.root.input().invalidateClipboardDestination();
    if (self.panel.statusPage() != null) self.app_info.refresh();
    ctx.redraw = true;
}

fn requestFooterChoice(self: *Self, field: ?session_chrome.FooterField) void {
    if (session_keys.footer(&self.footer, self.app_hooks.root.input(), self.footerKeyFacts(), .{ .click = field }) == .open_choice) self.prepareFooterChoice();
}

fn footerClick(self: *Self, ctx: *vxfw.EventContext, field: ?session_chrome.FooterField) !void {
    self.requestFooterChoice(field);
    try self.openFooterChoice(ctx);
}

fn footerKeyFacts(self: *const Self) session_keys.FooterFacts {
    return .{ .has_effort = self.hasEffort(), .opens = !self.panel.shown() and !self.app_info.saving() and !self.firstPending() };
}

fn hasEffort(self: *const Self) bool {
    return session_chrome.Footer.offersEffort(self.footerFacts());
}

fn prepareFooterChoice(self: *Self) void {
    self.app_info.closeStandaloneChoice();
    if (self.prospective != null) {
        if (self.footer.waitsForModels()) if (self.lender.ask_models) |ask| ask(self.lender.context, .list);
        return;
    }
    if (self.panel.statusPage() != null) self.app_info.refresh();
    self.toPanel(.ask);
}

fn startFooterChoice(self: *Self, ctx: *vxfw.EventContext) !void {
    self.prepareFooterChoice();
    try self.openFooterChoice(ctx);
}

pub fn closePresentation(self: *Self) void {
    self.app_info.closeStandaloneChoice();
    _ = self.footer.step(self.app_hooks.root.input(), false, .escape);
    self.toPanel(.close);
}

fn closeStandaloneChoice(self: *Self, ctx: *vxfw.EventContext) !void {
    if (self.app_info.standaloneField() == null) return;
    self.closePresentation();
    try ctx.requestFocus(self.app_input.composer.widget());
}

fn openFooterChoice(self: *Self, ctx: *vxfw.EventContext) !void {
    const field = self.footer.update(.{ .settle = .{
        .info_read = self.prospective != null or self.app_info.hasRead(),
        .busy = self.firstPending(),
        .models_ready = if (self.lender.models) |snapshot| snapshot(self.lender.context).ready else true,
    } }) orelse return;
    const choice_was_open = self.app_info.standaloneOpen();
    defer if (!choice_was_open and self.app_info.standaloneOpen()) self.app_hooks.root.input().invalidateClipboardDestination();
    self.app_info.present(self.infoProps(self.nowMs()));
    try self.app_info.openStandaloneChoice(ctx, switch (field) {
        .connection => .connection,
        .model => .model,
        .effort => .effort,
    });
}

fn servedConnections(self: *const Self) @import("connection_names.zig").NameSet {
    return if (self.app_hooks.connections) |served| served(self.app_hooks.context) else .{};
}

fn knownServed(self: *const Self) ?@import("connection_names.zig").NameSet {
    const served = self.app_hooks.connections orelse return null;
    return served(self.app_hooks.context);
}

fn firstReady(self: *const Self) bool {
    const draft = self.prospective orelse return true;
    const served = self.knownServed();
    return draft.ready(if (served) |*names| names else null);
}

pub fn modelTarget(self: *const Self) ?@import("model_picker.zig").Target {
    if (self.prospective) |*draft| return draft.target();
    if (self.panel.statusPage() != null or self.app_info.standaloneOpen()) {
        if (self.app_info.modelTarget()) |target| return target;
    }
    const provider = self.line.connectionName() orelse return null;
    return .init(provider.*, self.line.route().model);
}

fn currentModels(self: *const Self) ModelChoice.Snapshot {
    return if (self.lender.models) |read_models| read_models(self.lender.context) else .{};
}

fn footerFacts(self: *const Self) ?@import("session_line.zig").Facts {
    const served = self.servedConnections();
    if (self.prospective) |*draft| {
        const known = self.knownServed();
        return self.line.footer(.{ .home = self.home, .served = &served, .updating = false, .draft = draft.footer(if (known) |*names| names else null, self.firstPending(), self.currentModels()) });
    }
    return self.line.footer(.{ .home = self.home, .served = &served, .updating = self.panel.currentUnknown() });
}

fn configureIntent(buffer: []u8, edit: ChatInfo.Edit) []const u8 {
    const value: []const u8 = switch (edit) {
        .effort => |effort| if (effort) |value| @tagName(value) else "model default",
        .permission => |permission| @tagName(permission),
        .model, .label => |text| text,
        .tools => return "tools (see the saved request)",
    };
    return switch (edit) {
        inline else => |_, tag| configure_outcome.Intent.words(buffer, @tagName(tag) ++ ": ", value),
    };
}

fn reserveConfigure(self: *Self, intent: []const u8, remember_chat: bool) !overview_view.IntentAdmission {
    var reservation: @import("configure_outcome.zig").Intent = .{ .text = intent };
    if (remember_chat and self.app_hooks.defaults_revision != null) if (self.line.connectionName()) |connection| {
        reservation.remember = .{ .connection = connection.*, .revision = self.preferencesRevision() };
    };
    const result = try self.reportToOverview(.{ .configure = .{ .reserve = reservation } });
    if (result != .reserved) return .refused;
    self.configure_origin = result.reserved;
    return .admitted;
}

fn finishConfigure(self: *Self, completion: @import("configure_outcome.zig").Completion) !void {
    if (self.panel.saveEffect() != .configure) return;
    const origin = self.configure_origin orelse return;
    self.configure_origin = null;
    _ = try self.reportToOverview(.{ .configure = .{ .completed = .{ .origin = origin, .completion = completion } } });
    self.toPanel(.{ .save = .{ .edit_done = completion.settled() } });
}

fn configureJob(self: *const Self) bool {
    return switch (self.job.request.read) {
        .inspection => |inspection| switch (inspection) {
            .edit => true,
            .command => |command| command.configure != null,
            .copy_answer, .copy_message, .requests => false,
        },
        else => false,
    };
}

fn infoBackend(self: *Self) ChatInfo.Backend {
    const Backend = struct {
        fn owner(raw: *anyopaque) *Self {
            return @ptrCast(@alignCast(raw));
        }
        fn read(raw: *anyopaque, session: *status_page.Session) !void {
            const frontend = owner(raw);
            const shown = frontend.panel.statusPage() orelse return error.Unread;
            session.* = shown.*;
        }
        fn configure(raw: *anyopaque, edit: ChatInfo.Edit) !void {
            const frontend = owner(raw);
            try frontend.infoMaySave();
            try frontend.pending.queueEdit(edit);
            errdefer _ = frontend.pending.takeEdit();
            const held = frontend.pending.edit().?;
            var intent_buffer: [1024]u8 = undefined;
            if (try frontend.reserveConfigure(configureIntent(&intent_buffer, held), held == .model or held == .effort) != .admitted) return error.Busy;
            frontend.toPanel(.{ .save = .{ .started = if (frontend.app_info.standaloneField() != null) .footer_edit else .edit } });
        }
        fn chooseDraft(raw: *anyopaque, edit: ChatInfo.DraftEdit) !void {
            const frontend = owner(raw);
            if (frontend.firstPending() or frontend.upgradeHeld()) return error.Busy;
            const creation = if (frontend.prospective) |*value| value else return error.DraftClosed;
            const known = frontend.knownServed();
            const served = if (known) |*names| names else null;
            switch (edit) {
                .connection => |connection| {
                    if (try creation.chooseConnection(connection, served) == .model_cleared) frontend.requestFooterChoice(.model);
                },
                .model => |model| try creation.chooseModel(model, served),
                .effort => |effort| try creation.chooseEffort(effort, served),
            }
        }
        fn archive(raw: *anyopaque) !overview_view.IntentAdmission {
            const frontend = owner(raw);
            frontend.infoMaySave() catch return .refused;
            const admission = try frontend.archive();
            if (admission == .admitted) frontend.toPanel(.{ .save = .{ .started = .archive } });
            return admission;
        }
        fn copy(raw: *anyopaque, ctx: *vxfw.EventContext) !void {
            const frontend = owner(raw);
            try frontend.infoMaySave();
            try frontend.clickCommand(ctx, "/copy");
            frontend.toPanel(.{ .save = .{ .started = .copy } });
        }
        fn models(raw: *anyopaque) ModelChoice.Snapshot {
            return owner(raw).currentModels();
        }
        fn askModels(raw: *anyopaque, request: overview_view.ModelRequest) void {
            const frontend = owner(raw);
            if (frontend.lender.ask_models) |ask| ask(frontend.lender.context, request);
        }
    };
    return .{ .context = self, .read = Backend.read, .configure = Backend.configure, .archive = Backend.archive, .copy_last_answer = Backend.copy, .models = Backend.models, .ask_models = Backend.askModels, .choose_draft = Backend.chooseDraft };
}

pub fn infoProps(self: *Self, now_ms: u64) ChatInfo.Props {
    return .{
        .caps = self.viewCaps(),
        .copied = self.notice.showsPanelCopy(now_ms),
        .draft = if (self.prospective) |*creation| draft: {
            const known = self.knownServed();
            break :draft creation.settings(if (known) |*names| names else null, self.servedConnections(), self.firstPending(), self.currentModels());
        } else null,
        .save = self.infoSaveState(),
        .configure_latest = if (self.lender.configure_latest) |latest| latest(self.lender.context, self.chatReference()) else null,
    };
}

fn infoSaveState(self: *Self) ChatInfo.SaveState {
    if (self.panel.saveEffect() == .archive) return if (self.lender.archive_state) |read_state| switch (read_state(self.lender.context, self.chatReference())) {
        .idle, .pending => .pending,
        .saved => .saved,
        .failed, .unconfirmed => .failed,
    } else .pending;
    return info_save.saveState(self.panel.saveEffect());
}

pub fn archiveAnswered(self: *Self, result: overview_view.ArchiveResult) void {
    if (self.panel.saveEffect() != .archive or !std.mem.eql(u8, self.session, &result.request.reference)) return;
    self.toPanel(.{ .save = .{ .archive_answered = switch (result.outcome) {
        .completed, .accepted => .requested,
        .failed, .unconfirmed, .not_sent => .failed,
    } } });
}

fn infoMaySave(self: *const Self) !void {
    return info_save.maySave(.{ .host = self.hostHeld(), .upgrade = self.upgradeHeld(), .opening = self.chat.status().opening_owed, .command = self.commandActive(), .intent = self.submission.facts().view != null, .saving = info_save.saving(self.panel.saveEffect()) });
}

fn showSubmissionFailure(self: *Self) !void {
    self.dropOpenRequest();
    const file = self.files.details;
    try file.setLength(self.init.io, 0);
    try self.init.io.vtable.fileSeekTo(self.init.io.userdata, file, 0);
    var buffer: [4096]u8 = undefined;
    var output = file.writerStreaming(self.init.io, &buffer);
    try reads.writeSubmission(self.composeFacts().inspection(), if (self.heldFailure()) |failure| failure.page else null, &output.interface);
    try output.flush();
    _ = try self.screen.show(.{ .details = .{ .file = .{ .io = self.init.io, .file = file } } });
}

const Click = union(enum) {
    action: ConversationAction,
    status,
    footer: session_chrome.FooterField,
    footer_pick,
    footer_close,
    details,
    recovery: session_notice.Key,
    tools,
};

fn submissionPresentation(self: *const Self, view: ?Submission.View, stoppable: bool) session_notice.Presentation {
    const approval: session_notice.Approval = if (self.app_consent.asking())
        .{ .here = .{ .visible = self.screen.view == .action } }
    else if (self.composeFacts().waiting())
        .{ .elsewhere = .{ .stoppable = stoppable } }
    else
        .none;
    return session_notice.presentation(self.chat.status().opening_owed, approval, self.failures.original(view));
}

fn chromeClick(comptime click: Click) *const fn (*anyopaque, *vxfw.EventContext) anyerror!void {
    return struct {
        fn run(raw: *anyopaque, ctx: *vxfw.EventContext) !void {
            const self: *Self = @ptrCast(@alignCast(raw));
            if (self.presence != .here) return;
            const original: ?[]const u8 = if (click == .recovery or click == .details) original: {
                const view = self.submission.facts().view orelse return;
                const said = self.lender.line(self.lender.context, self.chatReference(), self.chat.status().work.stoppable());
                const action = self.submissionPresentation(view, said.stoppable).action orelse return;
                if (click == .recovery and click.recovery != action) return;
                break :original self.chrome.recoveryFor(view, action) orelse return;
            } else null;
            self.notice.update(.dismiss);
            switch (click) {
                .action => |action| try self.perform(action),
                .status => try self.openInfo(ctx),
                .footer => |field| try self.edgePress(ctx, switch (field) {
                    .connection => .connection,
                    .model => .model,
                    .effort => .effort,
                }),
                .footer_close => try self.closeStandaloneChoice(ctx),
                .footer_pick => if (self.app_info.standaloneOpen()) {
                    self.app_info.present(self.infoProps(self.nowMs()));
                    try self.app_info.standaloneWidget().handleEvent(ctx, .{ .key_press = .{ .codepoint = vaxis.Key.enter } });
                },
                .tools => try self.edgePress(ctx, .tools),
                .details, .recovery => switch (if (click == .details) session_notice.Key.status else click.recovery) {
                    .retry => try self.performFor(.recover, original),
                    .discard => try self.clickCommand(ctx, "/discard"),
                    .status => {
                        try self.showSubmissionFailure();
                        try self.app_hooks.root.focusInput(ctx);
                    },
                },
            }
            ctx.redraw = true;
            try self.afterInput(ctx);
        }
    }.run;
}

const EdgeView = session_chrome.EdgeView;

fn edgeShown(self: *const Self) ?EdgeView {
    if (self.app_info.standaloneOpen()) return switch (self.app_info.standaloneField().?) {
        .connection => .connection,
        .model => .model,
        .effort => .effort,
    };
    return if (self.tools.shown()) .tools else null;
}

fn edgePress(self: *Self, ctx: *vxfw.EventContext, pressed: EdgeView) !void {
    switch (disclosure.press(EdgeView, self.edgeShown(), pressed)) {
        .close => |view| switch (view) {
            .tools => try self.toolsEvent(.close),
            .connection, .model, .effort => try self.closeStandaloneChoice(ctx),
        },
        .open => |view| switch (view) {
            .tools => {
                if (self.app_info.standaloneOpen()) try self.closeStandaloneChoice(ctx);
                try self.toolsEvent(.open);
            },
            .connection, .model, .effort => {
                try self.toolsEvent(.close);
                try self.footerClick(ctx, switch (view) {
                    .connection => .connection,
                    .model => .model,
                    .effort => .effort,
                    .tools => unreachable,
                });
            },
        },
    }
    if (pressed == .tools) try self.app_hooks.root.focusInput(ctx);
}

fn clickCommand(self: *Self, ctx: *vxfw.EventContext, text: []const u8) !void {
    if (!self.pending.admitsCommand()) return self.sayBusy();
    try self.slashCommand(ctx, text);
}

fn admits(self: *const Self, message: bool) Input.Admits {
    return .{ .message = message, .command = self.pending.admitsCommand() };
}

fn composeFacts(self: *const Self) chat_compose.Facts {
    return self.chat.status().composer(self.submission.facts(), .{
        .command_queued = !self.pending.admitsCommand(),
        .upgrade = self.upgradePhase(),
        .saving = self.pending.edit() != null,
        .host_held = self.hostHeld(),
        .first_ready = self.firstReady(),
        .reading_permission = self.reader.thread != null and self.job.request.read == .permission,
        .approvals = self.app_consent.offers(),
    });
}

fn sayBusy(self: *Self) void {
    const facts = self.composeFacts();
    switch (facts.busy()) {
        .refresh => self.refreshAcceptedMessage(),
        .missing => {
            const known = self.knownServed();
            self.notice.update(.{ .post = Say.attention(self.prospective.?.missing(if (known) |*names| names else null)) });
        },
        .refused => |refusal| {
            if (refusal == .host) _ = self.hostFailure();
            self.notice.update(.{ .post = if (refusal == .upgrade) session_upgrade.refusal(facts.upgrade) else session_notice.busy(.{ .refusal = refusal, .held = self.failures.original(facts.original) }) });
        },
    }
}

pub fn titleName(self: *const Self) []const u8 {
    if (self.prospective != null) return "New chat";
    return self.line.title(self.hint.line(), self.session);
}

fn nowMs(self: *const Self) u64 {
    return @intCast(@max(std.Io.Clock.real.now(self.init.io).toMilliseconds(), 0));
}

pub fn widget(self: *Self) vxfw.Widget {
    return .{ .userdata = self, .captureHandler = appCapture, .eventHandler = appEvent, .drawFn = appDraw };
}

fn bodyVisible(self: *const Self) bool {
    return self.presence == .here and !self.panel.covers(self.app_info.standaloneOpen()) and self.app_hooks.root.sessionMain();
}

fn liveSurface(self: *const Self) screen_view.Surface {
    return screen_view.surface(self.surfaceFacts());
}

fn surfaceFacts(self: *const Self) screen_view.Facts {
    const input = self.app_hooks.root.input();
    return .{ .shown = self.bodyVisible(), .view = self.screen.view, .asking = self.app_consent.asking(), .focused = input.mainFocused(), .pasting = input.inPaste() };
}

fn selectionContextActive(self: *const Self) bool {
    return self.liveSurface() == .feed;
}

fn advanceViews(self: *Self, ctx: *vxfw.EventContext, now_ms: u64) !void {
    if (self.presence != .here) return;
    const live = self.liveSurface();
    if (live != .preview and self.app_preview.cancelSelection()) ctx.redraw = true;
    if (live != .document and self.app_document.cancelSelection()) ctx.redraw = true;
    try self.app_content.expireReveal(ctx, now_ms);
    if (live == .feed) return self.app_content.advanceDrag(ctx, now_ms);
    if (self.app_content.cancelSelection()) ctx.redraw = true;
    switch (live) {
        .preview => try self.app_preview.advance(ctx, now_ms, self.screen.shownPage()),
        .document => try self.app_document.advance(ctx, now_ms, self.screen.shownPage()),
        .feed, .none => {},
    }
}

fn blurDraft(self: *Self) bool {
    if (!self.input.isPasting()) return false;
    const blurred = self.input.appEvent(conversation_keys, .focus_out, self.app_hooks.root.input().inPaste(), self.admits(false));
    if (blurred == .editor and blurred.editor == .refused) self.notice.update(.{ .post = refusedNotice(blurred.editor.refused) });
    return true;
}

fn appCapture(raw: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (event == .mouse and event.mouse.type == .press) self.cancelReadingPosition();
    if (event == .focus_out) {
        if (self.keptViewing()) |viewing| _ = self.image_view.handle(viewing, event);
        if (self.blurDraft()) ctx.redraw = true;
        if (self.cancelSelections(.interaction)) ctx.redraw = true;
        return;
    }
    const mouse = if (event == .mouse) event.mouse else return;
    if (self.app_hooks.root.input().onMain()) {
        if (self.keptViewing()) |viewing| return self.viewerEvent(ctx, event, viewing);
    }
    if (self.app_content.capturePointerLifecycle(ctx, mouse)) return;
    if (mouse.type == .press or mouse.type == .motion) return;
    if (!self.app_content.capturesSelection()) return;
    if (!self.selectionContextActive()) {
        if (self.app_content.cancelSelection()) ctx.redraw = true;
        if (self.app_content.capturePointerLifecycle(ctx, mouse)) return;
        ctx.consumeAndRedraw();
        return;
    }
    try self.app_content.screenMouse(ctx, mouse);
}

fn appCopyError(raw: *anyopaque, ctx: *vxfw.EventContext, copy: View.ErrorCopy) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    var buffer: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try copy.write(&writer);
    self.app_content.copyText(ctx, writer.buffered()) catch {
        self.dropOpenRequest();
        _ = try self.screen.show(.{ .details = .{ .text = writer.buffered() } });
        try self.app_hooks.root.focusInput(ctx);
        return appNotice(raw, ctx, "Copy unavailable. Select the error details.");
    };
    try appNotice(raw, ctx, "Copy requested");
}

fn appCopyMessage(raw: *anyopaque, ctx: *vxfw.EventContext, message: feed_window.MessageCopy) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (!self.composeFacts().view().copy_message) return appNotice(raw, ctx, "Copy unavailable.");
    self.pending.queueCopy(message);
    ctx.redraw = true;
}

pub fn showNotice(self: *Self, notice: Say) void {
    self.notice.update(.withdraw);
    self.notice.update(.{ .show = .{ .say = notice, .now_ms = self.nowMs() } });
}

fn appNotice(raw: *anyopaque, ctx: *vxfw.EventContext, text: []const u8) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    self.notice.update(.{ .show = .{ .say = Say.quiet(text), .now_ms = self.nowMs() } });
    ctx.redraw = true;
}

fn quoteReady(self: *const Self) bool {
    return screen_view.quotes(self.surfaceFacts());
}

fn appQuoteBegin(raw: *anyopaque) ?Input.Insertion {
    const self: *Self = @ptrCast(@alignCast(raw));
    return if (self.quoteReady()) self.input.insertionTarget() else null;
}

fn appQuoteInsert(raw: *anyopaque, ctx: *vxfw.EventContext, target: Input.Insertion, body: []const u8) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (!self.quoteReady()) return;
    const outcome = try self.input.insertQuote(ctx.alloc, target, body);
    if (outcome == .refused) try appNotice(raw, ctx, "Quote could not be inserted; draft unchanged");
    if (outcome == .redraw) {
        ctx.redraw = true;
        try self.app_hooks.root.focusInput(ctx);
    }
    try self.afterInput(ctx);
}

fn appExternal(raw: *anyopaque, ctx: *vxfw.EventContext, uri: []const u8) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (self.presence != .here or self.pagePlace() == .elsewhere or !TerminalText.linkTarget(uri)) return;
    const opener = @import("os").linkOpener(self.init.environ_map) orelse {
        try appNotice(raw, ctx, "No browser opener is available for this link");
        return;
    };
    opener.open(self.init.io, uri) catch {
        try appNotice(raw, ctx, "Couldn't open this link in a browser");
    };
}

fn appOpen(raw: *anyopaque, ctx: *vxfw.EventContext, id: []const u8) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    try self.openPeer(ctx, id);
}

pub fn openPeer(self: *Self, ctx: *vxfw.EventContext, id: []const u8) !void {
    try self.follow(ctx, if (id.len == session_id.bytes) id[0..session_id.bytes].* else null);
    try self.depart(ctx);
}

fn follow(self: *Self, ctx: *vxfw.EventContext, peer: ?[session_id.bytes]u8) !void {
    if (!(try self.requestLeave(ctx, .follow, peer))) ctx.redraw = true;
}

fn leaveFacts(self: *const Self) client_core.Leaving {
    return .{
        .prospective = self.prospective != null,
        .empty = self.input.draftEmpty(),
        .keeps_prospect = self.app_hooks.keep_prospect != null,
        .keeps_session = self.app_hooks.drafts != null,
        .approval = self.app_consent.asking() or self.chat.status().work.awaited() != null or self.app_consent.ready() != null,
        .command = self.commandActive(),
    };
}

fn requestLeave(self: *Self, ctx: ?*vxfw.EventContext, ask: departure.Presence.Ask, peer: ?overview_view.Reference) !bool {
    switch (client_core.Leaving.ask(&self.presence, ask, self.session, peer, self.submission.facts(), self.leaveFacts())) {
        .ignored => return false,
        .stay => |why| {
            self.notice.update(.{ .post = Say.quiet(why) });
            return false;
        },
        .leave => |target| {
            if (target) |id| try self.app_hooks.on_open(self.app_hooks.context, ctx.?, &id);
            return true;
        },
    }
}

fn appFocusFeed(raw: *anyopaque, ctx: *vxfw.EventContext) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (self.presence != .here or self.pagePlace() == .elsewhere) return;
    _ = @import("app_input.zig").step(self.app_hooks.root.input(), .{}, .focus_feed);
    ctx.redraw = true;
    try self.afterInput(ctx);
}

fn appAction(raw: *anyopaque, ctx: *vxfw.EventContext, action: FeedView.Action) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (self.presence != .here or self.pagePlace() == .elsewhere) return;
    self.notice.update(.dismiss);
    if (self.upgradeHeld()) {
        self.notice.update(.{ .post = session_upgrade.refusal(self.upgradePhase()) });
    } else {
        self.dropOpenRequest();
        switch (action) {
            .fold => |hit| self.foldOpen(hit),
            .tool => |key| self.toggleTool(key),
            .collapsed => |message| self.openCollapsed(message),
        }
    }
    ctx.redraw = true;
    try self.afterInput(ctx);
}

fn appGroup(raw: *anyopaque, ctx: *vxfw.EventContext, operation: u64) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (self.presence != .here or self.pagePlace() == .elsewhere) return;
    self.open_group = self.open_group.clicked(operation);
    ctx.redraw = true;
    try self.afterInput(ctx);
}

fn appRetry(raw: *anyopaque, ctx: *vxfw.EventContext, offer: u64) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (self.presence != .here) return;
    self.notice.update(.dismiss);
    try self.applyComposition(self.composeFacts().step(.{ .retry = offer }));
    ctx.redraw = true;
    try self.afterInput(ctx);
}

fn appPreviewClick(raw: *anyopaque, ctx: *vxfw.EventContext, at: viewport.Position) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (self.presence != .here) return;
    self.dropOpenRequest();
    self.screen.continuePreview(at);
    ctx.redraw = true;
    try self.afterInput(ctx);
}

fn appDragScroll(raw: *anyopaque, ctx: *vxfw.EventContext, up: bool) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    try self.scroll(!up, 1);
    ctx.redraw = true;
}

fn appConsentOutcome(raw: *anyopaque, ctx: *vxfw.EventContext, outcome: ConsentPolicy.Outcome) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    const operation = self.composeFacts().step(.{ .approval = outcome });
    switch (operation) {
        .withdraw => {
            self.app_card.withdraw();
            _ = try self.screen.show(.withdraw_action);
            return;
        },
        .preview_limit => return self.showNotice(session_notice.preview_limit),
        .submit, .upgrade => _ = try self.screen.show(.feed),
        else => unreachable,
    }
    try self.applyComposition(operation);
    ctx.redraw = true;
    if (landing(self, null) == .ready) try self.app_hooks.root.focusInput(ctx);
}

fn hostHeld(self: *const Self) bool {
    const host = self.app_hooks.host orelse return false;
    return host.held(host.context);
}

fn hostFailure(self: *Self) bool {
    const host = self.app_hooks.host orelse return false;
    host.lost(host.context);
    return true;
}

fn appSelectCommand(raw: *anyopaque, ctx: *vxfw.EventContext, pressed: slash_menu.Pick) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (self.presence != .here or self.app_consent.asking() or self.keptViewing() != null) return;
    const source = self.menuSource();
    const row = self.acceptingRow(source, .{ .pick = pressed }) orelse return;
    try self.dispatchInput(ctx, .{ .pick = .{ .source = &source, .row = row } });
}

pub fn keyOwner(self: *Self) Root.Keys {
    return .{ .context = self, .take = appKey };
}

fn appKey(raw: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event, delivery: @import("app_input.zig").Effects.Delivery) anyerror!void {
    const self: *Self = @ptrCast(@alignCast(raw));
    try self.dispatchInput(ctx, .{ .keyboard = .{ .event = event, .delivery = delivery } });
}

const SessionEvent = union(enum) {
    keyboard: struct { event: vxfw.Event, delivery: @import("app_input.zig").Effects.Delivery },
    pick: struct { source: *const slash_menu.Source, row: slash_menu.Row },
};

fn dispatchInput(self: *Self, ctx: *vxfw.EventContext, action: SessionEvent) anyerror!void {
    self.cancelReadingPosition();
    const clear_armed = self.clear_arm.take();
    if (self.presence != .here) return;
    if (self.keptViewing()) |viewing| return self.viewerEvent(ctx, action.keyboard.event, viewing);
    const quote_held = self.app_content.cancelQuote();
    if (quote_held) ctx.redraw = true;
    const input: session_keys.Input = switch (action) {
        .pick => .{ .key = .pick },
        .keyboard => |key| blk: {
            var pressed = keypress.sessionInput(key.event, clipboard_image.command_key);
            pressed.copy_space = pressed.copy_space and self.app_content.focusedError() != null;
            pressed.pasted = key.delivery.pasted;
            pressed.finishes_paste = key.event == .paste_end and self.input.isPasting();
            break :blk pressed;
        },
    };
    const previous = self.app_consent.focus();
    const consent: ?*ActionConsent = if (self.app_consent.asking()) &self.app_consent else null;
    const tiles_shown = self.app_input.composer.tilesDrawn();
    const source = if (action == .pick) action.pick.source.* else self.menuSource();
    const row: ?slash_menu.Row = if (input.pasted) null else switch (input.key) {
        .pick => action.pick.row,
        .enter => self.acceptingRow(source, .enter),
        .intent => |intent| if (intent == .next) self.drawnRow(source) else null,
        else => null,
    };
    const facts = self.keyFacts(quote_held, clear_armed, self.menu.refreshing(source), row, tiles_shown);
    const take = session_keys.step(.{ .footer = &self.footer, .focus = self.app_hooks.root.input(), .consent = consent }, facts, input);
    switch (take) {
        .tile_enter => {
            self.tiles.enter(tiles_shown);
            ctx.consumeAndRedraw();
            return;
        },
        .tile => |tile| {
            try self.tileKey(ctx, tiles_shown, tile);
            return;
        },
        else => {
            self.tiles.leave();
            if (take != .quote_ended) self.notice.update(.dismiss);
        },
    }
    try self.applyInput(ctx, action, take, source, facts, previous);
}

fn applyInput(self: *Self, ctx: *vxfw.EventContext, origin: SessionEvent, take: session_keys.Take, source: slash_menu.Source, facts: session_keys.Facts, previous: @import("session_consent.zig").Row) anyerror!void {
    switch (take) {
        .tile_enter, .tile => unreachable,
        .feed => |key| switch (self.feedKey(key)) {
            .stay => {},
            .error_copy => |copy| {
                ctx.consumeAndRedraw();
                return appCopyError(self, ctx, copy);
            },
            .peer => |peer| try self.follow(ctx, peer),
            .overview => try self.app_hooks.root.enterOverview(ctx),
            .compose => try self.app_hooks.root.focusInput(ctx),
        },
        .quote_ended => {
            ctx.consumeEvent();
            return;
        },
        .list => |key| {
            var actions: [background_list.max_rows]u64 = undefined;
            try self.runToolsEffect(background_list.press(&self.tools, self.tool_rows.listed(), self.app_tools.offered(&actions), key) orelse .none);
            ctx.consumeAndRedraw();
            return;
        },
        .busy => {
            self.sayBusy();
            ctx.consumeAndRedraw();
            try self.afterInput(ctx);
            return;
        },
        .ignored => {
            ctx.consumeEvent();
            return;
        },
        .taken => self.feedEntered(),
        .close_choice => try self.closeStandaloneChoice(ctx),
        .panel => {
            self.app_info.present(self.infoProps(self.nowMs()));
            try self.app_info.widget().handleEvent(ctx, origin.keyboard.event);
        },
        .cancel_panel_choice => self.app_info.cancelChoice(),
        .close_info => {
            self.closePresentation();
            try ctx.requestFocus(self.app_input.composer.widget());
        },
        .perform => |action| try self.perform(action),
        .back_to_list => try self.app_hooks.root.enterOverview(ctx),
        .open_choice => try self.startFooterChoice(ctx),
        .start_host => {
            const host = self.app_hooks.host.?;
            _ = try host.start(host.context, ctx);
            ctx.consumeEvent();
            ctx.redraw = true;
            return;
        },
        .card => |choice| try self.app_card.take(ctx, choice, origin.keyboard.delivery.pasted),
        .needs_decision => self.notice.update(.{ .post = Say.quiet("Not sent: this Action needs a decision") }),
        .consent_draft => switch (self.input.appEvent(conversation_keys, origin.keyboard.event, origin.keyboard.delivery.pasted, self.admits(false))) {
            .busy => self.notice.update(.{ .post = Say.quiet("Not sent: this Action needs a decision") }),
            .editor => |outcome| try self.editorOutcome(outcome, facts),
            .message, .command => unreachable,
        },
        .paste_image => {
            self.notice.update(.withdraw);
            if (self.input.insertionTarget() != null and origin.keyboard.delivery.under == .main and self.app_hooks.root.input().mainFocused()) try self.pasteLocalImage();
        },
        .take_row => |row| {
            self.notice.update(.withdraw);
            switch (row) {
                .accepted => |value| try self.takeRow(ctx, self.menu.accept(source, value)),
                .refused => |why| {
                    self.input.refuse(why);
                    try self.editorOutcome(.{ .refused = why }, facts);
                },
            }
        },
        .drop_image => {
            self.notice.update(.withdraw);
            self.input.dropImage(self.input.images().len -| 1);
        },
        .edit => |edit| {
            self.notice.update(.withdraw);
            switch (self.input.appEvent(conversation_keys, origin.keyboard.event, origin.keyboard.delivery.pasted, self.admits(edit.send))) {
                .message => |ticket| try self.beginMessage(ticket),
                .command => try self.runLine(ctx),
                .busy => self.sayBusy(),
                .editor => |outcome| try self.editorOutcome(outcome, facts),
            }
        },
    }
    if ((take == .edit or take == .consent_draft) and origin.keyboard.event == .paste_start) ctx.batch_paste = try self.input.batchPaste(self.init.gpa);
    try self.followConsentFocus(ctx, previous);
    ctx.consumeEvent();
    ctx.redraw = true;
    try self.afterInput(ctx);
    try self.openFooterChoice(ctx);
}

fn followConsentFocus(self: *Self, ctx: *vxfw.EventContext, previous: @import("session_consent.zig").Row) !void {
    if (!self.app_consent.asking() or previous == self.app_consent.focus()) return;
    try ctx.requestFocus(if (self.app_consent.focus() == .selector) self.app_card.widget() else self.app_input.composer.widget());
}

fn keyFacts(self: *Self, quote_held: bool, clear_armed: bool, refreshing: bool, row: ?slash_menu.Row, tiles_shown: usize) session_keys.Facts {
    return .{
        .row = row,
        .refreshing = refreshing,
        .quote_held = quote_held,
        .tools_open = self.tools.shown(),
        .info_open = self.panel.shown(),
        .info_choice = self.app_info.hasChoice(),
        .choice = if (self.app_info.standaloneField() == null) .closed else if (self.app_info.standaloneOpen()) .shown else .pending,
        .has_effort = self.hasEffort(),
        .saving = self.app_info.saving(),
        .draft_empty = self.input.draftEmpty(),
        .text_typed = self.input.textTyped(),
        .recalled = self.input.recalled(),
        .browsing = self.input.browsing(),
        .settled = self.settledView(),
        .clear_armed = clear_armed,
        .menu_open = self.menu.drawnPick() != null or refreshing,
        .pasting = self.input.isPasting(),
        .host_startable = if (self.app_hooks.host) |host| host.startable(host.context) else false,
        .first_pending = self.firstPending(),
        .image_attached = self.input.images().len != 0,
        .caret_at_start = self.input.composition().cursor == 0,
        .insertable = self.input.insertionTarget() != null,
        .send = self.composeFacts().view().send,
        .tiles = if (tiles_shown == 0) null else .{
            .shown = tiles_shown,
            .selected = self.tiles.selected(tiles_shown),
            .first_line = self.input.editor().onFirstLine(),
            .menu_pick = self.menu.drawnPick() != null,
        },
    };
}

const input_media = @import("input_media.zig");
const image_limit = (input_media.Limits{}).max_bytes;

pub const clipboard_options: vxfw.clipboard.Options = .{
    .currentTarget = Root.clipboardGeneration,
    .idle_timeout = .fromSeconds(5),
    .choices = choices: {
        const formats = input_media.Format.original_before_preview;
        var choices: [formats.len + 2]vxfw.clipboard.Choice = undefined;
        for (formats, 0..) |format, i| choices[i] = .{ .read = .{ .mime = format.mime(), .max_bytes = image_limit } };
        choices[formats.len] = .{ .read = .{ .mime = "text/plain", .max_bytes = Input.capacity + 1 } };
        choices[formats.len + 1] = .{ .delegate = "image/tiff" };
        const result = choices;
        break :choices &result;
    },
};

fn clipboardTarget(raw: *anyopaque) ?Input.Insertion {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (self.presence != .here or self.app_consent.asking() or modalFocus(self) or self.firstPending()) return null;
    return self.input.insertionTarget();
}

fn pasteClipboard(raw: *anyopaque, ctx: *vxfw.EventContext, result: *vxfw.clipboard.Result) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (self.tools.shown()) return;
    self.notice.update(.dismiss);
    self.notice.update(.withdraw);
    _ = self.app_content.cancelQuote();
    switch (result.outcome) {
        .binary => try self.attachImage(result.takeBinary().?),
        .delegated => try self.pasteLocalImage(),
        .failure => |reason| self.notice.update(.{ .post = switch (reason) {
            .text_too_long => refusedNotice(.paste_overflow),
            .binary_too_large => .attention("Clipboard image exceeds the " ++ comptime @import("byte_size.zig").comptimeText(image_limit) ++ " a message carries"),
            .invalid => .attention("Clipboard paste is invalid"),
            .unavailable => .attention("Could not read the clipboard"),
            .timed_out => .attention("Clipboard read timed out"),
        } }),
        .text => |bytes| {
            _ = self.input.appEvent(conversation_keys, .paste_start, true, self.admits(false));
            _ = self.input.appEvent(conversation_keys, .{ .key_press = .{ .codepoint = 0, .text = bytes } }, true, self.admits(false));
            const end = self.input.appEvent(conversation_keys, .paste_end, false, self.admits(false));
            if (end == .editor and end.editor == .refused) self.notice.update(.{ .post = refusedNotice(end.editor.refused) });
        },
    }
    ctx.redraw = true;
    try self.afterInput(ctx);
}

fn pasteLocalImage(self: *Self) !void {
    const bytes = clipboard_image.read(self.init.io, self.init.environ_map) catch |err| {
        if (err == error.OutOfMemory) return err;
        self.notice.update(.{ .post = if (err == error.AnimatedImage) Say.attention("Animated images are not supported") else Say.attention("Could not read a clipboard image") });
        return;
    } orelse {
        self.notice.update(.{ .post = Say.attention("No supported clipboard image") });
        return;
    };
    try self.attachImage(bytes);
}

fn attachImage(self: *Self, bytes: []u8) !void {
    defer std.heap.page_allocator.free(bytes);
    self.viewer.settle(self.input.images().len);
    const attachment = Input.Image.validate(bytes) catch |err| {
        self.notice.update(.{ .post = if (err == error.AnimatedImage) Say.attention("Animated images are not supported") else Say.attention("Clipboard image is invalid or too large") });
        return;
    };
    const keep = self.app_hooks.keep_image orelse {
        self.notice.update(.{ .post = Say.attention("Images need a home folder to keep them in") });
        return;
    };
    keep(self.app_hooks.context, attachment, bytes) catch {
        self.notice.update(.{ .post = Say.attention("Could not save the clipboard image") });
        return;
    };
    self.input.addImage(attachment) catch |err| switch (err) {
        error.TooManyImages => self.notice.update(.{ .post = Say.attention(std.fmt.comptimePrint("A message holds at most {d} images", .{Input.max_images})) }),
        error.OutOfMemory => return err,
    };
}

fn toolStopClick(raw: *anyopaque, ctx: *vxfw.EventContext, action: u64) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    try self.toolsEvent(.{ .stop_row = action });
    ctx.consumeAndRedraw();
}

fn toolsEvent(self: *Self, event: background_list.Event) !void {
    var actions: [background_list.max_rows]u64 = undefined;
    try self.runToolsEffect(background_list.update(&self.tools, self.tool_rows.listed(), self.app_tools.offered(&actions), event));
}

fn runToolsEffect(self: *Self, effect: background_list.Effect) !void {
    switch (effect) {
        .take_keys => {
            self.app_tools.clearTargets();
            self.chat.update(.poll_now);
        },
        .none, .restore_draft => {},
        .stop => |action| _ = try self.converseAdmission(.{ .stop_action = action }),
    }
}

fn appEvent(raw: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (self.presence != .here) return;
    switch (event) {
        .init, .focus_in => try ctx.requestFocus(if (self.app_consent.asking() and self.app_consent.focus() == .selector) self.app_card.widget() else self.app_input.composer.widget()),
        .tick => {
            try self.updateReaderPresentation(ctx, .allow_margin);
            try self.app_card.widget().handleEvent(ctx, .tick);
            const choice_was_open = self.app_info.standaloneOpen();
            self.app_info.present(self.infoProps(self.nowMs()));
            try self.app_info.widget().handleEvent(ctx, .tick);
            if (!choice_was_open and self.app_info.standaloneOpen()) self.app_hooks.root.input().invalidateClipboardDestination();
            try self.openFooterChoice(ctx);
            const now_ms = self.nowMs();
            if (self.app_hooks.root.sessionMain() and self.clock_frames.takeDue(now_ms)) ctx.redraw = true;
            if (self.notice.expire(now_ms)) ctx.redraw = true;
            if (self.app_hooks.diagrams) |diagrams| if (diagrams.day_ms != @import("diagram_feed.zig").utcDay(now_ms) and self.app_hooks.root.sessionMain()) {
                ctx.redraw = true;
            };
            try self.advanceViews(ctx, @intCast(@max(std.Io.Clock.awake.now(ctx.io).toMilliseconds(), 0)));
        },
        .key_press, .paste_start, .paste_end => return appKey(raw, ctx, event, .{ .under = .main, .pasted = false }),
        .mouse => |mouse| if (@import("widgets/pointer.zig").wheelDown(mouse.button)) |down| {
            try self.scroll(down, 1);
            ctx.consumeEvent();
            ctx.redraw = true;
        },
        else => {},
    }
    try self.afterInput(ctx);
}

fn imageClicked(raw: *anyopaque, ctx: *vxfw.EventContext, draft_revision: u64, action: Composer.ImageAction) void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (draft_revision != self.input.revision) return;
    switch (action) {
        .open => |index| self.openViewer(ctx, .{ .draft = index }),
        .remove => |index| {
            self.removeImage(index);
            self.tiles.leave();
        },
    }
}

fn removeImage(self: *Self, index: usize) void {
    self.notice.update(.withdraw);
    self.input.dropImage(index);
    self.viewer = .{};
}

fn wantedThumbnails(self: *Self) composer_thumbnails.Holding {
    var wanted: composer_thumbnails.Holding = .{};
    for (self.input.images()) |image| wanted.add(.{ .digest = image.digest(), .media = image.identity.kind.image.media }, .any);
    if (self.history_viewing) |opened| {
        for (self.held_thumbnails.slice()) |image| {
            if (!std.mem.eql(u8, &image.digest, &opened.digest)) continue;
            wanted.add(image, .distinct);
            break;
        }
    }
    for (self.app_content.tileImages()) |image| if (!image.diagram) wanted.add(image, .distinct);
    return wanted;
}

fn reconcileThumbnails(self: *Self, wanted: composer_thumbnails.Holding) void {
    self.held_thumbnails = wanted;
    self.thumbnails_shown = if (self.app_hooks.thumbnails) |reconcile| reconcile(self.app_hooks.context, self.held_thumbnails.slice()) else @splat(null);
}

fn drawScreen(self: *Self, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    self.app_content.beginTileLayout();
    var surface = try self.app_screen.widget().draw(ctx);
    if (self.updateDrawnThumbnails()) {
        surface = try self.app_screen.widget().draw(ctx);
        _ = self.updateDrawnThumbnails();
    }
    if (self.app_hooks.diagrams) |diagrams| {
        const viewer = if (self.history_viewing) |opened| @import("diagram_feed.zig").Viewing.init(opened.digest, ctx.cell_size, self.app_hooks.root.coverSize()) else null;
        const caps = self.viewCaps();
        const covered = self.keptViewing() != null;
        const result = diagrams.finishFrame(viewer, caps, covered);
        if (result != .stable) surface = try self.app_screen.widget().draw(ctx);
        if (result == .remeasure and diagrams.finishFrame(viewer, caps, covered) == .repaint) {
            surface = try self.app_screen.widget().draw(ctx);
        }
    }
    return surface;
}

fn updateDrawnThumbnails(self: *Self) bool {
    const wanted = self.wantedThumbnails();
    const added = self.held_thumbnails.misses(wanted.slice());
    if (added or self.held_thumbnails.count != wanted.count) self.reconcileThumbnails(wanted);
    return added;
}

fn thumbnailAt(raw: *anyopaque, digest: [32]u8) ?vaxis.Image {
    const self: *Self = @ptrCast(@alignCast(raw));
    const at = self.app_hooks.thumbnail_at orelse return null;
    return at(self.app_hooks.context, digest);
}

fn appImage(raw: *anyopaque, ctx: *vxfw.EventContext, opened: FeedView.Opened) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    self.openViewer(ctx, .{ .history = opened });
}

fn openViewer(self: *Self, ctx: *vxfw.EventContext, viewing: Viewing) void {
    self.app_hooks.root.input().invalidateClipboardDestination();
    self.image_view = .{};
    switch (viewing) {
        .draft => |index| {
            self.history_viewing = null;
            self.viewer = image_viewer.Viewer.open(index);
        },
        .history => |opened| {
            self.viewer = .{};
            self.history_viewing = opened;
        },
    }
    self.tiles.leave();
    ctx.consumeAndRedraw();
}

fn keptViewing(self: *Self) ?Viewing {
    if (self.viewer.shown(self.input.images().len)) |at| return .{ .draft = at };
    const opened = self.history_viewing orelse return null;
    return .{ .history = opened };
}

fn expandedDiagram(self: *Self, digest: [32]u8) ?vaxis.Image {
    const diagrams = self.app_hooks.diagrams orelse return null;
    const viewer = diagrams.viewer orelse return null;
    return viewer(diagrams.context, digest);
}

fn presentDraftImage(self: *Self, at: usize) void {
    self.image_view.present(.{ .image = if (at < self.thumbnails_shown.len) self.thumbnails_shown[at] else null, .at = at, .count = self.input.images().len, .caps = self.app_hooks.caps.* });
}

fn imageCover(raw: *anyopaque) ?vxfw.Widget {
    const self: *Self = @ptrCast(@alignCast(raw));
    const viewing = self.keptViewing() orelse return null;
    switch (viewing) {
        .draft => |at| self.presentDraftImage(at),
        .history => |opened| self.image_view.present(.{ .image = expandedDiagram(self, opened.digest) orelse thumbnailAt(self, opened.digest), .at = opened.at, .count = opened.count, .caps = self.app_hooks.caps.*, .keys = .history }),
    }
    return self.image_view.widget();
}

fn viewerEvent(self: *Self, ctx: *vxfw.EventContext, event: vxfw.Event, viewing: Viewing) void {
    ctx.consumeEvent();
    const effect = self.image_view.handle(viewing, event);
    if (effect == .none) return;
    switch (viewing) {
        .draft => if (self.viewer.apply(self.input.images().len, effect)) |next| self.presentDraftImage(next),
        .history => if (effect == .close) {
            self.history_viewing = null;
        },
    }
    ctx.redraw = true;
}

fn tileKey(self: *Self, ctx: *vxfw.EventContext, shown: usize, tile: session_keys.Tile) !void {
    const outcome = self.tiles.press(tile.at, shown, tile.key);
    if (outcome.opened) |index| return self.openViewer(ctx, .{ .draft = index });
    if (outcome.removed) |index| self.removeImage(index);
    ctx.consumeAndRedraw();
}

pub fn readerWake(self: *Self, ctx: *vxfw.EventContext) !void {
    if (self.presence != .here or self.reader.thread == null or !self.reader.completed()) return;
    self.updateReaderPresentation(ctx, .defer_margin) catch |err| switch (err) {
        error.InteractiveInterrupted => return,
        else => return err,
    };
    self.presentState(ctx);
    try self.screen.prepare();
}

fn permissionFocus(self: *Self) ?vxfw.Widget {
    if (modalFocus(self) or !self.app_hooks.root.canInstall()) return null;
    return switch (landing(self, null)) {
        .permission => self.app_card.widget(),
        .ready => self.app_input.composer.widget(),
        .waiting, .unavailable => null,
    };
}

fn presentationCaps(self: *const Self) Caps {
    var caps = self.viewCaps();
    if (self.app_content.selectionHeld()) caps.measuredAt(self.screen.vx.caps.unicode);
    return caps;
}

fn syncReaderWidth(self: *Self, ctx: *vxfw.EventContext) void {
    const method = self.presentationCaps().measure();
    if (self.screen.vx.caps.unicode == method) return;
    self.screen.setWidth(method);
    ctx.redraw = true;
}

fn updateReaderPresentation(self: *Self, ctx: *vxfw.EventContext, prefetch: feed_reads.Prefetch) !void {
    self.syncReaderWidth(ctx);
    const updated = try self.update(prefetch);
    if (updated.changed) ctx.redraw = true;
    const held = self.upgradeHeld() or self.hostHeld();
    if (self.app_consent.observe(.{ .held = held, .awaited = self.chat.status().work.awaited() })) {
        _ = try self.screen.show(.withdraw_action);
        if (self.permissionFocus()) |widget_to_focus| try ctx.requestFocus(widget_to_focus);
        ctx.redraw = true;
    }
    if (self.reader.thread == null) if (self.app_consent.ready()) |request| {
        _ = self.blurDraft();
        const complete = try self.screen.show(.{ .action = .{ .io = self.init.io, .file = self.files.action } });
        self.app_consent.apply(.{ .adopt = .{ .action = request, .complete = complete } });
        self.app_hooks.root.input().invalidateClipboardDestination();
        if (self.permissionFocus()) |widget_to_focus| try ctx.requestFocus(widget_to_focus);
        ctx.redraw = true;
    };
}

fn presentState(self: *Self, ctx: *vxfw.EventContext) void {
    self.observeFeed();
    if (self.notice.present(self.nowMs())) ctx.redraw = true;
}

fn afterInput(self: *Self, ctx: *vxfw.EventContext) !void {
    self.presentState(ctx);
    if (self.presence == .here and try self.serviceSkills()) ctx.redraw = true;
    try self.screen.prepare();
    try self.depart(ctx);
}

pub fn deinit(self: *Self) void {
    self.menu.reset(self.init.gpa);
    self.input.deinit();
}

pub fn keepDraft(self: *Self) !void {
    _ = self.blurDraft();
    const kept = self.input.kept();
    switch (self.leaveFacts().keep()) {
        .none => {},
        .prospect => try self.app_hooks.keep_prospect.?(self.app_hooks.context, &self.prospective.?, kept.snapshot, kept.images),
        .session => try self.app_hooks.drafts.?.putDraft(self.init.gpa, self.session, kept.snapshot, kept.images),
    }
}

fn depart(self: *Self, ctx: *vxfw.EventContext) !void {
    if (self.presence == .leaving) {
        const outcome = self.presence.leaving;
        self.closePresentation();
        try self.keepDraft();
        self.stop();
        try self.app_hooks.leave(self.app_hooks.context, ctx, outcome);
    }
}

fn appDraw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *Self = @ptrCast(@alignCast(raw));
    return self.drawAt(ctx, self.nowMs(), self.awakeNs());
}

fn nextClockFrame(self: *Self, surface: vxfw.Surface) ?u64 {
    const tools = if (self.app_tools.next_ms != null and FeedView.originIn(surface, self.app_tools.widget(), 0, 0) != null) self.app_tools.next_ms else null;
    const clock = self.chrome.activity.drawn_clock orelse return tools;
    const origin = FeedView.originIn(surface, self.chrome.activityWidget(), 0, 0) orelse return tools;
    const row = origin.row + clock.row - self.app_content.screen_origin.row;
    if (row < 0 or row >= self.app_content.size.height) return tools;
    return @min(tools orelse clock.at_ms, clock.at_ms);
}

fn drawAt(self: *Self, ctx: vxfw.DrawContext, now_ms: u64, awake_ns: @FieldType(FeedPolicy.State, "now_ns")) std.mem.Allocator.Error!vxfw.Surface {
    const caps = self.presentationCaps();
    if (self.app_hooks.diagrams) |diagrams| _ = diagrams.beginFrame(now_ms);
    self.screen.setWidth(caps.measure());
    const screen = self.screen;
    if (!self.selectionContextActive()) _ = self.app_content.cancelInteraction();
    if (!self.quoteReady()) _ = self.app_content.cancelQuote();
    const normal = style.of(caps, .{});
    const quiet = style.of(caps, .{ .colour = .quiet });
    const attention = style.of(caps, .{ .colour = .attention });
    const failure = style.of(caps, .{ .colour = .failure });
    self.app_screen.style = normal;
    self.app_preview.present(.{ .caps = caps, .document = screen.shownPage(), .colour = self.screen.colour });
    const submitted = self.submission.facts();
    const at_latest = screen.view == .feed and screen.anchor.following();
    const chat = self.chat.view(submitted, at_latest);
    const said = self.lender.line(self.lender.context, self.chatReference(), chat.work.stoppable());
    const original_presentation = self.submissionPresentation(submitted.view, said.stoppable);
    const message_note = original_presentation.note;
    const presentation = chat.queue;
    const local_preview = presentation.held and at_latest;
    self.app_document.present(.{ .caps = caps, .document = screen.shownPage(), .colour = self.screen.colour });
    self.app_body.shown = if (screen.view != .feed) self.app_document.widget() else self.app_content.widget();
    const menu_source: slash_menu.Source = if (!self.app_consent.asking()) self.menuSource() else .none;
    const menu_frame = self.menu.frame(menu_source);
    const list_visible = self.app_hooks.root.listVisible();
    const keyboard = self.app_hooks.root.input().draftFocused() and !self.panel.covers(self.app_info.standaloneOpen());
    const temporary = self.app_consent.asking() and self.app_hooks.root.temporaryPermission();
    if (temporary and self.app_consent.focus() == .draft) _ = self.app_consent.route(.reset);
    self.app_card.present(caps, keyboard or temporary);
    var name_buffer: [session_chrome.name_bytes]u8 = undefined;
    self.reconcileThumbnails(self.wantedThumbnails());
    self.viewer.settle(self.input.images().len);
    self.tiles.settle(self.app_input.composer.tilesDrawn());
    const empty_chat = self.isDraft() or self.line.empty();
    self.app_input.composer.present(.{
        .caps = caps,
        .images = self.input.images().len,
        .thumbnails = self.thumbnails_shown[0..@min(self.input.images().len, self.thumbnails_shown.len)],
        .on_images = .{ .userdata = self, .draft_revision = self.input.revision, .activate = imageClicked },
        .selected = self.tiles.selected(self.app_input.composer.tilesDrawn()),
        .caret = keyboard,
        .title = session_chrome.name(&name_buffer, self.titleName()),
        .placeholder = if (empty_chat) "What shall we work on?" else "",
        .editor = self.input.editor(),
        .known_word = self.skills.knownWord(self.input.composition().bytes, self.menu.listed()),
    });
    var palette: ?vxfw.Widget = null;
    if (menu_frame) |frame| {
        self.app_palette.present(.{ .caps = caps, .max_height = @max(1, ctx.max.height.? / 3 -| 1), .frame = frame });
        palette = self.app_palette.widget();
    }
    self.app_info.retireFrame();
    self.app_info.present(self.infoProps(now_ms));
    const browsing = screen.view != .feed or !screen.anchor.following();
    const chrome = &self.chrome;
    const local_waiting: ?queued_line.Waiting = if (presentation.local) preview: {
        const line = try ctx.arena.create(queued_line.Line);
        if (self.submission.message()) |message| {
            line.* = queued_line.local(message.text, message.has_image);
        } else {
            line.* = submitted.retainedPreview().?;
        }
        break :preview .{ .line = line.slice(), .count = 1 };
    } else null;
    const unavailable = chat.opening == .unavailable;
    self.app_content.present(.{
        .caps = caps,
        .thumbnails = .{ .userdata = self, .at = thumbnailAt },
        .diagrams = self.app_hooks.diagrams,
        .welcome = !unavailable and empty_chat and self.submission.message() == null,
        .message_note = if (message_note) |note| .{ .key = submitted.message_key.?, .say = note } else null,
        .tail = chrome.activityWidget(),
        .retry = self.composeFacts().view().retry,
        .colour = self.screen.colour,
        .keys = self.app_hooks.root.input().mainField() == .feed,
        .draft_revision = self.input.revision,
    });
    const send = session_chrome.send(original_presentation.status, original_presentation.in_flight);
    const local_notice = self.notice.current(now_ms);
    var chrome_view: SessionChrome.View = .{
        .caps = caps,
        .footer_focus = self.app_hooks.root.input().mainField(),
        .focused = @import("app_input.zig").currentFocus(self.app_hooks.root.input().*),
        .activity = .{
            .live = View.Live.init(chat.calls),
            .work = if (self.app_consent.asking()) null else work_line.ofWork(try ctx.arena.create([work_line.max_words_bytes]u8), &chat.work, now_ms),
            .queued = if (chat.queued) |queued| queued.waiting else null,
            .local_queued = local_waiting,
            .queued_note = if (local_preview) message_note else null,
            .open_group = self.open_group,
            .on_group = .{ .userdata = self, .on_group = appGroup },
            .method = caps.measure(),
            .script = .of(caps.drawsUnicode()),
            .styles = .{ .ink = style.of(caps, .{ .colour = .ink }), .normal = normal, .quiet = quiet, .attention = attention, .failure = failure, .colour = self.screen.colour, .colours = style.colours(caps) },
        },
        .list_visible = list_visible,
        .keyboard = keyboard,
        .choice = if (!self.app_info.standaloneOpen()) .closed else if (self.app_info.hasChoice()) .pick else if (self.app_info.standaloneUnconfirmed()) .edit else .retry,
        .browsing = browsing,
        .new_entries = chat.unseen,
        .needs = send.needs,
        .recovery = if (original_presentation.action) |action| .{
            .original = submitted.view.?,
            .action = action,
            .repair = original_presentation.repair,
        } else null,
        .progress = if (self.upgradePhase() == .reobserving) Say.quiet(session_upgrade.rereading) else send.progress,
        .stoppable = said.stoppable,
        .details = original_presentation.details,
        .facts = .{ .current = self.footerFacts(), .archive = self.line.archive() },
        .notice = if (original_presentation.decision_pending) null else local_notice orelse said.notice orelse if (screen.view == .feed and self.app_content.labelsError()) Say.quiet("Copy error details") else if (unavailable) reader_policy.unavailable(.fill, .other).say else null,
        .info_footer = if (self.panel.shown()) self.app_info.footerWidget() else null,

        .open = self.edgeShown(),
        .overlay = if (self.panel.shown())
            .{ .full = self.app_info.bodyWidget() }
        else if (self.edgeShown()) |view| switch (view) {
            .connection, .model, .effort => .{ .full = self.app_info.standaloneWidget() },
            .tools => .{ .instead = self.app_tools.frame(caps, now_ms / std.time.ms_per_s, said.stopping) },
        } else if (palette) |widget_|
            .{ .inline_panel = widget_ }
        else
            null,

        .width = ctx.max.width.?,
    };
    chrome.place(&self.app_screen, &self.app_input, chrome_view);
    self.app_screen.host = if (self.app_hooks.host) |host| host.notice(host.context) else null;
    var surface = try self.drawScreen(ctx);
    if (message_note) |note| recovery: {
        const offer = &chrome_view.recovery.?;
        if (chrome.noteVisible() or self.app_content.showsMessageAction(offer.action)) break :recovery;
        const queued = submitted.queuedNotePhase();
        if (queued != null and local_notice == null and (screen.view != .feed or queued != .local)) {
            offer.placement = .queued;
            chrome_view.notice = note;
        } else if (screen.view == .feed and queued != .represented) {
            offer.placement = .promoted;
        } else break :recovery;
        chrome.place(&self.app_screen, &self.app_input, chrome_view);
        surface = try self.drawScreen(ctx);
    }
    try self.menu.remember(self.init.gpa, menu_source);
    if (screen.view == .feed) self.app_content.findOnScreen(surface);
    self.clock_frames.dueAt(self.nextClockFrame(surface));
    const size = if (self.app_consent.asking()) self.app_preview.size else if (screen.view == .feed) self.app_content.size else self.app_document.size;
    screen.measured(size);
    self.observeFeedAt(awake_ns);
    surface.widget = self.widget();
    return surface;
}

test "App Session terminal blur commits only the received prefix for undo before the end marker" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    const input = &held.self.input;
    _ = input.append("abc");
    input.editor().setCursor(1);
    var ctx = held.context();
    try held.deliver(&ctx, .paste_start);
    try std.testing.expect(ctx.batch_paste);
    try held.deliver(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.multicodepoint, .text = "é\r\n" } });
    try std.testing.expectEqualStrings("abc", input.composition().bytes);
    try held.deliver(&ctx, .focus_out);
    try std.testing.expectEqualStrings("aé\nbc", input.composition().bytes);
    try held.deliver(&ctx, .paste_end);
    try held.keys("\x1f!");
    try std.testing.expectEqualStrings("a!bc", input.composition().bytes);
}

test "App Session retains the draft across a permission card arriving during paste" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    try seedFeed(held.screen, "\x1b[2mtheme witness\x1b[0m");
    for ([_]struct { caps: Caps, ground: vaxis.Color }{
        .{ .caps = .{}, .ground = .{ .rgb = .{ 0x1b, 0x21, 0x36 } } },
        .{ .caps = .{ .background = .{ 255, 255, 255 } }, .ground = .{ .rgb = .{ 0xf3, 0xee, 0xe2 } } },
        .{ .caps = .{ .depth = .indexed }, .ground = .{ .index = 235 } },
        .{ .caps = .{ .depth = .none }, .ground = .default },
    }) |case| {
        held.caps = case.caps;
        held.screen.colour = case.caps.depth != .none;
        const screen = try held.renderScreen(try held.draw());
        var row: u16 = 0;
        while (!std.mem.eql(u8, screen.readCell(1, row).?.char.grapheme, "t")) row += 1;
        const witness = screen.readCell(1, row).?.style;
        try std.testing.expectEqual(style.of(case.caps, .{ .colour = .quiet }).fg, witness.fg);
        try std.testing.expect(!witness.dim);
        for ([_]u16{ 10, 22, 23 }) |at| try std.testing.expectEqual(case.ground, screen.readCell(79, at).?.style.bg);
    }
    try held.keys("headTAIL\x1b[D\x1b[D\x1b[D\x1b[D\x1b[200~12");
    const file = try held.adopt(60);
    defer file.close(std.testing.io);
    try held.keys("\r");
    try std.testing.expect(try rowWith(held, "Allow once") != null);
    try std.testing.expect(try rowWith(held, "row 000") != null);
    try std.testing.expect(try rowWith(held, "Sending") == null);
    try held.keys("\x1b[201~\x1b[6~");
    try std.testing.expect(try rowWith(held, "row 000") == null);
    try held.withdrawAction();
    try held.keys("X");
    try std.testing.expect(try rowWith(held, "Allow once") == null);
    try std.testing.expect(try rowWith(held, "head12XTAIL") != null);
}

test "App Session approval keeps typed abc through Esc and Allow once with its caret" {
    for ([_]bool{ false, true }) |existing_draft| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        if (existing_draft) {
            _ = self.input.append("leftTAIL");
            self.input.editor().setCursor(4);
        }
        const file = try held.adopt(3);
        defer file.close(std.testing.io);
        try std.testing.expectEqual(ConsentPolicy.Row.selector, self.app_consent.row);
        try std.testing.expect(std.mem.indexOf(u8, try held.shown(), "Allow once") != null);
        try held.keys("abc");
        try std.testing.expectEqual(ConsentPolicy.Row.draft, self.app_consent.row);
        const expected = if (existing_draft) "leftabcTAIL" else "abc";
        const caret: usize = if (existing_draft) 7 else 3;
        try std.testing.expectEqualStrings(expected, self.input.composition().bytes);
        try std.testing.expectEqual(caret, self.input.composition().cursor);
        const drafting = try held.shown();
        try std.testing.expect(std.mem.indexOf(u8, drafting, expected) != null);
        try std.testing.expect(std.mem.indexOf(u8, drafting, "row 000") != null);
        try std.testing.expect(std.mem.indexOf(u8, drafting, "Allow once") == null);
        try held.keys("\r");
        try std.testing.expect(self.submission.core.intent == null);
        try std.testing.expectEqual(@as(?u64, 0xa), self.app_consent.actionId());
        try say_text.expect("Not sent: this Action needs a decision", self.notice.current(self.nowMs()).?);
        try held.keys("\x1b");
        try std.testing.expectEqual(ConsentPolicy.Row.selector, self.app_consent.row);
        try std.testing.expect(std.mem.indexOf(u8, try held.shown(), "Allow once") != null);
        try held.keys("\r");
        try std.testing.expect(!self.app_consent.asking());
        try std.testing.expectEqual(Submission.Intent{ .decision = .{ .action = 0xa, .choice = .allow_once } }, self.submission.core.intent.?);
        try std.testing.expectEqualStrings(expected, self.input.composition().bytes);
        try std.testing.expectEqual(caret, self.input.composition().cursor);
        try std.testing.expect(std.mem.indexOf(u8, try held.shown(), expected) != null);
    }
}

test "Settings over an approval hides the chat and keeps it inert to the wheel and clicks around the dialog" {
    for ([_]vxfw.MaxSize{ .{ .width = 46, .height = 30 }, .{ .width = 140, .height = 40 } }) |size| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        held.size = size;
        const self = &held.self;
        _ = self.input.append("kept");
        const file = try held.adopt(40);
        defer file.close(std.testing.io);
        try std.testing.expectEqual(ConsentPolicy.Row.selector, self.app_consent.row);
        var ctx = held.context();
        try held.root.openSettings(&ctx);
        const frame = try held.root.widget().draw(.{ .arena = held.arena.allocator(), .cell_arena = held.arena.allocator(), .min = .{}, .max = size, .cell_size = .{} });
        const cleared = frame.children[0].surface;
        var text: std.Io.Writer.Allocating = .init(held.arena.allocator());
        for (cleared.buffer) |cell| try text.writer.writeAll(cell.char.grapheme);
        try std.testing.expect(std.mem.indexOf(u8, text.written(), "Allow") == null);
        const anchor = held.screen.anchor;
        const fills = self.chat.fills;
        const request = self.app_consent.actionId();
        const width: u16 = size.width.?;
        const height: u16 = size.height.?;
        for ([_][2]u16{ .{ 0, 0 }, .{ height / 2, 0 }, .{ height - 1, width - 1 }, .{ height / 2, width - 1 }, .{ height - 1, 0 } }) |point| {
            var hits: std.ArrayList(vxfw.HitResult) = .empty;
            try frame.hitTest(held.arena.allocator(), &hits, .{ .row = point[0], .col = point[1] });
            try std.testing.expectEqual(@as(usize, 1), hits.items.len);
            try std.testing.expect(hits.items[0].widget.eql(held.root.widget()));
            for ([_]vaxis.Mouse.Button{ .wheel_up, .wheel_down, .left }) |button| for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| {
                try @import("testing/app_events.zig").mouse(&ctx, frame, .{ .row = @intCast(point[0]), .col = @intCast(point[1]), .button = button, .mods = .{}, .type = kind });
            };
        }
        try std.testing.expect(held.root.input.layer.settingsOpen());
        try std.testing.expectEqualDeep(anchor, held.screen.anchor);
        try std.testing.expectEqualDeep(fills, self.chat.fills);
        try std.testing.expectEqual(ConsentPolicy.Row.selector, self.app_consent.row);
        try std.testing.expectEqual(request, self.app_consent.actionId());
        try std.testing.expectEqualStrings("kept", self.input.composition().bytes);
    }
}

test "App Session approval pastes into the kept draft and draft arrows never move the choice" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    _ = self.input.append("leftTAIL");
    self.input.editor().setCursor(4);
    const file = try held.adopt(3);
    defer file.close(std.testing.io);
    var ctx = held.context();
    try held.deliver(&ctx, .paste_start);
    try std.testing.expectEqual(ConsentPolicy.Row.selector, self.app_consent.row);
    try std.testing.expect(std.mem.indexOf(u8, try held.shown(), "Allow once") != null);
    try held.deliver(&ctx, .{ .key_press = .{ .codepoint = 0, .text = "abc\r\nxyz" } });
    try held.deliver(&ctx, .paste_end);
    try std.testing.expectEqual(ConsentPolicy.Row.draft, self.app_consent.row);
    try std.testing.expectEqualStrings("leftabc\nxyzTAIL", self.input.composition().bytes);
    try std.testing.expectEqual(@as(usize, 11), self.input.composition().cursor);
    try held.keys("\x1b[D");
    try std.testing.expectEqual(@as(usize, 10), self.input.composition().cursor);
    try std.testing.expectEqual(ConsentPolicy.Choice.allow_once, self.app_consent.highlight);
    try std.testing.expect(self.submission.core.intent == null);
    try held.keys("\x03");
    try std.testing.expectEqual(@as(?Outcome, .detached), held.left);
    try std.testing.expectEqualStrings("leftabc\nxyzTAIL", self.input.composition().bytes);
}

test "App Session approval routing gives the draft editor first refusal for single and multiline keys" {
    const Key = enum { up, down, home, end, left, right, delete_next };
    const Case = struct { key: Key, bytes: []const u8, press: vaxis.Key };
    const cases = [_]Case{
        .{ .key = .up, .bytes = "\x1b[A", .press = .{ .codepoint = vaxis.Key.up } },
        .{ .key = .down, .bytes = "\x1b[B", .press = .{ .codepoint = vaxis.Key.down } },
        .{ .key = .home, .bytes = "\x1b[H", .press = .{ .codepoint = vaxis.Key.home } },
        .{ .key = .end, .bytes = "\x1b[F", .press = .{ .codepoint = vaxis.Key.end } },
        .{ .key = .left, .bytes = "\x1b[D", .press = .{ .codepoint = vaxis.Key.left } },
        .{ .key = .right, .bytes = "\x1b[C", .press = .{ .codepoint = vaxis.Key.right } },
        .{ .key = .delete_next, .bytes = "\x04", .press = .{ .codepoint = 'd', .mods = .{ .ctrl = true } } },
    };
    const Draft = struct { text: []const u8, cursor: usize, carets: [cases.len]usize, deleted: []const u8, multiline: bool };
    const drafts = [_]Draft{
        .{ .text = "alpha\nbravo\ncharlie", .cursor = 8, .carets = .{ 2, 14, 6, 11, 7, 9, 8 }, .deleted = "alpha\nbrvo\ncharlie", .multiline = true },
        .{ .text = "alphabet", .cursor = 3, .carets = .{ 3, 3, 0, 8, 2, 4, 3 }, .deleted = "alpabet", .multiline = false },
    };
    for ([_]struct { draft: usize, row: ConsentPolicy.Row, key: Key }{
        .{ .draft = 0, .row = .draft, .key = .up },
        .{ .draft = 1, .row = .draft, .key = .up },
        .{ .draft = 1, .row = .draft, .key = .delete_next },
        .{ .draft = 1, .row = .selector, .key = .up },
        .{ .draft = 1, .row = .selector, .key = .down },
        .{ .draft = 1, .row = .selector, .key = .end },
        .{ .draft = 1, .row = .selector, .key = .left },
        .{ .draft = 1, .row = .selector, .key = .right },
        .{ .draft = 1, .row = .selector, .key = .delete_next },
    }) |run| {
        const draft = drafts[run.draft];
        const row = run.row;
        const index = @backingInt(run.key);
        const case = cases[index];
        std.debug.assert(case.key == run.key);
        errdefer std.debug.print("row={s}, key={s}, multiline={}\n", .{ @tagName(row), @tagName(case.key), draft.multiline });
        const normal = try std.testing.allocator.create(Input);
        defer std.testing.allocator.destroy(normal);
        normal.init();
        _ = normal.appEvent(conversation_keys, .paste_start, true, .{ .message = true, .command = true });
        _ = normal.appEvent(conversation_keys, .{ .key_press = .{ .codepoint = 0, .text = draft.text } }, true, .{ .message = true, .command = true });
        _ = normal.appEvent(conversation_keys, .paste_end, false, .{ .message = true, .command = true });
        try std.testing.expectEqualStrings(draft.text, normal.composition().bytes);
        normal.editor().setCursor(draft.cursor);
        const outcome = normal.appEvent(conversation_keys, .{ .key_press = case.press }, false, .{ .message = true, .command = true });
        const vertical = case.key == .up or case.key == .down;
        const falls_through = vertical and !draft.multiline;
        if (falls_through) {
            try std.testing.expectEqual(Input.Event(ConversationAction){ .editor = .{ .action = if (case.key == .up) .previous else .next } }, outcome);
        } else {
            try std.testing.expectEqual(Input.Event(ConversationAction){ .editor = .redraw }, outcome);
        }
        try std.testing.expectEqual(draft.carets[index], normal.composition().cursor);
        const expected_text = if (case.key == .delete_next) draft.deleted else draft.text;
        try std.testing.expectEqualStrings(expected_text, normal.composition().bytes);

        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        try held.keys("\x1b[200~");
        try held.keys(draft.text);
        try held.keys("\x1b[201~");
        try std.testing.expectEqualStrings(draft.text, self.input.composition().bytes);
        self.input.editor().setCursor(draft.cursor);
        const file = try held.adopt(100);
        defer file.close(std.testing.io);
        if (row == .draft) try held.keys("x\x7f");
        try held.keys("\x1b[6~");
        _ = try held.draw();
        const before = self.app_preview.first;
        try held.keys(case.bytes);
        if (row == .draft and case.key == .up and !draft.multiline) {
            try std.testing.expect(self.input.stashed());
            try std.testing.expectEqualStrings(draft.text, self.input.composition().bytes);
            try std.testing.expectEqual(draft.cursor, self.input.composition().cursor);
            try std.testing.expectEqual(ConsentPolicy.Row.draft, self.app_consent.row);
            try std.testing.expectEqual(ConsentPolicy.Choice.allow_once, self.app_consent.highlight);
        } else if (row == .draft) {
            try std.testing.expectEqualStrings(normal.composition().bytes, self.input.composition().bytes);
            try std.testing.expectEqual(normal.composition().cursor, self.input.composition().cursor);
            try std.testing.expectEqual(ConsentPolicy.Row.draft, self.app_consent.row);
            try std.testing.expectEqual(ConsentPolicy.Choice.allow_once, self.app_consent.highlight);
            try std.testing.expect(self.presence == .here);
        } else {
            try std.testing.expectEqualStrings(draft.text, self.input.composition().bytes);
            try std.testing.expectEqual(draft.cursor, self.input.composition().cursor);
            try std.testing.expectEqual(@as(?Outcome, null), held.left);
            const highlight: ConsentPolicy.Choice = if (case.key == .right) .deny else .allow_once;
            try std.testing.expectEqual(highlight, self.app_consent.highlight);
        }
        _ = try held.draw();
        const latest = row == .selector and case.key == .end;
        const scroll_order: std.math.Order = if (latest) .lt else if (vertical and row == .selector) if (case.key == .up) .lt else .gt else .eq;
        try std.testing.expectEqual(scroll_order, self.app_preview.first.order(before));
        if (latest) try std.testing.expectEqualDeep(@as(viewport.Position, .{}), self.app_preview.first);
        try std.testing.expect(self.submission.core.intent == null);
        try std.testing.expectEqual(@as(?u64, 0xa), self.app_consent.actionId());
    }
}

test "App Session link click leaves for the peer only where Esc would leave" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    held.self.app_hooks.on_open = HeldFrontend.recordPeerOpen;
    try seedFeed(held.screen, "\x1b[2;8m← Received message from " ++ TerminalText.link_open ++ TerminalText.session_link ++ "m3n4p5" ++ TerminalText.link_end ++ "\x1b[4mPlan" ++ TerminalText.link_close ++ "\x1b[0m\x1b[2;8m\x1b[0m\n");
    try held.keys("keep me");
    try held.click("Plan");
    try std.testing.expect(try rowWith(held, "Esc returns to the overview once the draft is empty.") != null);
    try std.testing.expectEqual(0, held.peer_opened);
    try std.testing.expect(held.left == null);
    try std.testing.expect(try rowWith(held, "keep me") != null);
    try held.keys("\x1b[27u\x1b[27u");
    try held.click("Received");
    try std.testing.expectEqual(0, held.peer_opened);
    try held.click("Plan");
    try std.testing.expectEqualStrings("m3n4p5", &held.peer_id);
    try std.testing.expectEqual(@as(?Outcome, .returned), held.left);
}

fn firstPending(self: *const Self) bool {
    return self.prospective != null and self.submission.facts().view != null;
}

fn startInput(self: *Self) void {
    self.footer = .{};
    self.input.init();
    self.menu.reset(self.init.gpa);
}

pub const Back = client_core.Back;

pub fn back(self: *Self, room: bool) Back {
    std.debug.assert(self.presence == .leaving and self.presence.leaving.staysInApp());
    const settling = timing.begin();
    const settled = self.settle({});
    timing.end(settling, .departure_settle, 0);
    const result = client_core.Leaving.returning(settled, self.submission.facts(), self.chat.status().diagnostic != null, room);
    if (result.discard) _ = self.submission.send(.discard) catch unreachable;
    if (result.back == .overview) {
        self.submission.close();
        _ = self.submission.send(.dispose) catch unreachable;
    }
    return result.back;
}

pub const Departure = departure.Exit;
pub const Close = departure.Close;

pub fn leave(self: *Self, ended: anyerror!Outcome, restored: anyerror!void) Departure {
    const result = self.settleDeparture(ended, restored);
    self.writeDeparture(result);
    return result;
}

pub fn settleDeparture(self: *Self, ended: anyerror!Outcome, restored: anyerror!void) Departure {
    const settled = self.settle(restored);
    self.submission.close();
    _ = self.submission.send(.dispose) catch unreachable;
    var result = departure.exit(settled, ended, self.leaving());
    if (self.app_consent.asking()) self.app_card.withdraw();
    const failure = result.failure orelse return result;
    if (failure == error.CanonicalStoreFailure and self.chat.status().reports_canonical) result.end = error.CallerFailure;
    return result;
}

pub fn holdsRequest(self: *const Self) bool {
    return self.submission.facts().view != null;
}

fn leaving(self: *const Self) departure.Leaving {
    return .{
        .unresolved = self.submission.facts().view != null,
        .action_view = self.app_consent.asking(),
        .first_action = self.chat.status().work.awaited(),
        .guidance = self.chat.status().diagnostic != null or self.chat.status().inspecting,
    };
}

pub fn writeDeparture(self: *Self, result: Departure) void {
    var bytes: [1024]u8 = undefined;
    var out = std.Io.Writer.fixed(&bytes);
    if (self.chat.status().diagnostic) |pending| {
        pending.failure.write(&out) catch unreachable;
        stderr.diagnostic("rui: Read failed: {s}\n", .{out.buffered()});
    }
    if (result.recovery_before_notice) self.recoveryGuide();
    if (self.chat.status().command_pending) self.commandOutputGuide();
    if (result.advice()) |text| stderr.diagnostic("{s}", .{text});
}

pub fn stop(self: *Self) void {
    if (self.chat.status().inspecting) self.interrupted.requestStop();
    self.reader.cancel();
    self.skill_task.cancel();
    _ = self.submission.send(.cancel) catch unreachable;
}

fn settle(self: *Self, restored: anyerror!void) Settled {
    var skills_error = self.dropSkills();
    const reader = self.joinReader();
    self.finishConfigure(if (reader != .absent and self.job.request.read.purpose().phase().readsConfigure(self.configureJob())) self.job.result.configure else .{}) catch |err| {
        if (skills_error == null) skills_error = err;
    };
    self.settleConfigureObservations(reader) catch |err| {
        if (skills_error == null) skills_error = err;
    };
    var admission = self.submission.join();
    self.presentAdmission(admission) catch |err| {
        admission = .{ .failed = .{ .err = err } };
    };
    if (self.submission.facts().running) admission = self.joinAdmission();
    return .{ .restored = restored, .reader = reader, .admission_error = admission.failure(), .skills_error = skills_error };
}

test "still image formats offered by the terminal paste as labelled originals" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    try held.settle();
    var ctx = held.context();
    const root = held.root.widget();
    inline for (.{ .{ "image/gif", input_media.gif_fixture }, .{ "image/webp", input_media.webp_fixture }, .{ "image/gif", input_media.animated_gif } }, 0..) |row, i| {
        const mime = for (clipboard_options.choices) |choice| {
            if (choice == .read and std.mem.eql(u8, choice.read.mime, row[0])) break choice.read.mime;
        } else return error.TestExpectedClipboardChoice;
        var result: vxfw.clipboard.Result = .{
            .generation = Root.clipboardGeneration(root) orelse return error.TestExpectedClipboardDestination,
            .outcome = .{ .binary = .{ .mime = mime, .bytes = try std.heap.page_allocator.dupe(u8, row[1]) } },
        };
        defer if (result.takeBinary()) |bytes| std.heap.page_allocator.free(bytes);
        try root.handleEvent(&ctx, .{ .clipboard_read = &result });
        if (i < 2) try std.testing.expectEqual(protocol.contentDigest(row[1]), held.self.input.images()[i].digest());
    }
    try std.testing.expectEqual(2, held.self.input.images().len);
    try std.testing.expect((try rowWith(held, "Animated images")) != null);
    try std.testing.expect((try rowWith(held, "[Image 2]")) != null);
}

test "SUI-113 clipboard paste stays in its originating composer until Enter" {
    const png = @embedFile("codecs/fixtures/image-input/pixel.png");
    const held = try HeldFrontend.create();
    defer held.destroy();
    try held.settle();
    _ = held.self.input.append("caption");
    var ctx = held.context();
    const root = held.root.widget();
    for ([_]bool{ true, false }) |change_draft| {
        var result: vxfw.clipboard.Result = .{
            .generation = Root.clipboardGeneration(root) orelse return error.TestExpectedClipboardDestination,
            .outcome = .{ .binary = .{ .mime = input_media.Format.png.mime(), .bytes = try std.heap.page_allocator.dupe(u8, png) } },
        };
        defer if (result.takeBinary()) |bytes| std.heap.page_allocator.free(bytes);
        if (change_draft) try held.keys("!");
        try root.handleEvent(&ctx, .{ .clipboard_read = &result });
        try std.testing.expectEqual(@intFromBool(!change_draft), held.self.input.images().len);
        try std.testing.expect(held.self.submission.core.intent == null);
    }
    try std.testing.expectEqualStrings("caption!", held.self.input.composition().bytes);
    try std.testing.expect((try rowWith(held, "[Image 1]")) != null);
    var failure: vxfw.clipboard.Result = .{
        .generation = Root.clipboardGeneration(root) orelse return error.TestExpectedClipboardDestination,
        .outcome = .{ .failure = .unavailable },
    };
    try root.handleEvent(&ctx, .{ .clipboard_read = &failure });
    try std.testing.expect((try rowWith(held, "Could not read the clipboard")) != null);
    try std.testing.expectEqual(protocol.contentDigest(png), held.self.input.images()[0].digest());
    try std.testing.expectEqualStrings("caption!", held.self.input.composition().bytes);
    for (2..8) |number| {
        try held.self.attachImage(try std.heap.page_allocator.dupe(u8, png));
        try std.testing.expectEqual(number, held.self.input.images().len);
    }
    try std.testing.expect((try rowWith(held, "[Image 1]")) != null);
    const fill = try Input.Image.validate(png);
    while (held.self.input.images().len < Input.max_images) try held.self.input.addImage(fill);
    try std.testing.expectError(error.TooManyImages, held.self.input.addImage(fill));
    try held.self.attachImage(try std.heap.page_allocator.dupe(u8, png));
    try std.testing.expectEqual(Input.max_images, held.self.input.images().len);
    try say_text.expect("! A message holds at most 1499 images", held.self.notice.pending().?);
    try held.keys("\x1b[H\x7f");
    try std.testing.expectEqual(Input.max_images - 1, held.self.input.images().len);
    for (1..Input.max_images) |_| try held.keys("\x7f");
    try std.testing.expectEqual(0, held.self.input.images().len);
    try std.testing.expectEqualStrings("caption!", held.self.input.composition().bytes);
}

test "a draft holding fewer, as many or more images than get thumbnails draws, and the viewer opens its last image" {
    const image = try Input.Image.validate(@embedFile("codecs/fixtures/image-input/pixel.png"));
    for ([_]usize{ composer_thumbnails.max_tiles - 1, composer_thumbnails.max_tiles, composer_thumbnails.max_tiles + 1 }) |count| {
        errdefer std.debug.print("held images={d}\n", .{count});
        const held = try HeldFrontend.create();
        defer held.destroy();
        try held.settle();
        var ctx = held.context();
        for (0..count) |_| try held.self.input.addImage(image);
        _ = try held.shown();
        held.self.openViewer(&ctx, .{ .draft = count - 1 });
        try std.testing.expect((try rowWith(held, "Image")) != null);
        try std.testing.expectEqual(@as(?usize, count - 1), held.self.viewer.at);
    }
}

test "image viewer owns Tab, pointer and delayed paste over the split chat" {
    const focus = @import("app_input.zig").currentFocus;
    const Gesture = enum { tab, reverse, click, clipboard, returned };
    for (std.enums.values(Gesture)) |gesture| for (std.enums.values(enum { uncovered, keyboard, mouse, history })) |cover| {
        errdefer std.debug.print("gesture={s} cover={s}\n", .{ @tagName(gesture), @tagName(cover) });
        const held = try HeldFrontend.create();
        defer held.destroy();
        held.size = .{ .width = 140, .height = 26 };
        try held.settle();
        var ctx = held.context();
        const image = try Input.Image.validate(@embedFile("codecs/fixtures/image-input/pixel.png"));
        try held.self.input.addImage(image);
        held.self.app_hooks.thumbnails = fakeThumbnails;
        const root = held.root.widget();
        const frame = try root.draw(.{ .arena = held.arena.allocator(), .cell_arena = held.arena.allocator(), .min = .{}, .max = held.size, .cell_size = .{ .width = 10, .height = 20 } });
        const generation = Root.clipboardGeneration(root) orelse return error.TestExpectedClipboardDestination;
        switch (cover) {
            .uncovered => {},
            .keyboard => try held.keys("\x1b[A\r"),
            .mouse => {
                const origin = FeedView.originIn(frame, held.self.app_input.composer.widget(), 0, 0) orelse return error.TestExpectedComposer;
                for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| try @import("testing/app_events.zig").mouse(&ctx, frame, .{
                    .row = @intCast(origin.row + 1),
                    .col = @intCast(origin.col + 2),
                    .button = .left,
                    .type = kind,
                    .mods = .{},
                });
            },
            .history => try appImage(&held.self, &ctx, .{ .digest = image.digest(), .at = 0, .count = 1 }),
        }
        const covered = cover != .uncovered;
        const title = "Image 1 of 1";
        testEnsureQueue(&held.self);
        const shown = try root.draw(.{ .arena = held.arena.allocator(), .cell_arena = held.arena.allocator(), .min = .{}, .max = held.size, .cell_size = .{} });
        try std.testing.expectEqual(covered, std.mem.indexOf(u8, try held.rendered(shown), title) != null);
        const before = focus(held.root.input);
        switch (gesture) {
            .click => try @import("testing/app_events.zig").mouse(&ctx, shown, .{ .row = 2, .col = 2, .button = .left, .type = .press, .mods = .{} }),
            .tab, .reverse => for (0..3) |_| {
                try held.keys(if (gesture == .tab) "\t" else "\x1b[Z");
                try std.testing.expectEqual(covered, before == focus(held.root.input));
                if (!covered) break;
                try std.testing.expect(std.mem.indexOf(u8, try held.shownThroughRoot(), title) != null);
            },
            .clipboard, .returned => {
                if (covered and gesture == .returned) try held.keys("\x1b");
                var result: vxfw.clipboard.Result = .{ .generation = generation, .outcome = .{ .text = "x" } };
                try root.handleEvent(&ctx, .{ .clipboard_read = &result });
                try std.testing.expectEqualStrings(if (covered) "" else "x", held.self.input.composition().bytes);
            },
        }
        if (gesture == .tab or gesture == .click) try std.testing.expectEqual(covered, before == focus(held.root.input));
        try std.testing.expectEqual(covered and gesture != .returned, std.mem.indexOf(u8, try held.shownThroughRoot(), title) != null);
    };
}

test "image viewer root sends SGR zoom and drag, shortcuts and keys to draft, sent image and diagram" {
    const diagrams = @import("diagram_feed.zig");
    const Fixture = struct {
        fn at(_: *anyopaque, _: [32]u8) ?vaxis.Image {
            return .init(42, 1000, 500);
        }
        fn start(_: *anyopaque, _: diagrams.Diagrams.Ticket, _: diagrams.Request) void {
            unreachable;
        }
        fn cancel(_: *anyopaque, _: diagrams.Diagrams.Ticket) void {
            unreachable;
        }
        fn draw(held: *HeldFrontend) !vxfw.Surface {
            testEnsureQueue(&held.self);
            return held.root.widget().draw(.{ .arena = held.arena.allocator(), .cell_arena = held.arena.allocator(), .min = .{}, .max = held.size, .cell_size = .{ .width = 10, .height = 20 } });
        }
        fn thumbnails(_: *anyopaque, _: []const feed_window.Image) composer_thumbnails.Shown {
            var shown: composer_thumbnails.Shown = @splat(null);
            shown[0] = .init(1, 100, 100);
            shown[1] = .init(2, 800, 100);
            return shown;
        }
        fn sgr(ctx: *vxfw.EventContext, frame: vxfw.Surface, bytes: []const u8) !void {
            var parser: vaxis.Parser = .{};
            const result = try parser.parse(bytes, null);
            try @import("testing/app_events.zig").mouse(ctx, frame, result.event.?.mouse);
            try std.testing.expect(ctx.consume_event);
        }
    };
    for (std.enums.values(enum { draft, sent, diagram })) |source| {
        errdefer std.debug.print("source={s}\n", .{@tagName(source)});
        const held = try HeldFrontend.create();
        defer held.destroy();
        try held.settle();
        var ctx = held.context();
        var previews: diagrams.Diagrams = .{ .context = held, .start = Fixture.start, .cancel = Fixture.cancel, .profile = .{ .renderer = "test", .backend = "test", .options = "", .fonts = "", .metrics = "" }, .viewer = Fixture.at };
        const image = try Input.Image.validate(@embedFile("codecs/fixtures/image-input/pixel.png"));
        for (0..2) |_| try held.self.input.addImage(image);
        held.self.app_hooks.thumbnails = Fixture.thumbnails;
        _ = try Fixture.draw(held);
        if (source == .draft) {
            held.self.openViewer(&ctx, .{ .draft = 0 });
        } else {
            if (source == .diagram) held.self.app_hooks.diagrams = &previews else held.self.app_hooks.thumbnail_at = Fixture.at;
            try appImage(&held.self, &ctx, .{ .digest = image.digest(), .at = 0, .count = 2 });
        }
        const viewer = &held.self.image_view;
        var frame = try Fixture.draw(held);
        try std.testing.expectEqual(null, viewer.controls.?.get(.left));
        try std.testing.expectEqual(null, viewer.controls.?.get(.zoom_out));
        try std.testing.expectEqual(source == .draft, viewer.controls.?.get(.right) != null);
        for (0..8) |_| try Fixture.sgr(&ctx, frame, "\x1b[<64;46;12M");
        try std.testing.expectEqual(2.0, viewer.viewport.scale());
        frame = try Fixture.draw(held);
        try std.testing.expect(std.mem.indexOf(u8, try held.rendered(frame), "200%") != null);
        const before = viewer.viewport.center.x;
        try Fixture.sgr(&ctx, frame, "\x1b[<0;46;12M");
        try Fixture.sgr(&ctx, frame, "\x1b[<32;40;12M");
        try Fixture.sgr(&ctx, frame, "\x1b[<0;40;12m");
        try std.testing.expect(viewer.viewport.center.x > before);
        try std.testing.expectEqual(null, viewer.viewport.drag);
        const panned = viewer.viewport.center;
        try Fixture.sgr(&ctx, frame, "\x1b[<0;46;12M");
        try appCapture(&held.self, &ctx, .focus_out);
        try Fixture.sgr(&ctx, frame, "\x1b[<32;40;12M");
        try std.testing.expectEqual(panned, viewer.viewport.center);
        try Fixture.sgr(&ctx, frame, "\x1b[<1;40;12M");
        try std.testing.expectEqual(1.0, viewer.viewport.scale());
        try held.keys("+=-\x1b[C");
        try std.testing.expectApproxEqAbs(@sqrt(2.0), viewer.viewport.scale(), 0.0001);
        if (source == .draft) try std.testing.expectEqual(0, held.self.viewer.at.?);
        try held.keys("\x1b");
        frame = try Fixture.draw(held);
        if (source == .draft) {
            try held.keys("\x1b[C++\x1b[C");
            try Fixture.sgr(&ctx, frame, "\x1b[<64;46;12M");
            frame = try Fixture.draw(held);
            try std.testing.expectEqual(1, held.self.viewer.at.?);
            try std.testing.expectEqual(2.0, viewer.viewport.scale());
            try std.testing.expect(viewer.viewport.center.x > 0.5);
            try held.keys("\x1b");
            frame = try Fixture.draw(held);
            try held.keys("\x1b[D\x1b[C+");
            try Fixture.sgr(&ctx, frame, "\x1b[<1;46;12M");
            frame = try Fixture.draw(held);
            try std.testing.expect(std.mem.indexOf(u8, try held.rendered(frame), "141%") != null);
            try held.keys("\x1b");
            frame = try Fixture.draw(held);
            const prev = viewer.controls.?.get(.left).?;
            try @import("testing/app_events.zig").mouse(&ctx, frame, .{ .row = @intCast(prev.row), .col = @intCast(prev.col), .button = .left, .type = .press, .mods = .{} });
            try std.testing.expectEqual(0, held.self.viewer.at.?);
            frame = try Fixture.draw(held);
        }
        const plus = viewer.controls.?.get(.zoom_in).?;
        try std.testing.expectEqual(3, plus.width);
        try @import("testing/app_events.zig").mouse(&ctx, frame, .{ .row = @intCast(plus.row), .col = @intCast(plus.col), .button = .left, .type = .press, .mods = .{} });
        try std.testing.expect(viewer.viewport.scale() > 1);
        for (0..2) |i| {
            frame = try Fixture.draw(held);
            const esc = viewer.controls.?.get(.escape).?;
            try @import("testing/app_events.zig").mouse(&ctx, frame, .{ .row = @intCast(esc.row), .col = @intCast(esc.col), .button = .left, .type = .press, .mods = .{} });
            try std.testing.expectEqual(i == 0, held.self.keptViewing() != null);
        }
    }
}

test "an opened draft image takes the viewer's keys, and a place left by removals elsewhere never reopens it" {
    const png = @embedFile("codecs/fixtures/image-input/pixel.png");
    const held = try HeldFrontend.create();
    defer held.destroy();
    try held.settle();
    var ctx = held.context();
    for (0..3) |_| try held.self.attachImage(try std.heap.page_allocator.dupe(u8, png));
    held.self.openViewer(&ctx, .{ .draft = 1 });
    try held.keys("\x1b[Cx");
    try std.testing.expectEqual(@as(?usize, 2), held.self.viewer.at);
    try std.testing.expectEqualStrings("", held.self.input.composition().bytes);
    try held.keys("\x7f\x1b[3~");
    try std.testing.expectEqual(3, held.self.input.images().len);
    try std.testing.expectEqual(@as(?usize, 2), held.self.viewer.at);
    try held.keys("\x1b");
    try std.testing.expectEqual(@as(?usize, null), held.self.viewer.at);
    try held.keys("y");
    try std.testing.expectEqualStrings("y", held.self.input.composition().bytes);
    held.self.viewer.at = 1;
    held.self.removeImage(1);
    held.self.removeImage(0);
    for (0..2) |_| try held.self.attachImage(try std.heap.page_allocator.dupe(u8, png));
    try std.testing.expectEqual(@as(?usize, null), held.self.viewer.at);
    try held.keys("z");
    try std.testing.expectEqualStrings("yz", held.self.input.composition().bytes);
}

test "a sent message's image opens over the screen and ignores draft navigation" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    try held.settle();
    var ctx = held.context();
    const digest: [32]u8 = @splat(7);
    try appImage(&held.self, &ctx, .{ .digest = digest, .at = 1, .count = 2 });
    const cover = try held.shownThroughRoot();
    try std.testing.expect(std.mem.indexOf(u8, cover, "Image 2 of 2") != null);
    try std.testing.expect(std.mem.indexOf(u8, cover, "esc") != null);
    try std.testing.expect(std.mem.indexOf(u8, cover, "⌫") == null);
    try std.testing.expect(std.mem.indexOf(u8, cover, "← →") == null);
    try held.keys("\x1b[Dx");
    try std.testing.expect(held.self.history_viewing != null);
    try std.testing.expectEqualStrings("", held.self.input.composition().bytes);
    try held.keys("\x1b");
    try std.testing.expect(held.self.history_viewing == null);
}

fn fakeThumbnails(_: *anyopaque, images: []const feed_window.Image) composer_thumbnails.Shown {
    var shown: composer_thumbnails.Shown = @splat(null);
    for (images, 0..) |_, index| {
        if (index < shown.len) shown[index] = vaxis.Image.init(@intCast(index + 1), 100, 100);
    }
    return shown;
}

fn drawPictured(held: *HeldFrontend) !vxfw.Surface {
    testEnsureQueue(&held.self);
    return held.self.widget().draw(.{ .arena = held.arena.allocator(), .cell_arena = held.arena.allocator(), .min = .{}, .max = held.size, .cell_size = .{ .width = 10, .height = 20 } });
}

test "late image support makes room for a growing partial prefix or waits for space" {
    for ([_]bool{ true, false }) |reclaimable| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        held.caps.images = true;
        held.screen.vx.screen.width = 80;
        held.screen.height = if (reclaimable) 1 else 2000;
        const window = &held.screen.feed;
        const filler = @as([21999]u8, @splat('f')) ++ "\n";
        for (1..4) |position| try window.append(&.{.{ .key = .{ .position = position }, .text = .{ .bytes = filler } }});
        const key: feed_window.Key = .{ .position = 4 };
        try window.append(&.{.{ .key = key, .pieces = 3, .text = .{ .bytes = "[Image 1]\ncaption\n" }, .images = .{ .mode = .labelled } }});
        held.screen.anchor.apply(.{ .pin = .{ .key = key, .line = 1 } });
        const payload = TerminalText.tiles_on ++ "caption\n" ++ @as([1024]u8, @splat('x')) ++ "\n";
        self.files.inspection = try held.tmp.dir.createFile(std.testing.io, "image", .{ .read = true });
        defer self.files.inspection.close(std.testing.io);
        try self.files.inspection.writePositionalAll(std.testing.io, payload, 0);
        self.job = .{};
        self.job.result.row_count = 1;
        const row = &self.job.result.rows[0];
        row.* = .{ .key = key, .pieces = 3, .length = payload.len, .offset = 0, .tight = false };
        row.images.add(.{ .owner = .{ .message = 1 }, .ordinal = 0, .reference = .{ .digest = @splat(1), .length = 1 }, .media = .{ .format = .png, .width = 4, .height = 3 } });
        try self.showRefreshedRows(self.rowRefresh().?);
        if (!reclaimable) {
            try std.testing.expectEqual(4, window.count);
            try std.testing.expectEqualStrings("[Image 1]\ncaption\n", window.text(key).bytes);
            try std.testing.expectEqual(1, held.screen.anchor.anchor.at.line);
            try std.testing.expect(self.rowRefresh() == null);
            window.trim(1, 0);
            try self.showRefreshedRows(self.rowRefresh().?);
        }
        try std.testing.expectEqual(3, window.count);
        try std.testing.expectEqual(1, window.entries[2].images.count);
        try std.testing.expectEqual(key, held.screen.anchor.anchor.at.key);
        try std.testing.expectEqual(0, held.screen.anchor.anchor.at.line);
        try std.testing.expect(self.rowRefresh() == null);
    }
}

test "late image support replaces resident pieces together without moving the anchor or retrying stale results" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    const window = &held.screen.feed;
    const key: feed_window.Key = .{ .position = 2 };
    try seedFeed(held.screen, "previous");
    const second: feed_window.Key = .{ .position = 2, .piece = 1 };
    try window.append(&.{
        .{ .key = key, .pieces = 2, .text = .{ .bytes = "[Image 1]\n" }, .images = .{ .mode = .labelled } },
        .{ .key = second, .pieces = 2, .text = .{ .bytes = "caption\nend\n" }, .images = .{ .mode = .labelled } },
        .{ .key = .{ .position = 3 }, .text = .{ .bytes = "later\n" } },
    });
    held.screen.anchor.apply(.{ .pin = .{ .key = second } });
    try std.testing.expect(self.rowRefresh() == null);
    held.caps.images = true;
    const refresh = self.rowRefresh().?;
    try std.testing.expectEqual(key, refresh.key);
    const payload = TerminalText.tiles_on ++ "caption\n";
    self.files.inspection = try held.tmp.dir.createFile(std.testing.io, "image", .{ .read = true });
    defer self.files.inspection.close(std.testing.io);
    try self.files.inspection.writePositionalAll(std.testing.io, payload ++ "end\n", 0);
    self.job = .{};
    self.job.result.row_count = 2;
    self.job.result.rows[1] = .{ .key = second, .pieces = 2, .offset = payload.len, .length = 4, .tight = false };
    const row = &self.job.result.rows[0];
    row.* = .{ .key = key, .pieces = 2, .length = payload.len, .offset = 0, .tight = false };
    row.images.add(.{ .owner = .{ .message = 1 }, .ordinal = 0, .reference = .{ .digest = @splat(1), .length = 1 }, .media = .{ .format = .png, .width = 4, .height = 3 } });
    try self.showRefreshedRows(refresh);
    try std.testing.expectEqual(4, window.count);
    try std.testing.expectEqualStrings("caption\n", window.text(key).bytes);
    try std.testing.expectEqualStrings("end\n", window.text(second).bytes);
    try std.testing.expectEqual(1, window.entries[1].images.count);
    try std.testing.expectEqual(key, held.screen.anchor.anchor.at.key);
    try std.testing.expectEqual(0, held.screen.anchor.anchor.at.line);
    try std.testing.expect(self.rowRefresh() == null);
    window.trim(0, 3);
    try window.append(&.{.{ .key = key, .text = .{ .bytes = "new row\n" }, .images = .{ .mode = .labelled } }});
    const revision = window.revision;
    try self.showRefreshedRows(refresh);
    try std.testing.expectEqual(revision, window.revision);
    try std.testing.expectEqualStrings("new row\n", window.text(key).bytes);
    const retry = self.rowRefresh().?;
    self.job.result.row_count = 0;
    try self.showRefreshedRows(retry);
    try std.testing.expect(self.rowRefresh() == null);
}

test "a frame releases vanished feed images at once and preserves the open viewer and draft" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    try held.settle();
    const self = &held.self;
    self.app_hooks.thumbnails = fakeThumbnails;
    const draft = try Input.Image.validate(@embedFile("codecs/fixtures/image-input/pixel.png"));
    try self.input.addImage(draft);
    var document: viewport.Sized(512, true) = .{};
    try document.append(TerminalText.tiles_on ++ TerminalText.user_message_on ++ "short\n" ++ TerminalText.user_message_off);
    try document.prepare();
    var images: feed_window.Images = .{};
    for (1..3) |i| images.add(.{ .digest = @splat(@intCast(i)), .media = .{ .format = .png, .width = 4, .height = 3 } });
    images.total = 2;
    try held.screen.feed.append(&.{.{ .key = .{ .position = 1 }, .text = feed_window.Text.fromDocument(&document), .images = images }});
    _ = try drawPictured(held);
    try std.testing.expectEqual(3, self.held_thumbnails.count);
    var ctx = held.context();
    try appImage(self, &ctx, .{ .digest = @splat(2), .at = 1, .count = 2 });
    held.screen.feed.trim(1, 0);
    _ = try drawPictured(held);
    try std.testing.expectEqual(2, self.held_thumbnails.count);
    try std.testing.expectEqual(draft.digest(), self.held_thumbnails.images[0].digest);
    try std.testing.expectEqual(@as([32]u8, @splat(2)), self.held_thumbnails.images[1].digest);
    _ = try drawPictured(held);
    try std.testing.expectEqual(2, self.held_thumbnails.count);
    try held.keys("\x1b");
    _ = try drawPictured(held);
    try std.testing.expectEqual(1, self.held_thumbnails.count);
}

fn expectDraftThumbnail(held: *HeldFrontend) !void {
    const Find = struct {
        fn widget(surface: vxfw.Surface, target: vxfw.Widget) ?vxfw.Surface {
            if (surface.widget.eql(target)) return surface;
            for (surface.children) |child| if (@This().widget(child.surface, target)) |found| return found;
            return null;
        }
    };
    const composer = Find.widget(try drawPictured(held), held.self.app_input.composer.widget()) orelse return error.TestExpectedComposer;
    for (composer.children) |child| {
        if (child.surface.size.width == 0 or child.surface.size.height == 0) continue;
        const placement = child.surface.readCell(0, 0).image orelse continue;
        try std.testing.expectEqual(1, placement.img_id);
        try std.testing.expect(child.origin.row + child.surface.size.height < composer.size.height);
        return;
    }
    return error.TestExpectedThumbnail;
}

fn shownPictured(held: *HeldFrontend) ![]const u8 {
    return held.rendered(try drawPictured(held));
}

test "up on the draft's first line selects the last image tile, and only with tiles pictured" {
    const image = try Input.Image.validate(@embedFile("codecs/fixtures/image-input/pixel.png"));
    const held = try HeldFrontend.create();
    defer held.destroy();
    try held.settle();
    held.self.app_hooks.thumbnails = fakeThumbnails;
    try held.keys("\x1b[A");
    try std.testing.expectEqual(@as(?usize, null), held.self.tiles.at);
    held.self.input.restore(.{ .bytes = "one\ntwo", .cursor = 1 });
    for (0..3) |_| try held.self.input.addImage(image);
    _ = try held.draw();
    try held.keys("\x1b[A");
    try std.testing.expectEqual(@as(?usize, null), held.self.tiles.at);
    try std.testing.expectEqual(@as(usize, 1), held.self.input.editor().cursor());
    _ = try drawPictured(held);
    try held.keys("\x1b[A");
    try std.testing.expectEqual(@as(?usize, 2), held.self.tiles.at);
    try std.testing.expectEqual(@as(usize, 1), held.self.input.editor().cursor());
    try std.testing.expect(std.mem.indexOf(u8, try shownPictured(held), "choose") != null);
}

test "up on a draft line below the first moves the caret, and up on a selected image tile returns to the draft" {
    const image = try Input.Image.validate(@embedFile("codecs/fixtures/image-input/pixel.png"));
    const held = try HeldFrontend.create();
    defer held.destroy();
    try held.settle();
    held.self.app_hooks.thumbnails = fakeThumbnails;
    held.self.input.restore(.{ .bytes = "one\ntwo", .cursor = 7 });
    for (0..3) |_| try held.self.input.addImage(image);
    _ = try drawPictured(held);
    try held.keys("\x1b[A");
    try std.testing.expectEqual(@as(?usize, null), held.self.tiles.at);
    try std.testing.expectEqual(@as(usize, 3), held.self.input.editor().cursor());
    try held.keys("\x1b[A");
    try std.testing.expectEqual(@as(?usize, 2), held.self.tiles.at);
    try held.keys("\x1b[A");
    try std.testing.expectEqual(@as(?usize, null), held.self.tiles.at);
}

test "a draft image click survives keyboard selection but cannot follow a replacement, even an identical copy" {
    const mouse = @import("testing/app_events.zig").mouse;
    const a = try Input.Image.validate(input_media.gif_fixture);
    const b = try Input.Image.validate(@embedFile("codecs/fixtures/image-input/pixel.png"));
    const c = try Input.Image.validate(input_media.webp_fixture);
    const up = "\x1b[A";
    const left = "\x1b[D";
    const backspace = "\x7f";
    const Case = struct { keys: []const u8, third: Input.Image, redraw: bool, remaining: ?[]const Input.Image };
    const cases = [_]Case{
        .{ .keys = up, .third = c, .redraw = true, .remaining = null },
        .{ .keys = up ++ left ++ backspace, .third = c, .redraw = false, .remaining = &.{ a, c } },
        .{ .keys = up ++ left ++ left ++ backspace, .third = b, .redraw = true, .remaining = &.{ b, b } },
    };
    for ([_]bool{ false, true }) |remove| for (cases) |case| {
        errdefer std.debug.print("remove={} redraw={} keys={any}\n", .{ remove, case.redraw, case.keys });
        const held = try HeldFrontend.create();
        defer held.destroy();
        try held.settle();
        held.self.app_hooks.thumbnails = fakeThumbnails;
        for ([_]Input.Image{ a, b, case.third }) |image| try held.self.input.addImage(image);
        const frame = try drawPictured(held);
        const screen = try held.renderScreen(frame);
        var seen: usize = 0;
        var click: vaxis.Mouse = for (screen.buf, 0..) |cell, offset| {
            const hit = if (remove) std.mem.eql(u8, cell.char.grapheme, "✕") else cell.image != null;
            if (!hit) continue;
            seen += 1;
            if (seen == 2) break .{ .row = @intCast(offset / screen.width), .col = @intCast(offset % screen.width), .type = .press, .button = .left, .mods = .{} };
        } else return error.TestExpectedSecondImageControl;
        var ctx = held.context();
        try mouse(&ctx, frame, click);
        try held.keys(case.keys);
        click.type = .release;
        try mouse(&ctx, if (case.redraw) try drawPictured(held) else frame, click);
        const expected: []const Input.Image = case.remaining orelse if (remove) &.{ a, c } else &.{ a, b, c };
        try std.testing.expectEqualSlices(Input.Image, expected, held.self.input.images());
        try std.testing.expectEqual(case.remaining != null, std.mem.indexOf(u8, try shownPictured(held), "choose") != null);
        const result = try held.shownThroughRoot();
        try std.testing.expectEqual(!remove and case.remaining == null, std.mem.indexOf(u8, result, "Image 2 of ") != null);
    };
}

test "an image tile's Enter opens the viewer on it, and its Backspace removes that image from the draft" {
    const image = try Input.Image.validate(@embedFile("codecs/fixtures/image-input/pixel.png"));
    const held = try HeldFrontend.create();
    defer held.destroy();
    try held.settle();
    held.self.app_hooks.thumbnails = fakeThumbnails;
    held.self.input.restore(.{ .bytes = "one\ntwo", .cursor = 1 });
    for (0..3) |_| try held.self.input.addImage(image);
    _ = try drawPictured(held);
    try held.keys("\x1b[A\x1b[D");
    try std.testing.expectEqual(@as(?usize, 1), held.self.tiles.at);
    try held.keys("\r");
    try std.testing.expectEqual(@as(?usize, 1), held.self.viewer.at);
    try std.testing.expectEqual(@as(?usize, null), held.self.tiles.at);
    try held.keys("\x1b");
    try std.testing.expectEqual(@as(?usize, null), held.self.viewer.at);
    _ = try drawPictured(held);
    try held.keys("\x1b[A");
    try held.keys("\x7f");
    try std.testing.expectEqual(@as(usize, 2), held.self.input.images().len);
    try std.testing.expectEqual(@as(?usize, 1), held.self.tiles.at);
    try std.testing.expectEqual(@as(usize, 1), held.self.input.editor().cursor());
}

test "a typed letter leaves the image tile for the draft and is inserted there" {
    const image = try Input.Image.validate(@embedFile("codecs/fixtures/image-input/pixel.png"));
    const held = try HeldFrontend.create();
    defer held.destroy();
    try held.settle();
    held.self.app_hooks.thumbnails = fakeThumbnails;
    held.self.input.restore(.{ .bytes = "", .cursor = 0 });
    for (0..3) |_| try held.self.input.addImage(image);
    _ = try drawPictured(held);
    try held.keys("\x1b[A");
    try std.testing.expectEqual(@as(?usize, 2), held.self.tiles.at);
    try held.keys("y");
    try std.testing.expectEqual(@as(?usize, null), held.self.tiles.at);
    try std.testing.expectEqualStrings("y", held.self.input.composition().bytes);
    try std.testing.expectEqual(@as(usize, 3), held.self.input.images().len);
}

test "Root paste delivery keeps a pending recall from replacing the pasted draft" {
    const Route = enum { composer, approval, clipboard };
    const found: Input.Found = .{ .at = .{ .position = 7, .end = 9 }, .length = 6 };
    for (std.enums.values(Route)) |route| {
        errdefer std.debug.print("paste route={s}\n", .{@tagName(route)});
        const held = try HeldFrontend.create();
        defer held.destroy();
        try held.settle();
        const action_file = if (route == .approval) try held.adopt(3) else null;
        defer if (action_file) |file| file.close(std.testing.io);
        const input = &held.self.input;
        input.restore(.{ .bytes = "original", .cursor = 4, .anchor = found.at });
        input.press(true);
        const loading = input.nextStep().?;
        switch (route) {
            .composer, .approval => {
                try held.keys("\x1b[200~");
                try std.testing.expectEqual(Input.Landing.stale, input.land(loading, found));
                try held.keys("pásted\x1b[201~");
            },
            .clipboard => {
                var ctx = held.context();
                const root = held.root.widget();
                var result: vxfw.clipboard.Result = .{
                    .generation = Root.clipboardGeneration(root) orelse return error.TestExpectedClipboardDestination,
                    .outcome = .{ .text = "pásted" },
                };
                try std.testing.expectEqualStrings("original", input.composition().bytes);
                try root.handleEvent(&ctx, .{ .clipboard_read = &result });
                try std.testing.expectEqual(Input.Landing.stale, input.land(loading, found));
            },
        }
        try std.testing.expectEqualStrings("origpástedinal", input.composition().bytes);
        try std.testing.expectEqual(@as(usize, 11), input.composition().cursor);
        try std.testing.expect(held.self.submission.core.intent == null);
    }
}

test "SUI-129 Ctrl-D detaches only an empty draft and otherwise deletes text at the caret" {
    const image = try Input.Image.validate(@embedFile("codecs/fixtures/image-input/pixel.png"));
    for ([_]bool{ false, true }) |attached| for ([_]bool{ false, true }) |captioned| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        try held.settle();
        const input = &held.self.input;
        if (attached) try input.addImage(image);
        if (captioned) try held.keys("abc\x1b[D");
        try held.keys("\x04");
        try std.testing.expectEqual(if (attached or captioned) null else @as(?Outcome, .detached), held.left);
        try std.testing.expectEqualStrings(if (captioned) "ab" else "", input.composition().bytes);
        try std.testing.expectEqual(@intFromBool(attached), input.images().len);
        try std.testing.expect(held.self.notice.pending() == null);
    };
}

fn commandOutputGuide(self: *const Self) void {
    if (!self.job.result.command_stderr_restored) return;
    const io = self.init.io;
    const size = (self.files.inspection.stat(io) catch return).size;
    if (size == 0) return;
    if (!stderr.tryAcquire()) return;
    defer stderr.release();
    if (!stderr.writeHeld("rui: Interrupted command output:\n")) return;
    var buffer: [4096]u8 = undefined;
    var offset: u64 = 0;
    while (offset < size) {
        const wanted: usize = @intCast(@min(buffer.len, size - offset));
        const count = self.files.inspection.readPositionalAll(io, buffer[0..wanted], offset) catch return;
        if (count == 0 or !stderr.writeHeld(buffer[0..count])) return;
        offset += count;
    }
}

pub fn recoveryGuide(self: *const Self) void {
    var buffer: [512]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    self.writeRecoveryGuide(&out) catch unreachable;
    if (out.buffered().len != 0) stderr.diagnostic("{s}", .{out.buffered()});
}

fn writeRecoveryGuide(self: *const Self, out: *std.Io.Writer) !void {
    try original_state.writeGuide(self.submission.facts().recovery, out);
}

test "frontend exit guidance names the held original, not an accepted one, from the send's own facts" {
    const key = "01234567-89ab-4cde-8012-0123456789ab";
    var self: Self = .{ .init = undefined, .store = "unused", .session = "unused", .directory = "unused", .files = undefined, .command = undefined };
    self.input.init();
    self.submission = .{ .io = std.testing.io, .store = self.store, .directory = self.directory, .input = &self.input, .environment = .empty, .core = .{ .destination = .{ .existing = self.session }, .accepted = .{ .kind = .message, .key = key.* } } };
    self.submission.close();
    self.submission.core.intent = .{ .message = self.input.submitText("new original") };
    var bytes: [512]u8 = undefined;
    var out = std.Io.Writer.fixed(&bytes);
    try self.writeRecoveryGuide(&out);
    try std.testing.expectEqualStrings("rui: Message was not sent: capture did not begin. You may submit it again; no recovery record was published for this attempt.\n", out.buffered());
}

fn slashCommand(self: *Self, ctx: *vxfw.EventContext, text: []const u8) !void {
    switch (slash_route.route(text, .{
        .upgrade = self.upgradePhase(),
        .first_pending = self.prospective != null,
        .archive_state = self.commandArchiveState(),
        .held_submission = self.submission.facts().view != null,
    })) {
        .say => |said| self.notice.update(.{ .post = said }),
        .new_session => try self.newChat(),
        .mcp => try self.app_hooks.root.openMcp(ctx),
        .model => self.requestFooterChoice(.model),
        .archive => try self.perform(.archive),
        .unarchive => try self.converse(.unarchive),
        .pin => |pinned| try self.converse(.{ .pin = pinned }),
        .queue => self.pending.queueCommand(text),
        .discard => {
            _ = self.submission.send(.discard) catch |err| switch (err) {
                error.SubmissionUnresolved => self.notice.update(.{ .post = Say.attention("Unresolved submission retained.") }),
                else => unreachable,
            };
            if (self.submission.facts().view == null) self.chat.update(.poll_now);
        },
        .recover => |key| self.applyComposition(self.composeFacts().step(.{ .recover = key })) catch |err| {
            if (err != error.OriginalBindingMismatch) return err;
            self.notice.update(.{ .post = Say.attention("Recovery key does not match this original submission; nothing sent.") });
        },
        .usage => |name| {
            var writer = self.notice.compose();
            writer.print("Usage: {s}", .{slash_commands.usage.get(name)}) catch unreachable;
            self.notice.update(.{ .post = Say.attention(writer.buffered()) });
        },
        .unknown => self.unknownCommand(text),
    }
}

pub fn cancelOpening(self: *Self, ctx: *vxfw.EventContext) !void {
    _ = try self.requestLeave(null, .close, null);
    try self.depart(ctx);
}

pub fn newSession(self: *Self, ctx: *vxfw.EventContext) !void {
    try self.newChat();
    try self.afterInput(ctx);
}

fn newChat(self: *Self) !void {
    _ = try self.requestLeave(null, .new_chat, null);
}

fn unknownCommand(self: *Self, text: []const u8) void {
    self.notice.update(.{ .post = slash_commands_shared.unknown(self.notice.scratch(slash_commands_shared.unknown_bytes), text) });
}

test "frontend answers local and unknown commands in place and keeps Host commands for inspection" {
    var self: Self = .{ .init = undefined, .store = "unused", .session = "unused", .directory = "unused", .files = undefined, .command = undefined };
    self.input.init();
    self.submission = .{ .io = std.testing.io, .store = self.store, .directory = self.directory, .input = &self.input, .environment = .empty, .core = .{ .destination = .{ .existing = self.session } } };
    const cases = .{
        .{ "/foo bar", "! Unknown command /foo" },
        .{ "/result", "! Usage: /result KEY" },
        .{ "/rename lane four", "" },
    };
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = std.testing.allocator, .cmds = .empty };
    inline for (cases) |case| {
        self.notice.update(.withdraw);
        try self.slashCommand(&ctx, case[0]);
        if (case[1].len != 0) {
            try say_text.expect(case[1], self.notice.pending().?);
            try std.testing.expect(self.pending.command() == null);
        } else {
            try std.testing.expect(self.notice.pending() == null);
            try std.testing.expectEqualStrings(case[0], self.pending.takeCommand().?);
        }
    }
}

test "prospective composer lists workspace skills and attachment reads the Session catalog for the same draft" {
    const Fake = struct {
        const WorkspaceRead = enum { cached, unjoined, failed };
        const workspace = "/draft/workspace";
        const reference = "k7m2qx";
        var workspace_read: WorkspaceRead = undefined;

        fn read(_: client.ReadContext, gpa: std.mem.Allocator, _: []const u8, scope: skill_suggestions.Scope, prefix: []const u8) !skill_suggestions.Page {
            try std.testing.expectEqualStrings("", prefix);
            const name = switch (scope) {
                .workspace => |folder| name: {
                    try std.testing.expectEqualStrings(workspace, folder);
                    if (workspace_read == .failed) return error.InvalidResponse;
                    break :name "workspace-skill";
                },
                .session => |session| name: {
                    try std.testing.expectEqualStrings(reference, session);
                    break :name "session-skill";
                },
            };
            const entries = try gpa.alloc(skill_suggestions.Entry, 1);
            errdefer gpa.free(entries);
            entries[0] = .{ .name = try gpa.dupe(u8, name), .description = "" };
            return .{ .entries = entries, .total = 1 };
        }

        fn answered(self: *Self) !void {
            try std.testing.expect(self.skill_task.thread != null);
            const io = std.testing.io;
            try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(10)), &self.skill_task, Task.completed);
            return self.skill_task.result.outcome.?;
        }
    };
    for (std.enums.values(Fake.WorkspaceRead)) |workspace_read| {
        const held = try HeldFrontend.createWithDrafts("", null);
        defer held.destroy();
        const self = &held.self;
        const route: @FieldType(FirstCreation, "route") = .{ .connection = @import("provider_route.zig").nameOf(.codex), .model = try .from("gpt-5.5") };
        self.openDraft(.{ .route = route, .workspace = try .from(Fake.workspace), .preferences = .{} }, null);
        self.skill_read = Fake.read;
        Fake.workspace_read = workspace_read;

        try held.keys("please /");
        if (workspace_read == .failed) {
            try std.testing.expectError(error.InvalidResponse, Fake.answered(self));
        } else try Fake.answered(self);
        if (workspace_read != .unjoined) try held.settle();
        try std.testing.expectEqual(workspace_read == .cached, std.mem.indexOf(u8, try held.shown(), "/workspace-skill") != null);
        try std.testing.expect(self.isDraft() and self.submission.facts().view == null);

        self.submission.core.destination = .{ .created = Fake.reference.* };
        try self.attachCreated(.{ .reference = Fake.reference.*, .store = .{}, .route = route });
        try std.testing.expect(std.mem.indexOf(u8, try held.shown(), "/workspace-skill") == null);
        var ctx = held.context();
        try held.deliver(&ctx, .focus_in);
        try Fake.answered(self);
        try held.deliver(&ctx, .focus_in);
        const shown = try held.shown();
        try std.testing.expect(std.mem.indexOf(u8, shown, "/session-skill") != null);
        try std.testing.expect(std.mem.indexOf(u8, shown, "/workspace-skill") == null);
        try std.testing.expectEqualStrings("please /", self.input.composition().bytes);
    }
}

fn highlightSlash(held: *HeldFrontend, label: []const u8) !void {
    for (0..slash_commands_shared.List.capacity) |_| {
        const frame = try held.draw();
        if (screenTextPoint(frame, label, 0, 0)) |point| {
            const screen = try held.renderScreen(frame);
            if (screen.readCell(@intCast(point.col), @intCast(point.row)).?.style.reverse) return;
        }
        try held.keys("\x1b[B");
    }
    return error.MissingSlashHighlight;
}

test "a Session lists the skills it saved for the caret's /word, and Enter on a drawn skill replaces the name" {
    const Fake = struct {
        var calls: usize = 0;
        var session: [6]u8 = undefined;
        fn read(_: client.ReadContext, gpa: std.mem.Allocator, _: []const u8, scope: skill_suggestions.Scope, prefix: []const u8) !skill_suggestions.Page {
            calls += 1;
            try std.testing.expect(scope == .session);
            @memcpy(&session, scope.session);
            const entries = try gpa.alloc(skill_suggestions.Entry, 2);
            entries[0] = .{ .name = try gpa.dupe(u8, "recap"), .description = try gpa.dupe(u8, "Summarise") };
            entries[1] = .{ .name = try gpa.dupe(u8, "review"), .description = try gpa.dupe(u8, "Review a change") };
            try std.testing.expectEqualStrings("", prefix);
            return .{ .entries = entries, .total = 2 };
        }
        fn answered(held: *HeldFrontend) !void {
            try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), &held.self, struct {
                fn done(self: *Self) bool {
                    return self.skill_task.completed();
                }
            }.done);
            try held.settle();
            try std.testing.expect(held.self.skill_task.thread == null);
        }
    };
    Fake.calls = 0;
    const held = try HeldFrontend.create();
    defer held.destroy();
    held.self.session = "k7m2qx";
    held.self.skill_read = Fake.read;
    try held.keys("/");
    try Fake.answered(held);
    try held.keys("re");
    try highlightSlash(held, "/recap");
    try held.keys("\r");
    try std.testing.expectEqualStrings("/recap ", held.self.input.composition().bytes);
    try std.testing.expect(held.self.submission.facts().view == null);
    try held.keys("\x15");
    const image = try Input.Image.validate(@embedFile("codecs/fixtures/image-input/pixel.png"));
    try held.self.input.addImage(image);
    held.self.app_hooks.thumbnails = fakeThumbnails;
    try held.keys("please /re");
    try Fake.answered(held);
    try held.keys(" now\x1b[D\x1b[D\x1b[D\x1b[D");
    try held.settle();
    try std.testing.expectEqual(@as(usize, 1), Fake.calls);
    try std.testing.expectEqualStrings("k7m2qx", &Fake.session);
    var shown = try held.shown();
    try std.testing.expect(std.mem.indexOf(u8, shown, "[Image 1]") != null);
    try expectDraftThumbnail(held);
    try std.testing.expect(std.mem.indexOf(u8, shown, "/recap") != null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "Review a change") != null);
    try held.keys("v");
    try held.settle();
    try std.testing.expectEqual(@as(usize, 1), Fake.calls);
    shown = try held.shown();
    try std.testing.expect(std.mem.indexOf(u8, shown, "/recap") == null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "Review a change") != null);
    try held.keys("\r");
    try std.testing.expectEqualStrings("please /review now", held.self.input.composition().bytes);
    try std.testing.expect((try rowWith(held, "[Image 1]")) != null);
    try expectDraftThumbnail(held);
    try std.testing.expectEqual("please /review".len, held.self.input.composition().cursor);
    try held.keys("\x1b[F and /");
    try held.settle();
    try highlightSlash(held, "/recap");
    try held.keys("\r");
    try std.testing.expectEqualStrings("please /review now and /recap ", held.self.input.composition().bytes);
    try std.testing.expect(held.self.submission.facts().view == null);
    try std.testing.expectEqual(@as(usize, 1), Fake.calls);
    try held.keys("\x15/review this change\r");
    try std.testing.expect(held.self.submission.core.intent.? == .message);
    try std.testing.expectEqualStrings("/review this change", try held.self.input.message(held.self.submission.core.intent.?.message));
    const images = try held.self.input.messageImages(held.self.submission.core.intent.?.message);
    try std.testing.expectEqual(1, images.len);
    try std.testing.expectEqual(image.digest(), images[0].digest());
    try held.keys("/review another change\r");
    try std.testing.expectEqualStrings("/review another change", held.self.input.composition().bytes);
    try std.testing.expectEqualStrings("/review this change", try held.self.input.message(held.self.submission.core.intent.?.message));
}

test "slash preview keeps its rows and exposes no picks while a capped page cannot answer" {
    const Entry = skill_suggestions.Entry;
    const first = [_]Entry{
        .{ .name = "arc-first", .description = "First capture" },
        .{ .name = "ar-second", .description = "Second capture" },
        .{ .name = "ar-third", .description = "Third capture" },
    };
    const answer = [_]Entry{
        .{ .name = "arc-first", .description = "First capture" },
        .{ .name = "arc-new", .description = "New capture" },
    };
    for ([_]vxfw.MaxSize{ .{ .width = 46, .height = 30 }, .{ .width = 140, .height = 40 } }) |size| for ([_]bool{ false, true }) |unicode| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        held.size = size;
        held.caps.unicode = unicode;
        const self = &held.self;
        var stage: []const u8 = "first reply";
        errdefer std.debug.print("slash preview width={d} stage={s}\n", .{ size.width.?, stage });
        defer _ = self.skills.reset();
        _ = self.input.append("use /ar");
        const initial = self.skills.next("ar", false).?;
        try std.testing.expect(self.skills.end(initial, .{ .answered = .{ .entries = &first, .total = first.len + 1 } }, "ar") == .none);
        stage = "ranked frame";
        const before = try held.draw();
        const origin = FeedView.originIn(before, self.app_input.widget(), 0, 0).?;
        const point = screenTextPoint(before, "/arc-first", 0, 0) orelse return error.MissingSkill;
        stage = "edited draft";
        _ = self.input.append("c");
        const read = self.skills.next("arc", false).?;
        try expectPreviewInert(held, before, point);
        stage = "waiting frame";
        const waiting = try held.draw();
        try std.testing.expectEqual(origin, FeedView.originIn(waiting, self.app_input.widget(), 0, 0).?);
        const text = try held.rendered(waiting);
        errdefer std.debug.print("waiting frame:\n{s}\n", .{text});
        try std.testing.expect(std.mem.indexOf(u8, text, "use /arc") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "Loading skills") == null);
        try std.testing.expect(std.mem.indexOf(u8, text, "/arc-first") != null);
        try expectPreviewInert(held, waiting, point);
        stage = "settled reply";
        try std.testing.expect(self.skills.end(read, .{ .answered = .{ .entries = &answer, .total = answer.len } }, "arc") != .none);
        try expectPreviewInert(held, waiting, point);
        stage = "settled frame";
        const frame = try held.draw();
        const settled = try held.rendered(frame);
        errdefer std.debug.print("settled frame:\n{s}\n", .{settled});
        try std.testing.expect(std.mem.indexOf(u8, settled, "/arc-new") != null);
        try std.testing.expect(std.mem.indexOf(u8, settled, "Loading skills") == null);
        const fresh = screenTextPoint(frame, "/arc-new", 0, 0) orelse return error.MissingSkill;
        try held.clickAt(frame, fresh);
        try std.testing.expectEqualStrings("use /arc-new ", self.input.composition().bytes);
    };
}

fn expectPreviewInert(held: *HeldFrontend, frame: vxfw.Surface, point: ScreenPoint) !void {
    const self = &held.self;
    try held.clickAt(frame, point);
    try std.testing.expectEqualStrings("use /arc", self.input.composition().bytes);
    try std.testing.expect(self.submission.facts().view == null);
    for ([_][]const u8{ "\t", "\r" }) |key| {
        try held.keys(key);
        try std.testing.expectEqualStrings("use /arc", self.input.composition().bytes);
        try std.testing.expect(self.submission.core.intent == null);
    }
}

test "slash preview survives held and superseded reads until cancellation, failure or empty results" {
    const entries = [_]skill_suggestions.Entry{.{ .name = "stage", .description = "First capture" }};
    const outcome = enum { cancelled, failed, empty, closed };
    for (std.enums.values(outcome)) |result| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        defer _ = self.skills.reset();
        _ = self.input.append("use /");
        try std.testing.expect(std.mem.indexOf(u8, try held.shown(), "Loading skills") != null);
        const initial = self.skills.next("", false).?;
        const page: skill_suggestions.Page = .{ .entries = &entries, .total = 25 };
        _ = self.skills.end(initial, .{ .answered = page }, "");
        const ranked = try held.draw();
        const point = screenTextPoint(ranked, "/stage", 0, 0) orelse return error.MissingSkill;
        _ = self.input.append("s");
        try std.testing.expect(self.skills.next("s", true) == null);
        try std.testing.expect(std.mem.indexOf(u8, try held.shown(), "/stage") != null);
        const older = self.skills.next("s", false).?;
        for ([_][]const u8{ "t", "a", "\x7f" }) |edit| {
            try held.keys(edit);
            const frame = try held.shown();
            try std.testing.expect(std.mem.indexOf(u8, frame, "/stage") != null);
            try std.testing.expect(std.mem.indexOf(u8, frame, "Loading skills") == null);
            try std.testing.expect(self.menu.drawnPick() == null);
        }
        try std.testing.expectEqualStrings("use /st", self.input.composition().bytes);
        try std.testing.expect(self.skills.end(older, .{ .answered = page }, "st") == .free);
        const preview = try held.draw();
        try std.testing.expectEqual(point, screenTextPoint(preview, "/stage", 0, 0).?);
        const current = self.skills.next("st", false).?;
        try held.clickAt(preview, point);
        try std.testing.expectEqualStrings("use /st", self.input.composition().bytes);
        if (result == .closed) try held.keys("\x1b");
        _ = self.skills.end(current, switch (result) {
            .cancelled, .failed => .{ .failed = .{ .cancelled = result == .cancelled } },
            .empty => .{ .answered = .{} },
            .closed => .{ .answered = page },
        }, "st");
        const settled = try held.shown();
        try std.testing.expect(std.mem.indexOf(u8, settled, "/stage") == null);
        try std.testing.expect(std.mem.indexOf(u8, settled, "Loading skills") == null);
        try std.testing.expect(self.menu.drawnPick() == null);
        try std.testing.expect(self.submission.core.intent == null);
    }
}

test "Enter and Esc read every draft as the grammar does, with and without a drawn list" {
    const entries = [_]skill_suggestions.Entry{.{ .name = "review", .description = "Review a change" }};
    const Enter = union(enum) {
        draft: []const u8,
        message: []const u8,
        command,
    };
    const Case = struct {
        text: []const u8,
        caret: ?usize = null,
        list: bool = false,
        cancel_takes: bool = false,
        plain: Enter,
        row: Enter = .{ .draft = "" },
    };
    const cases = [_]Case{
        .{ .text = "/copy", .list = true, .cancel_takes = true, .plain = .command, .row = .command },
        .{ .text = "/effort", .list = true, .cancel_takes = true, .plain = .command, .row = .{ .draft = "/effort " } },
        .{ .text = "/discard", .plain = .command },
        .{ .text = "/reload-skills", .list = true, .cancel_takes = true, .plain = .command, .row = .command },
        .{ .text = "/reload-skills extra", .plain = .command },
        .{ .text = "/reload-skills-extra", .plain = .{ .message = "/reload-skills-extra" } },
        .{ .text = "/new extra", .plain = .command },
        .{ .text = "/re", .list = true, .cancel_takes = true, .plain = .{ .message = "/re" }, .row = .command },
        .{ .text = "/review", .list = true, .cancel_takes = true, .plain = .{ .message = "/review" }, .row = .{ .draft = "/review " } },
        .{ .text = "/review this change", .caret = "/review".len, .list = true, .plain = .{ .message = "/review this change" }, .row = .{ .draft = "/review this change" } },
        .{ .text = "/review this change", .plain = .{ .message = "/review this change" } },
        .{ .text = "/genuinely-unknown", .plain = .{ .message = "/genuinely-unknown" } },
        .{ .text = "/genuinely-unknown this change", .plain = .{ .message = "/genuinely-unknown this change" } },
        .{ .text = "please /review now", .caret = "please /review".len, .list = true, .plain = .{ .message = "please /review now" }, .row = .{ .draft = "please /review now" } },
        .{ .text = "plain text", .plain = .{ .message = "plain text" } },
        .{ .text = "//copy", .plain = .{ .message = "//copy" } },
        .{ .text = "", .plain = .{ .draft = "" } },
    };
    for ([_][]const u8{ "\r", "\x1b" }) |key| {
        for ([_]bool{ false, true }) |drawn| {
            for (cases) |case| {
                const held = try HeldFrontend.create();
                defer held.destroy();
                const self = &held.self;
                errdefer std.debug.print("draft domain: key={any} drawn={} draft={s}\n", .{ key, drawn, case.text });
                defer _ = self.skills.reset();
                try std.testing.expect(self.skills.end(self.skills.next("", false).?, .{ .answered = .{ .entries = @constCast(&entries), .total = entries.len } }, "") == .none);
                _ = self.input.append(case.text);
                self.input.editor().setCursor(case.caret orelse case.text.len);
                if (drawn) _ = try held.draw();
                const listed = drawn and case.list;
                try std.testing.expectEqual(listed, self.menu.current(self.menuSource()) != null);
                try held.keys(key);
                const expected: Enter = if (key[0] != '\r')
                    .{ .draft = if (listed and case.cancel_takes) "" else case.text }
                else if (listed) case.row else case.plain;
                switch (expected) {
                    .draft => |text| {
                        try std.testing.expectEqualStrings(text, self.input.composition().bytes);
                        try std.testing.expect(self.submission.core.intent == null);
                    },
                    .message => |text| {
                        try std.testing.expectEqualStrings("", self.input.composition().bytes);
                        try std.testing.expectEqualStrings(text, try self.input.message(self.submission.core.intent.?.message));
                    },
                    .command => {
                        try std.testing.expectEqualStrings("", self.input.composition().bytes);
                        try std.testing.expect(self.submission.core.intent == null);
                    },
                }
                if (key[0] != '\r' and listed) try std.testing.expect(self.menu.current(self.menuSource()) == null);
            }
        }
    }
}

test "a Session's /reload-skills drops the skills it listed, and the next read lists the reloaded catalog" {
    const Fake = struct {
        var reloaded = false;
        var calls: usize = 0;
        fn read(_: client.ReadContext, gpa: std.mem.Allocator, _: []const u8, _: skill_suggestions.Scope, _: []const u8) !skill_suggestions.Page {
            calls += 1;
            const entries = try gpa.alloc(skill_suggestions.Entry, 1);
            entries[0] = .{ .name = try gpa.dupe(u8, if (reloaded) "release" else "recap"), .description = try gpa.dupe(u8, "") };
            return .{ .entries = entries, .total = 1 };
        }
        fn done(self: *Self) bool {
            return self.skill_task.completed();
        }
        fn command(_: *anyopaque, _: *Task) !void {}
    };
    Fake.reloaded = false;
    Fake.calls = 0;
    const io = std.testing.io;
    const held = try HeldFrontend.create();
    defer held.destroy();
    held.self.skill_read = Fake.read;
    try held.keys("use /r");
    try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(10)), &held.self, Fake.done);
    try held.settle();
    try std.testing.expect(std.mem.indexOf(u8, try held.shown(), "/recap") != null);
    Fake.reloaded = true;
    const reply = try held.tmp.dir.createFile(io, "reloaded", .{ .read = true });
    defer reply.close(io);
    try reply.writePositionalAll(io, "Skills reloaded.\n", 0);
    held.self.files.inspection = reply;
    held.self.chat.inspection.update(.{ .chose = .command });
    held.self.chat.inspection.update(.launched);
    held.self.job.request.read = .{ .inspection = .{ .command = .{ .length = "/reload-skills".len, .configure = slash_route.configures("/reload-skills") } } };
    held.self.job.request.holdCommand("/reload-skills");
    try held.self.launchWith(&held.self.job, Fake.command);
    while (!held.self.reader.completed()) std.Thread.yield() catch {};
    try held.self.settleReader();
    try held.settle();
    try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(10)), &held.self, Fake.done);
    try held.settle();
    try std.testing.expectEqual(@as(usize, 2), Fake.calls);
    const shown = try held.shown();
    try std.testing.expect(std.mem.indexOf(u8, shown, "/release") != null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "/recap") == null);
}

test "a reload with an argument stays local and gives usage" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    _ = self.input.append("/reload-skills extra");
    _ = try held.draw();
    try std.testing.expect(self.menu.drawnPick() == null);
    try held.keys("\r");
    try std.testing.expectEqualStrings("! Usage: /reload-skills", try barShows(held));
    try std.testing.expect(self.pending.admitsCommand());
    try std.testing.expect(self.submission.core.intent == null);
    try std.testing.expectEqualStrings("", self.input.composition().bytes);
}

test "frontend consumed canonical reader and admission failures survive external interruption" {
    const Worker = struct {
        fn fail(_: *anyopaque, _: *Task) !void {
            return error.CanonicalStoreFailure;
        }
    };
    for ([_]bool{ false, true }) |admission| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        const failure: anyerror = blk: {
            if (admission) {
                try self.submission.prepareTestMessage(self.input.submitText("original B"), @splat('B'), .{});
                try self.submission.task.start(std.testing.io, self, Worker.fail);
                if (self.joinAdmission().failure()) |err| break :blk err;
            } else {
                try self.launchWith(&self.job, Worker.fail);
                self.settleReader() catch |err| break :blk err;
            }
            return error.TestUnexpectedResult;
        };
        try std.testing.expectEqual(error.CanonicalStoreFailure, failure);
    }
}

test "a skills read's canonical failure survives leaving the Session" {
    const Worker = struct {
        fn fail(_: *anyopaque, _: *Task) !void {
            return error.CanonicalStoreFailure;
        }
    };
    var self: Self = .{ .init = undefined, .store = "unused", .session = "unused", .directory = "unused", .files = undefined, .command = undefined, .presence = .{ .leaving = .returned } };
    self.init.io = std.testing.io;
    self.init.gpa = std.testing.allocator;
    self.input.init();
    self.submission = .{ .io = std.testing.io, .store = self.store, .directory = self.directory, .input = &self.input, .environment = .empty, .core = .{ .destination = .{ .existing = self.session } } };
    try self.skill_task.start(std.testing.io, &self.skill_job, Worker.fail);
    while (!self.skill_task.completed()) std.Thread.yield() catch {};
    self.stop();
    const failure: ?anyerror = switch (self.back(true)) {
        .overview => null,
        .ended => |ending| if (ending) |_| error.TestUnexpectedResult else |err| err,
    };
    try std.testing.expectEqual(@as(?anyerror, error.CanonicalStoreFailure), failure);
}

test "TUI profile departure settlement includes the held old reader and excludes a delayed new reader" {
    const Worker = struct {
        fn waitForCancellation(raw: *anyopaque, task: *Task) !void {
            const gate: *Task = @ptrCast(@alignCast(raw));
            try test_poll.waitUntil(task.io, test_poll.after(task.io, .fromSeconds(10)), &gate.cancellation.stopped, test_poll.isSet);
            return error.Cancelled;
        }
    };
    const old = try HeldFrontend.create();
    defer old.destroy();
    const next = try HeldFrontend.create();
    defer next.destroy();
    timing.testStart();
    defer timing.testStop();
    old.self.presence = .{ .leaving = .returned };
    try old.self.startTask(.{ .feed = .scan }, &old.self.skill_task, Worker.waitForCancellation);
    try std.testing.expect(!old.self.reader.completed());
    try std.testing.expect(old.self.back(true) == .overview);
    const recorded = timing.testRecord(.departure_settle) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(0, recorded.attempt);
    try std.testing.expect(recorded.startNs() >= old.self.reader.result.started);
    try std.testing.expect(recorded.startNs() <= old.self.reader.result.finished);
    const ended = recorded.startNs() + recorded.duration_ns;
    try std.testing.expect(ended >= old.self.reader.result.finished);

    const reader = &next.self.reader;
    try reader.start(std.testing.io, reader, Worker.waitForCancellation);
    try std.testing.expect(!reader.completed());
    try std.testing.expect(ended <= reader.result.started);
    reader.cancel();
    try std.testing.expectError(error.Cancelled, reader.join());
    try std.testing.expectEqual(2, timing.testCount(.task_wait));
    try std.testing.expectEqual(1, timing.testCount(.departure_settle));
}

test "Esc goes back to the overview only when the joined reader leaves nothing to show" {
    const Worker = struct {
        fn read(_: *anyopaque, task: *Task) !void {
            while (!task.cancellation.stopped.load(.acquire)) std.Thread.yield() catch {};
            return error.Cancelled;
        }
        fn fail(_: *anyopaque, _: *Task) !void {
            return error.CanonicalStoreFailure;
        }
    };
    for ([_]struct { Task.Run, ?anyerror }{ .{ Worker.read, null }, .{ Worker.fail, error.CanonicalStoreFailure } }) |case| {
        var self: Self = .{ .init = undefined, .store = "unused", .session = "unused", .directory = "unused", .files = undefined, .command = undefined, .presence = .{ .leaving = .returned } };
        self.init.io = std.testing.io;
        self.input.init();
        self.submission = .{ .io = std.testing.io, .store = self.store, .directory = self.directory, .input = &self.input, .environment = .empty, .core = .{ .destination = .{ .existing = self.session } } };
        try self.launchWith(&self.job, case[0]);
        self.stop();
        const failure: ?anyerror = switch (self.back(true)) {
            .overview => null,
            .ended => |ending| if (ending) |_| error.TestUnexpectedResult else |err| err,
        };
        try std.testing.expectEqual(case[1], failure);
    }
}

test "SessionFrontend Esc ignores a retired transport or fence failure and keeps a canonical one" {
    const Worker = struct {
        fn transport(_: *anyopaque, task: *Task) !void {
            task.result.failure_origin = .host_transport;
            return error.ConnectionResetByPeer;
        }
        fn fenced(_: *anyopaque, task: *Task) !void {
            return task.requests().failRead(.{ .status = 503, .diagnostic = .{ .type = .{}, .code = try .from("dispatch_fenced") } });
        }
        fn canonical(_: *anyopaque, _: *Task) !void {
            return error.CanonicalStoreFailure;
        }
    };
    const instance: [16]u8 = @splat(1);
    for ([_]bool{ false, true }) |known| for ([_]Task.Run{ Worker.transport, Worker.fenced, Worker.canonical }, 0..) |worker, index| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        held.instance = if (known) instance else null;
        const job = self.freeze(self.activityRead());
        try self.launchWith(job, worker);
        try awaitReader(held);
        if (!known) self.reader.result.activity_instance = instance;
        held.instance = @splat(2);
        self.presence = .{ .leaving = .returned };
        const went = self.back(true);
        if (index == 2) {
            try std.testing.expectError(error.CanonicalStoreFailure, went.ended);
        } else {
            try std.testing.expect(went == .overview);
        }
    };
}

test "Esc hands an unconfirmed original to the overview while it has room, and releases a rejected one" {
    const key: [36]u8 = "01234567-89ab-4cde-8012-0123456789ab".*;
    const Case = struct { state: Submission.State, room: bool };
    for ([_]Case{
        .{ .state = .unconfirmed, .room = true },
        .{ .state = .unconfirmed, .room = false },
        .{ .state = .rejected, .room = true },
        .{ .state = .rejected, .room = false },
    }) |case| {
        var self: Self = .{ .init = undefined, .store = "unused", .session = "unused", .directory = "unused", .files = undefined, .command = undefined, .presence = .{ .leaving = .returned } };
        self.init.io = std.testing.io;
        self.input.init();
        self.submission = .{ .io = std.testing.io, .store = self.store, .directory = self.directory, .input = &self.input, .environment = .empty, .core = .{ .destination = .{ .existing = self.session }, .intent = .{ .message = self.input.submitText("original A") }, .key = key, .progress = .{ .state = case.state, .publication = .published } } };
        const went = self.back(case.room);
        if (case.state == .rejected) {
            try std.testing.expectEqual(original_state.Recovery.none, went.overview);
            try std.testing.expectEqual(@as(?Submission.View, null), self.submission.facts().view);
        } else if (case.room) {
            try std.testing.expectEqual(original_state.Recovery{ .saved = .{ .original = .{ .kind = .message, .key = key }, .rejected = false } }, went.overview);
        } else {
            try std.testing.expectEqual(Outcome.detached, try went.ended);
        }
    }
}

fn upgradePhase(self: *const Self) session_upgrade.Phase {
    return self.chat.status().phase(self.connectionFacts().upgrading);
}

fn readerState(self: *Self) reader_policy.Reader {
    if (self.reader.thread == null) return .idle;
    if (self.reader.completed()) return .done;
    self.reader.requests().check() catch return .cancelling;
    return .running;
}

fn turnFacts(self: *Self) chat_core.Turn.Facts {
    return .{
        .upgrading = self.connectionFacts().upgrading,
        .prospective = self.prospective != null,
        .reader = self.readerState(),
        .host_held = self.hostHeld(),
        .edit_queued = self.pending.edit() != null,
        .command_queued = !self.pending.admitsCommand(),
        .consent_preparing = self.app_consent.ready() != null,
    };
}

fn upgradeHeld(self: *const Self) bool {
    return self.upgradePhase() != .active;
}

pub fn atRest(self: *const Self) bool {
    return self.busy().atRest();
}

pub fn busy(self: *const Self) session_upgrade.Busy {
    return .{
        .queued = self.inspectionQueued(),
        .inspecting = self.chat.status().inspecting,
        .reading = self.reader.thread != null,
        .sending = self.submission.facts().running,
        .loading_skills = self.skill_task.thread != null,
    };
}

fn quiesceUpgrade(self: *Self) !void {
    std.debug.assert(!self.inspectionQueued());
    const settled = self.settleOldWork();
    self.chat.update(.{ .quiesced = self.session.len != 0 });
    return settled;
}

fn settleOldWork(self: *Self) !void {
    _ = self.submission.send(.quiesce) catch unreachable;
    const end = try self.submission.advance();
    if (end != .absent) {
        try self.presentAdmission(end);
        if (end.failure()) |err| if (err != error.Cancelled) return err;
    }
    if (self.reader.thread != null) {
        if (!self.chat.status().inspecting) self.reader.cancel();
        if (self.reader.completed()) try self.settleReader();
    }
    if (self.chat.status().diagnostic != null and self.reader.thread == null) try self.presentReadDiagnostic();
    if (self.dropSkills()) |err| return err;
}

fn startQueuedEdit(self: *Self) !void {
    self.chat.update(.{ .inspect = .command });
    const edit = self.pending.edit().?;
    const job = self.freeze(.{ .inspection = .{ .edit = .of(edit) } });
    try job.request.holdEdit(edit);
    _ = self.pending.takeEdit();
    try self.launch(job);
}

fn startQueuedCommand(self: *Self) !void {
    if (self.pending.takeCopy()) |message| {
        self.chat.update(.{ .inspect = .{ .copy = .answer } });
        try self.launch(self.freeze(.{ .inspection = .{ .copy_message = message } }));
        return;
    }
    const text = self.pending.takeCommand().?;
    const kind = slash_route.parse(text).inspection;
    try self.leaveFor(kind);
    self.chat.update(.{ .inspect = kind });
    const job = self.freeze(.{ .inspection = switch (kind) {
        .command => .{ .command = .{ .length = text.len, .configure = if (self.panel.saveEffect() == .configure) slash_route.configures(text) else null } },
        .copy => |copy| .{ .copy_answer = copy },
        .requests => .{ .requests = .{ .submission = self.composeFacts().inspection() } },
    } });
    switch (job.request.read.inspection) {
        .command => job.request.holdCommand(text),
        .requests => |*requests| if (self.lender.configure_keys) |keys| {
            requests.configure_count = keys(self.lender.context, self.chatReference(), &job.request.configure_keys);
        },
        .edit, .copy_answer, .copy_message => {},
    }

    self.toPanel(.command_started);

    try self.launch(job);
}

fn update(self: *Self, prefetch: feed_reads.Prefetch) !reader_policy.Progress {
    if (self.interrupted.stopped.load(.acquire)) return error.InteractiveInterrupted;
    var turn: chat_core.Turn = .{};
    while (true) switch (turn.next(&self.chat, self.turnFacts())) {
        .quiesce => self.quiesceUpgrade() catch |err| {
            if (err == error.CanonicalStoreFailure) return err;
            var writer = self.notice.compose();
            try writer.print("Update stopped: {s}. Select Version in Settings to retry.", .{@errorName(err)});
            self.notice.update(.{ .post = Say.attention(writer.buffered()) });
            _ = try self.reportToOverview(.upgrade_failed);
            return .{ .phase = .retry, .changed = true };
        },
        .blocked => self.notice.update(.{ .offer = session_upgrade.refusal(.blocked) }),
        .settle_upgrade => self.settleReader() catch |err| {
            if (err == error.CanonicalStoreFailure) return err;
            var writer = self.notice.compose();
            try writer.print("Couldn't reopen this chat after the update: {s}. Select Version in Settings to retry, or open rui in a new terminal.", .{@errorName(err)});
            self.notice.update(.{ .post = Say.attention(writer.buffered()) });
            _ = try self.reportToOverview(.upgrade_failed);
        },
        .reopen => try self.launch(self.freeze(self.activityRead())),
        .admit => turn.admitted(try self.admit()),
        .resume_reveal => |accepted| return self.resumeReveal(accepted),
        .cancel => self.reader.cancel(),
        .settle => try self.settleReader(),
        .diagnose => try self.presentReadDiagnostic(),
        .done => |progress| return progress,
        .edit => try self.startQueuedEdit(),
        .command => try self.startQueuedCommand(),
        .read => if (try self.nextRead(prefetch)) |next| switch (next) {
            .refresh => |refresh| try self.launch(self.freeze(.{ .images = refresh })),
            .reveal => |key| try self.launch(self.freeze(.{ .reveal = .{ .key = key, .restore = self.restoring_pin != null } })),
            .open => |request| try self.launch(self.freeze(.{ .tool = request.target })),
            .recall => |step_back| try self.launch(self.freeze(.{ .recall = step_back })),
            .feed => |feed| {
                const job = self.freeze(self.scheduledRead(feed.read, feed.page));
                self.launch(job) catch |err| if (feed.read == .hint) self.hint.update(.unavailable) else return err;
            },
        },
    };
}

fn commandArchiveState(self: *const Self) ?protocol.SessionArchiveState {
    if (self.chat.status().opening_owed or self.line.moment() == null) return null;
    return self.line.archive();
}

fn menuSource(self: *Self) slash_menu.Source {
    const draft = self.input.composition();
    const model = if (self.line.moment() != null) self.line.route().model else null;
    const provider = if (self.line.connectionName()) |name| name.* else null;
    const context: slash_commands_shared.Context = .{
        .model = model,
        .effort = if (self.line.moment() != null) self.line.route().effort else null,
        .provider = provider,
        .offered_efforts = if (model != null and slash_commands_shared.needsEfforts(draft.bytes)) self.currentModels().efforts(provider, model.?) else null,
        .archive_state = self.commandArchiveState(),
    };
    if (draft.bytes.len != 0) return .{ .draft = .{ .bytes = draft.bytes, .caret = draft.cursor, .revision = self.input.revision, .context = context, .skills = &self.skills } };
    if (!self.input.draftEmpty()) return .none;
    const rows = self.requestList() orelse return .none;
    return .{ .requests = .{ .revision = self.input.revision, .source = rows.identity(), .list = rows } };
}

fn drawnRow(self: *Self, source: slash_menu.Source) ?slash_menu.Row {
    const drawn = self.menu.drawnPick() orelse return null;
    return self.acceptingRow(source, .{ .pick = drawn });
}

fn acceptingRow(self: *Self, source: slash_menu.Source, how: slash_menu.How) ?slash_menu.Row {
    return slash_menu.Row.resolve(self.menu.accepting(source, how), self.input.editor().rejected);
}

fn requestList(self: *Self) ?slash_commands_shared.List {
    if (self.screen.view != .inspection or self.chat.status().inspection != .requests) return null;
    const lead = if (self.composeFacts().view().recoverable) |key| slash_commands_shared.recoverEntry(&self.recover_line, &key) else null;
    return self.saved_requests.list(lead);
}

fn applyComposition(self: *Self, operation: chat_compose.Operation) !void {
    switch (operation) {
        .nothing => {},
        .withdraw => unreachable,
        .preview_limit => self.notice.update(.{ .post = session_notice.preview_limit }),
        .needs_decision => self.notice.update(.{ .post = if (self.app_consent.asking()) session_notice.decision(self.screen.view == .action) else Say.quiet("Action needs a decision.") }),
        .upgrade => |phase| self.notice.update(.{ .post = session_upgrade.refusal(phase) }),
        .refresh => self.refreshAcceptedMessage(),
        .recover => |key| _ = try self.submission.send(.{ .recover = key }),
        .restore => |loan| {
            try self.input.restoreSubmitted(loan);
            self.sayBusy();
        },
        .submit => |intent| {
            const before = self.chat.view(self.submission.facts(), false).before_send;
            self.submission.begin(intent, before) catch |err| {
                if (intent == .first_message) return self.sayFirstFailure(err);
                if (intent.ticket() != null) {
                    try self.jumpToEnd();
                    self.screen.anchor.follow();
                }
                return err;
            };
            if (intent.ticket() != null) try self.showSentMessage();
        },
    }
}

fn showSentMessage(self: *Self) !void {
    self.chat.update(.message_sent);
    self.toPanel(.message_sent);
    self.restoring_pin = null;
    try self.jumpToEnd();
    self.screen.anchor.follow();
}

fn refreshAcceptedMessage(self: *Self) void {
    self.chat.update(.accepted_message);
    self.notice.update(.{ .post = Say.quiet("Message accepted; refreshing conversation.") });
}

fn presentEvidence(self: *Self, evidence: chat_core.Evidence) void {
    const verdict = evidence.notice orelse return;
    switch (verdict) {
        .taken => self.notice.update(.{ .post = Say.quiet("Message sent earlier in the conversation") }),
        .queued => self.notice.update(.{ .post = Say.quiet("Message accepted and still queued") }),
        .stopped => self.notice.update(.{ .show = .{ .say = Say.attention("Stopped before it ran · send it again to run it"), .now_ms = self.nowMs() } }),
        .unverified => self.notice.update(.{ .post = Say.quiet("Message accepted; could not confirm it yet · enter asks again") }),
        .elsewhere => self.notice.update(.{ .post = Say.quiet("Message accepted on another Store; reopen that Store to settle it") }),
    }
}

fn beginMessage(self: *Self, loan: Input.Ticket) !void {
    try self.applyComposition(self.composeFacts().step(.{ .message = .{
        .loan = loan,
        .first = self.prospective,
        .defaults_revision = if (self.prospective != null) self.preferencesRevision() else null,
    } }));
}

test "prospective composer sends again after first admission outcomes" {
    const wire = @import("testing/fake_host.zig");
    const replies = @import("command_reply.zig");
    const Case = struct {
        const text = "Keep this draft";
        first: enum { accepted, accepted_during_upgrade, rejected, not_captured, uncertain },
        calls: usize = 0,
        original_body: @TypeOf(protocol.contentDigest("")) = undefined,
        const upgraded: @import("upgrade_status.zig").Run = .{ .ended = .{ .how = .{ .upgraded = .{ .version = .{ .schema = 61, .patch = 1 }, .restarted = true } }, .outcome = .compatible } };

        const config: replies.CreationConfiguration = .{
            .connection = @import("provider_route.zig").nameOf(.codex),
            .model = @FieldType(replies.CreationConfiguration, "model").from("gpt-5.5") catch unreachable,
            .workspace = @FieldType(replies.CreationConfiguration, "workspace").from("/workspace") catch unreachable,
            .tools = .{},
            .loaded_tools = .{},
            .reasoning_effort = .low,
            .permission_mode = .ask,
            .compaction_trigger = null,
        };

        pub fn answer(case: *@This(), fd: std.posix.fd_t) !void {
            var request_buffer: [8192]u8 = undefined;
            const request = try wire.readRequest(fd, &request_buffer) orelse return;
            if (!request.is("/v1/message")) return error.UnexpectedRequest;
            case.calls += 1;
            if (case.first == .uncertain) {
                if (case.calls == 1) {
                    case.original_body = protocol.contentDigest(request.body);
                    return;
                }
                try std.testing.expectEqual(case.original_body, protocol.contentDigest(request.body));
            }
            const content: replies.ContentReference = .{ .length = text.len, .digest = protocol.contentDigest(text) };
            const reply: replies.MessageReply = if (case.first == .rejected and case.calls == 1) .{ .rejected = .{
                .replayed = false,
                .code = .model_capability_unavailable,
                .form = .bytes,
                .content = content,
            } } else .{ .accepted = .{
                .replayed = case.first == .uncertain,
                .admission_id = 37,
                .content = .{ .text = content },
                .session = try .from("k7m2qx"),
                .configuration = &config,
            } };
            var body: protocol.ResponseBuffer = .{};
            try body.render(@import("host_reply.zig").renderMessageReply, .{ "", reply });
            wire.respond(fd, "200 OK", "application/json", "", body.slice());
        }

        pub fn run(case: *@This(), _: *@This(), dir: std.Io.Dir, store: []const u8) !void {
            const held = try HeldFrontend.createWithDrafts("", null);
            defer held.destroy();
            const self = &held.self;
            self.store = store;
            self.submission.store = store;
            self.openDraft(.{
                .route = .{ .connection = config.connection, .model = config.model, .effort = config.reasoning_effort },
                .workspace = config.workspace,
                .preferences = .{ .permission_mode = .ask },
            }, null);
            held.screen.feed.at_end = false;
            self.submission.directory = store;
            var blocker: [std.Io.Dir.max_path_bytes]u8 = undefined;
            if (case.first == .not_captured) {
                const name = "not-a-directory";
                (try dir.createFile(std.testing.io, name, .{})).close(std.testing.io);
                self.submission.directory = try std.fmt.bufPrint(&blocker, "{s}/{s}", .{ store, name });
            }
            _ = try held.draw();
            try held.keys(text);
            if (case.first == .accepted) {
                try suspendUntilListing(held);
                try held.keys("\r");
                try std.testing.expect(self.submission.core.intent == null);
                try std.testing.expectEqualStrings(text, self.input.composition().bytes);
                held.upgrade.reobserved();
            }
            try held.keys("\r");
            if (case.first == .accepted_during_upgrade) {
                try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), self, struct {
                    fn done(frontend: *Self) bool {
                        return frontend.submission.task.thread != null and frontend.submission.task.completed();
                    }
                }.done);
                try std.testing.expect(held.upgrade.start());
                try std.testing.expectEqual(.waiting, (try self.update(.allow_margin)).phase);
                held.upgrade.stand(upgraded);
                held.upgrade.reobserved();
                try std.testing.expectEqualStrings("k7m2qx", self.session);
                try std.testing.expectEqual(session_upgrade.Phase.reobserving, self.upgradePhase());
                return;
            }
            const first = self.joinAdmission();
            errdefer std.debug.print("first result: {t}; error: {?s}\n", .{ first, if (first.failure()) |err| @errorName(err) else null });
            switch (case.first) {
                .accepted => try std.testing.expect(first == .accepted),
                .accepted_during_upgrade => unreachable,
                .uncertain => {
                    try std.testing.expect(first == .failed and !first.failed.first_not_sent and self.firstPending());
                    const original = self.submission.facts().view.?.key;
                    try suspendUntilListing(held);
                    try held.keys("\x12");
                    try std.testing.expect(self.submission.task.thread == null);
                    try std.testing.expectEqual(original, self.submission.facts().view.?.key);
                    held.upgrade.reobserved();
                    try held.keys("no new input\r");
                    try std.testing.expect(self.input.draftEmpty());
                    try held.keys("\x12");
                    _ = try self.admit();
                },
                .rejected, .not_captured => {
                    if (case.first == .rejected) try std.testing.expect(first == .rejected) else try std.testing.expect(first == .failed and first.failed.first_not_sent);
                    try std.testing.expectEqualStrings(text, self.input.composition().bytes);
                    self.submission.directory = store;
                    try held.keys("\r");
                },
            }
            if (case.first != .accepted) try std.testing.expect(self.joinAdmission() == .accepted);
            try std.testing.expectEqualStrings("k7m2qx", self.session);
            try std.testing.expect(!self.isDraft() and self.input.draftEmpty());
            try std.testing.expectEqual(session_upgrade.Phase.active, self.upgradePhase());
            try std.testing.expect(self.joinAdmission() == .absent);
        }

        fn suspendUntilListing(held: *HeldFrontend) !void {
            const self = &held.self;
            const creation = self.draftCreation().?;
            try std.testing.expect(held.upgrade.start());
            try std.testing.expectEqual(.waiting, (try self.update(.allow_margin)).phase);
            held.upgrade.stand(upgraded);
            try std.testing.expectEqual(.waiting, (try self.update(.allow_margin)).phase);
            try std.testing.expect(self.reader.thread == null and self.session.len == 0);
            const waiting = self.draftCreation().?;
            try std.testing.expectEqualStrings(creation.route.connection.slice(), waiting.route.connection.slice());
            try std.testing.expectEqualStrings(creation.route.model.slice(), waiting.route.model.slice());
            try std.testing.expectEqual(creation.route.effort, waiting.route.effort);
            try std.testing.expectEqualStrings(creation.workspace.slice(), waiting.workspace.slice());
            try std.testing.expectEqual(creation.preferences, waiting.preferences);
            try std.testing.expectEqual(creation.defaults_revision, waiting.defaults_revision);
        }
    };
    for (std.enums.values(@FieldType(Case, "first"))) |first| {
        errdefer std.debug.print("first admission {t}\n", .{first});
        var case: Case = .{ .first = first };
        try wire.withHost(&case, &case);
    }
}

fn inspectionQueued(self: *const Self) bool {
    return self.pending.edit() != null or !self.pending.admitsCommand();
}

fn commandActive(self: *const Self) bool {
    return self.upgradeHeld() or !self.busy().admits();
}

const ConversationAction = session_keys.Action;
const conversation_keys = tui_keys.session;

fn editorOutcome(self: *Self, outcome: keymap.Outcome(ConversationAction), facts: session_keys.Facts) !void {
    switch (outcome) {
        .action => |action| switch (session_keys.editorAction(action, facts)) {
            .recall => |older| self.input.press(older),
            .perform => |kept| try self.perform(kept),
            .ignore => {},
            .arm_clear => {
                self.clear_arm.arm();
                self.notice.update(.{ .post = Say.quiet("esc again to clear") });
            },
            .clear => self.input.discardDraft(),
        },
        .refused => |why| if (why.told()) {
            self.notice.update(.{ .post = refusedNotice(why) });
        },
        .none, .append, .redraw, .submit => {},
    }
}

fn perform(self: *Self, action: ConversationAction) !void {
    return self.performFor(action, null);
}

fn performFor(self: *Self, action: ConversationAction, original: ?[]const u8) !void {
    switch (session_action.plan(action, self.actionFacts())) {
        .run => {},
        .refused => |said| return self.notice.update(.{ .post = said }),
        .cancel_upgrade => return self.converse(.cancel_upgrade),
        .close_menu => |close| {
            if (!self.menu.closeIfDrawn(self.menuSource())) return self.goBack(close.back);
            if (close.clears) self.input.clearText();
            return;
        },
        .back => |going| return self.goBack(going),
    }
    const screen = self.screen;
    switch (action) {
        .previous, .next => if (self.menu.current(self.menuSource())) |shown| {
            shown.move(action == .next);
        } else try self.scroll(action == .next, 1),
        .scroll_up, .scroll_down => if (self.menu.current(self.menuSource())) |shown| {
            shown.move(action == .scroll_down);
        } else try self.scroll(action == .scroll_down, session_chrome.halfScreen(screen.height)),
        .page_up, .page_down => try self.scroll(action == .page_down, session_chrome.halfScreen(screen.height)),
        .new_chat => try self.newChat(),
        .latest, .close => unreachable,
        .detach => _ = try self.requestLeave(null, .detach, null),
        .recover => try self.applyComposition(self.composeFacts().step(if (original) |key| .{ .recover = key } else .{ .shortcut = self.app_content.drawnRetryOffer() })),
        .stop => try self.converse(.{ .stop = self.chat.status().work.stoppable() }),
        .archive => _ = try self.archive(),
    }
}

fn actionFacts(self: *Self) session_action.Facts {
    return .{
        .upgrade = self.upgradePhase(),
        .upgrade_takes_escape = self.connectionFacts().upgrading.takesEscape(),
        .draft = slash_commands.draftOf(self.input.composition().bytes),
        .settled = self.settledView(),
    };
}

fn goBack(self: *Self, going: session_action.Back) !void {
    self.dropOpenRequest();
    switch (going) {
        .latest => {},
        .history => if (try self.requestLeave(null, .close, null)) return,
    }
    try self.jumpToEnd();
}

fn archive(self: *Self) !overview_view.IntentAdmission {
    return self.converseAdmission(.{ .archive = self.line.archive() });
}

fn converse(self: *Self, input: overview_view.ConversationInput) !void {
    _ = try self.converseAdmission(input);
}

fn converseAdmission(self: *Self, input: overview_view.ConversationInput) !overview_view.IntentAdmission {
    switch (overview_view.admitIntent(input, .{
        .opening = self.chat.status().opening_owed,
        .prospective = self.prospective != null,
        .host_held = self.hostHeld(),
        .upgrade = self.upgradePhase(),
    })) {
        .forward => return self.reportToOverview(input),
        .refused => return .refused,
        .said => |said| {
            self.notice.update(.{ .post = said });
            return .refused;
        },
    }
}

fn shownWork(self: *const Self) protocol.session_work.Kind {
    const now_ms: u64 = @intCast(@max(std.Io.Clock.real.now(self.init.io).toMilliseconds(), 0));
    return self.chat.status().work.shown(now_ms);
}

fn scroll(self: *Self, down: bool, rows: usize) !void {
    self.restoring_pin = null;
    const screen = self.screen;
    if (screen.view == .feed) {
        const has_rows = screen.feed.count != 0;
        const amount: i32 = @intCast(@min(rows, std.math.maxInt(i32)));
        self.app_content.scroll(if (down) amount else -amount);
        self.chat.update(.{ .scrolled = .{ .has_rows = has_rows, .down = down, .state = self.feedState(), .following = screen.anchor.following() } });
    } else {
        self.chat.update(.{ .scrolled = null });
        for (0..rows) |_| screen.browse(down);
    }
}

fn showRecalled(self: *Self) !void {
    const passed = self.job.result.recall_passed;
    switch (self.input.land(self.job.request.read.recall, self.job.result.recalled)) {
        .stale => {},
        .oldest => self.notice.update(.{ .post = Say.quiet(if (passed) "No earlier message the draft can hold." else "No earlier message.") }),
        .emptied => if (passed) {
            self.notice.update(.{ .post = Say.quiet("Passed over a sent message the draft cannot hold.") });
        },
        .show => |found| {
            try self.input.fill(self.init.io, self.files.scratch, found);
            if (passed) self.notice.update(.{ .post = Say.quiet("Passed over a sent message the draft cannot hold.") });
        },
    }
}

fn settledView(self: *const Self) bool {
    const screen = self.screen;
    return screen.view == .feed and screen.anchor.following() and !self.app_consent.asking() and self.chat.status().work.awaited() == null and
        self.app_consent.ready() == null and !self.commandActive();
}

const Asks = chat_core.Asks;

fn pagePlace(self: *const Self) reader_policy.Place {
    return switch (self.screen.view) {
        .feed => .feed,
        .inspection, .details, .action => .elsewhere,
    };
}

fn pageAsked(self: *const Self) reader_policy.Asked {
    return chat_core.Read.location(&self.chat, self.pagePlace(), self.app_consent.asking(), null).asked;
}

fn nextRead(self: *Self, prefetch: feed_reads.Prefetch) !?chat_core.Launch {
    const next = self.input.nextRead(&self.chat, self.feedState(), prefetch);
    if (next) |chosen| if (chosen == .reveal) try self.showLatestPage();
    return next;
}

fn rowRefresh(self: *const Self) ?feed_reads.RowRefresh {
    if (self.screen.view != .feed or self.app_content.selectionHeld()) return null;
    const caps = self.viewCaps();
    return self.screen.feed.nextRowRefresh(caps.measure(), caps.placesImages());
}

fn dropOpenRequest(self: *Self) void {
    self.restoring_pin = null;
    self.chat.update(.dropped);
}

fn landOn(self: *Self, landed: ?feed_window.Key, near: bool) void {
    const key = landed orelse return;
    if (!near) {
        if (self.screen.feed.closedGroupAround(key)) |head| self.toggleGroup(head);
    }
    self.app_content.land(key, !near, self.input.revision);
    if (near) return self.notice.update(.{ .post = Say.quiet("That item has no row in the chat; showing where it was.") });
    const item = self.screen.feed.spotAct(.{ .key = key }) orelse return;
    if (item.open) return;
    switch (item.act) {
        .group => {},
        .tool => |tool| self.toggleTool(tool),
        .message => |target| self.openCollapsed(target),
        .session => {},
    }
}

const FeedResult = union(enum) { stay, overview, compose, error_copy: View.ErrorCopy, peer: [session_id.bytes]u8 };

fn feedKey(self: *Self, key: session_keys.FeedKey) FeedResult {
    const window = &self.screen.feed;
    const current = if (self.app_content.selectedSpot()) |at| if (window.indexOf(at.key) != null) at else null else null;
    switch (key) {
        .previous, .next => {
            const step: feed_window.Window.ItemStep = if (current == null) .newest else if (key == .previous) .previous else .next;
            self.app_content.select(window.spot(current, step) orelse return .stay);
        },
        .toggle, .open, .close => {
            const unbound: FeedResult = switch (key) {
                .close => .overview,
                .open => .compose,
                else => .stay,
            };
            const at = current orelse return unbound;
            if (key == .toggle) if (self.app_content.focusedError()) |copy| return .{ .error_copy = copy };
            if (at.copy) return unbound;
            if (at.part) |side| if (window.partLine(at.key, side) != null) {
                const open = window.expansions().shown(at.key).parts.of(side);
                if ((key == .open and open) or (key == .close and !open)) return .stay;
                self.togglePart(at.key, side);
                return .stay;
            };
            const item = window.spotAct(at) orelse return unbound;
            if (item.act == .session) return if (key == .close) unbound else .{ .peer = item.act.session };
            if ((key == .open and item.open) or (key == .close and !item.open)) return .stay;
            switch (item.act) {
                .group => |group| self.toggleGroup(group),
                .tool => |tool| self.toggleTool(tool),
                .message => |target| self.openCollapsed(target),
                .session => unreachable,
            }
        },
    }
    return .stay;
}

fn foldOpen(self: *Self, hit: feed_window.FoldHit) void {
    switch (hit) {
        .step => |key| self.toggleTool(key),
        .group => |key| self.toggleGroup(key),
    }
}

fn toggleGroup(self: *Self, key: feed_window.Key) void {
    const window = &self.screen.feed;
    switch (window.stepsAt(key)) {
        .collapsed => |range| {
            self.chat.update(.{ .open = .{ .target = .{ .group = range }, .asked = self.pageAsked() } });
            return;
        },
        .member => |range| {
            window.collapse(range, &self.screen.anchor) catch {
                self.notice.update(.{ .post = Say.attention("Could not close this group.") });
                return;
            };
            self.chat.update(.expanded);
            self.observeFeed();
            return;
        },
        .single, .ordinary => {},
    }
    window.toggleGroup(key) catch {
        self.notice.update(.{ .post = Say.attention("Not enough memory to open this group.") });
        return;
    };
}

fn toggleTool(self: *Self, key: feed_window.Key) void {
    self.toggleRow(key, null, "Opening tool output…");
}

fn toggleRow(self: *Self, key: feed_window.Key, part: ?tool_fold.Side, opening: []const u8) void {
    const shown = self.screen.feed.toggle(key, part);
    self.chat.update(.{ .open = .{ .target = .{ .tool = .{ .key = key, .open = shown.open, .parts = shown.parts } }, .asked = self.pageAsked() } });
    if (if (part) |side| shown.parts.of(side) else shown.open) self.notice.update(.{ .post = Say.quiet(opening) });
}

fn togglePart(self: *Self, key: feed_window.Key, side: tool_fold.Side) void {
    self.toggleRow(key, side, switch (side) {
        .input => "Opening tool input…",
        .output => "Opening tool output…",
    });
}

fn openCollapsed(self: *Self, target: View.Collapsed) void {
    const key = feed_window.Key.init(target.position, target.ordinal);
    if (target.part) |side| return self.togglePart(key, side);
    self.toggleRow(key, null, "Opening message…");
}

fn scanCursor(self: *const Self) protocol_reply.ActivityCursor {
    const at = chat_core.Read.scan(&self.chat).cursor;
    return .{ .position = at.position, .ordinal = at.ordinal, .end = at.end };
}

fn feedState(self: *Self) FeedPolicy.State {
    return self.feedStateAt(self.awakeNs());
}

fn awakeNs(self: *const Self) @FieldType(FeedPolicy.State, "now_ns") {
    return std.Io.Clock.awake.now(self.init.io).nanoseconds;
}

fn feedStateAt(self: *Self, now_ns: @FieldType(FeedPolicy.State, "now_ns")) FeedPolicy.State {
    return self.chat.feedState(self.readDemand(), now_ns, self.connectionFacts().pacing);
}

fn readDemand(self: *const Self) chat_core.Demand {
    const screen = self.screen;
    const entries = screen.feed.anchored(&screen.anchor, screen.textLayout(), self.app_content.presentation());
    return .{
        .tools_shown = self.tools.shown(),
        .hint_owed = self.hint.owed(),
        .line_known = self.line.moment() != null,
        .labelled = self.line.labelled(),
        .first_message = self.line.firstMessage() != null,
        .choice_open = self.app_consent.asking(),
        .submission = self.submission.facts().view != null,
        .viewport = .{
            .geometry_ready = self.app_content.size.width != 0 and self.app_content.size.height != 0,
            .need = screen.anchor.need(entries, screen.height, screen.feed.edges()),
            .at_end = screen.feed.at_end,
            .low = screen.feed.low,
            .high = screen.feed.high,
            .high_continues = screen.feed.highContinues(),
            .low_continued = screen.feed.lowContinued(),
            .selection_held = self.app_content.selectionHeld(),
            .refresh = self.rowRefresh(),
        },
    };
}

fn showLatestPage(self: *Self) !void {
    _ = try self.screen.show(if (self.app_consent.asking()) .{ .action = .{ .io = self.init.io, .file = self.files.action } } else .feed);
}

fn jumpToEnd(self: *Self) !void {
    self.cancelReadingPosition();
    try self.showLatestPage();
    if (self.prospective != null) return;
    switch (self.chat.jumpToEnd(self.screen.feed.at_end)) {
        .follow => self.screen.anchor.follow(),
        .keep_frame => {},
    }
}

fn observeFeed(self: *Self) void {
    self.observeFeedAt(self.awakeNs());
}

fn observeFeedAt(self: *Self, now_ns: @FieldType(FeedPolicy.State, "now_ns")) void {
    self.chat.update(.{ .measured = .{ .state = self.feedStateAt(now_ns), .following = self.screen.anchor.following() } });
}

fn runLine(self: *Self, ctx: *vxfw.EventContext) !void {
    const text = self.input.composition().bytes;
    const line = switch (slash_route.lineRun(text, info_save.saving(self.panel.saveEffect()), self.upgradePhase())) {
        .awaiting_save => |said| return self.notice.update(.{ .post = said }),
        .run => |run| run,
    };
    if (line.configure) |configure| {
        var bytes: [1024]u8 = undefined;
        if (try self.reserveConfigure(configure_outcome.Intent.words(&bytes, "", text), configure == .remember_effort) != .admitted) {
            self.notice.update(.{ .post = Say.attention("Configure not admitted; use /requests or exit for details.") });
            return;
        }
        self.toPanel(.{ .save = .{ .started = .edit } });
    }
    defer if (line.clears) self.input.clearText();
    self.slashCommand(ctx, text) catch |err| {
        if (line.configureEnds(false)) try self.finishConfigure(.{});
        return err;
    };
    if (line.configureEnds(!self.pending.admitsCommand())) try self.finishConfigure(.{});
}

fn takeRow(self: *Self, ctx: *vxfw.EventContext, shown: *const slash_commands_shared.Shown) !void {
    const draft = self.input.composition();
    const refused = switch (skill_completion.enter(draft.bytes, draft.cursor, shown)) {
        .run => |change| {
            if (!self.pending.admitsCommand()) return self.sayBusy();
            switch (self.input.replace(.{ .start = change.start, .end = change.end, .text = change.text })) {
                .refused => |why| self.notice.update(.{ .post = refusedNotice(why) }),
                else => try self.runLine(ctx),
            }
            return;
        },
        .edit => |change| self.input.replace(.{ .start = change.start, .end = change.end, .text = change.text }),
    };
    switch (refused) {
        .refused => |why| self.notice.update(.{ .post = refusedNotice(why) }),
        else => {},
    }
}

fn refusedNotice(why: keymap.Refusal) Say {
    return .attention(switch (why) {
        .invalid, .edit_rejected => "Input rejected; nothing sent. Enter plain text or paste again.",
        .unbound => unreachable,
        .overflow => "input too long; nothing sent. Draft cleared. Enter a shorter message.",
        .paste_overflow => "Paste too long; draft unchanged.",
    });
}

fn admit(self: *Self) !bool {
    if (self.composeFacts().waiting()) _ = try self.submission.send(.withdraw_recovery);
    const admission = try self.submission.advance();
    try self.presentAdmission(admission);
    if (admission.failure()) |err| if (err == error.CanonicalStoreFailure) return err;
    return std.meta.activeTag(admission) != .absent;
}

fn joinAdmission(self: *Self) AdmissionEnd {
    const end = self.submission.join();
    const applying = if (end == .absent) 0 else timing.begin();
    defer timing.end(applying, .task_apply, 0);
    self.presentAdmission(end) catch |err| return .{ .failed = .{ .err = err } };
    return end;
}

fn presentAdmission(self: *Self, end: AdmissionEnd) !void {
    if (end == .absent) return;
    const result = chat_compose.ended(end, self.upgradePhase());
    self.failures.release();
    if (result.attach) |created| try self.attachCreated(created);
    if (result.discard) _ = try self.submission.send(.discard);
    if (result.refresh) self.chat.update(.poll_now);
    switch (result.show) {
        .nothing, .cleared => {},
        .decision_confirmed => self.notice.update(.{ .post = Say.quiet("  • Decision confirmed.") }),
        .first_rejected => {
            var writer = self.notice.compose();
            try writer.print("Input rejected: {s} · request {s}", .{ end.rejected.code.slice(), &end.rejected.first_key.? });
            self.notice.update(.{ .post = Say.attention(writer.buffered()) });
        },
        .retry_gone => self.notice.update(.{ .post = .quiet("Retry no longer available; refreshing chat.") }),
        .rejection => |why| {
            var writer = self.failures.compose();
            try session_notice.writeRejection(&writer, switch (why) {
                .unserved => .{ .unserved = if (self.line.connectionName()) |name| name.* else null },
                .code => .{ .code = .{ .kind = end.rejected.kind, .code = end.rejected.code.slice() } },
            });
            self.holdFailure(.{ .refused = writer.buffered() });
        },
        .first_failure => self.sayFirstFailure(end.failed.err),
        .too_large => {
            var writer = self.failures.compose();
            try writer.writeAll("! ");
            try self.submission.environment.describeTooLarge(&writer);
            try writer.writeAll(too_large_advice);
            self.holdFailure(.{ .too_large = writer.buffered() });
        },
    }
    try self.applyComposition(result.follow);
}

fn preferencesRevision(self: *Self) ?u64 {
    const revision = self.app_hooks.defaults_revision orelse return null;
    return revision(self.app_hooks.context) catch null;
}

fn attachCreated(self: *Self, created: Created) !void {
    std.debug.assert(self.prospective != null and self.session.len == 0 and self.reader.thread == null);
    const skills_error = self.dropSkills();
    self.session = self.submission.facts().reference;
    self.prospective = null;
    self.chat.update(.created);
    self.line.update(.{ .created = created.route });
    if (self.app_hooks.created) |attach_session| try attach_session(self.app_hooks.context, created);
    if (skills_error) |err| return err;
}

fn sayFirstFailure(self: *Self, err: anyerror) void {
    var writer = self.notice.compose();
    writer.print("Message could not be saved: {s}", .{@errorName(err)}) catch unreachable;
    self.notice.update(.{ .post = Say.attention(writer.buffered()) });
}

fn holdFailure(self: *Self, failure: @import("held_failure.zig").Failure) void {
    const held = self.submission.facts().view orelse return;
    self.failures.hold(held.key, held.state, failure);
}

fn heldFailure(self: *const Self) ?@TypeOf(self.failures).Kept {
    const held = self.submission.facts().view orelse return null;
    return self.failures.current(held.key, held.state);
}

fn watch(self: *const Self, end: ReadEnd) chat_core.Watch {
    const request = &self.job.request;
    return .{
        .page = self.job.result.page,
        .instance = self.connectionFacts().instance,
        .reply_instance = self.reader.result.activity_instance,
        .same_layout = end != .complete or request.width_method == self.screen.vx.caps.unicode,
        .same_message = end != .complete or std.meta.eql(request.local_message_key, self.watchedMessageKey()),
    };
}

fn settleReader(self: *Self) !void {
    const report = self.drainReader() orelse return;
    const request = &self.job.request;
    const applying = timing.begin();
    defer timing.end(applying, .task_apply, 0);
    const settlement = self.read.complete(&self.chat, .{
        .report = report,
        .host_linked = self.app_hooks.host != null,
        .save = self.panel.saveEffect(),
        .configure_job = self.configureJob(),
        .copied = self.job.result.copied == .clipboard,
        .status_read = request.read.activityOrIdle().reads_status,
        .inspection = self.readInspection(),
        .quiescing = self.upgradePhase() == .quiescing,
        .inspection_queued = self.inspectionQueued(),
        .watch = self.watch(report.end),
        .presentation = .{
            .asked = self.pageAsked(),
            .restoring = self.restoring_pin != null,
            .landed = self.job.result.landed != null,
        },
        .application = self.applicationFacts(),
    }) orelse return;
    const plan = settlement.plan;
    const end = plan.end;
    self.screen.feed.settleRefreshFailure(request.read.rowRefresh(), end == .failed);
    if (settlement.answer) |ticket| {
        _ = try self.reportToOverview(.{ .chat_read = .{ .ticket = ticket, .read = end == .complete } });
    }
    if (plan.lose_host) _ = self.hostFailure();
    if (plan.abandon_recall) self.input.abandonStep();
    switch (plan.panel) {
        .none => {},
        .configure => try self.finishConfigure(self.job.result.configure),
        .copied => |ok| self.toPanel(.{ .save = .{ .worker_done = .{ .kind = .copy, .ok = ok } } }),
    }
    try self.settleConfigureObservations(end);
    if (plan.capture_failed) self.app_info.capture(.failed);
    if (plan.failure) |err| return err;
    switch (plan.then) {
        .lost, .reveal => switch (settlement.reveal) {
            .none, .retry => {},
            .discard_pin => self.cancelReadingPosition(),
            .unavailable => self.notice.update(.{ .post = Say.attention("Activity target unavailable.") }),
            .install => |accepted| _ = try self.resumeReveal(accepted),
        },
        .show => |show| {
            switch (show) {
                .none => {},
                .tool => if (settlement.opened) |shown| switch (shown.target) {
                    .tool => |one| try self.showTool(one.key, one.open, one.parts),
                    .group => |range| try self.showMembers(range),
                },
                .recalled => try self.showRecalled(),
                .staged => try self.showStaged(),
                .images => try self.showRefreshedRows(request.read.images),
                .copy => try self.showCopy(if (plan.panel == .copied) .panel_copy else .other),
                .page => try self.showInspection(),
            }
            if (settlement.acknowledge) |ticket| self.chat.update(.{ .presented = ticket });
            try self.presentRead(end, settlement.applied);
        },
    }
}

fn failReveal(self: *Self, accepted: Asks.Acceptance) void {
    if (self.restoring_pin != null) return self.cancelReadingPosition();
    self.chat.update(.{ .installation_failed = accepted });
    self.notice.update(.{ .post = Say.attention("Activity target unavailable.") });
}

fn resumeReveal(self: *Self, accepted: Asks.Acceptance) !reader_policy.Progress {
    if (!self.app_hooks.root.canInstall()) return .{ .phase = .waiting, .changed = false };
    try self.installReveal(accepted);
    return .{ .phase = .active, .changed = true };
}

fn installReveal(self: *Self, accepted: Asks.Acceptance) !void {
    const request = &self.job.request;
    const asked = request.read.reveal.key;
    const landed = self.job.result.landed.?;
    const near = self.job.result.near;
    switch (chat_core.Reveal.installation(.{
        .accepted = accepted,
        .read = self.read,
        .watch = self.watch(.complete),
        .asked = asked,
        .shown = self.pageAsked(),
        .restoring = self.restoring_pin != null,
        .target = landed,
        .near = near,
    }, &self.chat)) {
        .install => {},
        .retry => return,
        .discard_pin => return self.cancelReadingPosition(),
        .unavailable => return self.failReveal(accepted),
    }
    self.showStaged() catch |err| switch (err) {
        error.ActivityTargetMissing => return self.failReveal(accepted),
        else => return err,
    };
    const key = if (near) self.screen.anchor.anchor.at.key else landed;
    if (self.screen.feed.indexOf(key) == null) return self.failReveal(accepted);
    if (self.installReadingPosition()) return;
    self.landOn(key, near);
    self.chat.update(.{ .installed = accepted });
}

fn readUnavailable(self: *const Self) reader_policy.Unavailable {
    const request = &self.job.request;
    if (request.read == .images and request.read.images.reason == .width) return .{ .say = Say.attention("Could not refresh message text.") };
    return reader_policy.unavailable(request.read.purpose().phase(), self.readInspection());
}

fn readInspection(self: *const Self) reader_policy.Inspection {
    return switch (self.chat.status().inspection) {
        .copy => .copy,
        .command => .command,

        .requests => .other,
    };
}

pub fn queuedRow(self: *const Self) ?chat_core.Queued {
    return self.chat.view(self.submission.facts(), false).queued;
}

fn showStaged(self: *Self) !void {
    defer self.observeFeed();
    const page = self.job.result.page orelse return;
    const read = self.job.request.read.purpose().pageRead() orelse return;
    const window = &self.screen.feed;
    const result = &self.job.result;
    const rows = result.shownRows();
    const placement = try chat_core.Page.place(.{
        .source = self.read,
        .asked = page,
        .reveal = self.job.revealed(),
        .window = .{ .low = window.low, .high = window.high, .high_continues = window.highContinues() },
        .low = result.low,
        .high = result.high,
        .at_start = result.at_start,
        .at_end = result.at_end,
        .new_rows = result.new_rows,
        .following = self.screen.anchor.following(),
    }, &self.chat, rows);
    switch (placement) {
        .skip => return,
        .unavailable => return self.notice.update(.{ .post = reader_policy.unavailable(.fill, .other).say }),
        .count_only, .stage => {},
    }
    if (window.beginScan(if (placement == .stage and placement.stage.order.start == .opening) .opening else read)) {
        for (rows) |*row| window.observeTail(row.steps.closed(row.key, row.at), placement == .count_only);
    }
    if (placement == .count_only) return;
    const stage = placement.stage.order;
    const keep_open = if (self.restoring_pin != null) null else stage.revealed() orelse window.openGroupAt(self.screen.anchor.anchor);
    switch (stage.start) {
        .append => {},
        .reveal => |reveal| {
            window.beginReveal();
            self.screen.anchor = .{};
            self.screen.anchor.apply(.{ .pin = .{ .key = reveal.key } });
        },
        .opening => {
            window.trim(window.count, 0);
            self.screen.anchor.follow();
        },
    }
    const document = try self.init.gpa.create(viewport.Document);
    defer self.init.gpa.destroy(document);
    var complete = true;
    var inserted: usize = 0;
    for (0..rows.len) |step| {
        const at_step = stage.row(step, rows.len);
        const row = &rows[at_step.index];
        var targets: [16]feed_window.MessageTarget = undefined;
        const entry = try self.stagedEntry(row, document, &targets);
        switch (try window.extendGroup(entry, at_step.prepend, &self.screen.anchor)) {
            .joined => {},
            .expand => {
                complete = false;
                self.chat.update(.{ .interrupted = .{ .source = self.read, .page = page, .reason = .expand } });
                break;
            },
            .separate => if (!self.insertFeed(entry, at_step.prepend)) {
                complete = false;
                self.chat.update(.{ .interrupted = .{ .source = self.read, .page = page, .reason = if (inserted == 0) .empty else .full } });
                break;
            },
        }
        self.rowInstalled(row);
        if (keep_open) |key| {
            window.openGroupContaining(key) catch {
                self.notice.update(.{ .post = Say.attention("Activity row could not be opened.") });
            };
        }
        self.presentEvidence(self.submission.receive(&self.chat, self.read, .{ .item = .{
            .step = step,
            .excluded = row.excluded_key,
            .applied = if (entry.text.bytes.len != 0) entry.message_key else null,
            .terminal = if (row.queue_terminal) row.key else null,
        } }));
        inserted += 1;
    }
    const settled: feed_window.Window.Settled = .{
        .complete = complete,
        .low = result.low,
        .high = placement.stage.high,
        .at_start = result.at_start,
        .at_end = placement.stage.at_end,
    };
    switch (stage.start) {
        .reveal => |reveal| window.settleReveal(settled, reveal.first_page),
        else => window.settle(if (stage.backward) .backward else .forward, stage.start == .opening, settled),
    }
    if (keep_open) |key| {
        window.openGroupContaining(key) catch {
            self.notice.update(.{ .post = Say.attention("Activity row could not be opened.") });
        };
    }
    if (stage.start == .opening) _ = self.installReadingPosition();
    if (stage.backward) {
        self.screen.anchor.prepend(window.anchored(&self.screen.anchor, self.screen.textLayout(), self.app_content.presentation()), self.screen.height, window.edges());
    } else {
        self.screen.anchor.append(window.anchored(&self.screen.anchor, self.screen.textLayout(), self.app_content.presentation()), self.screen.height, window.edges());
    }
    if (inserted != 0) self.retainFeedViewport();
}

fn retainFeedViewport(self: *Self) void {
    if (self.screen.view == .feed and self.app_content.size.width != 0 and !self.app_content.selectionHeld()) {
        self.screen.feed.retainViewport(&self.screen.anchor, self.screen.height, self.screen.textLayout(), self.app_content.presentation());
    }
}

fn rowInstalled(self: *Self, row: *const reads.RenderedRow) void {
    self.showImageFailure(row);
    if (self.app_hooks.diagrams) |diagrams| diagrams.install(&self.screen.feed, row.key);
}

fn showImageFailure(self: *Self, row: *const reads.RenderedRow) void {
    const failure = row.images.failure orelse return;
    const say = Say.attention(switch (failure) {
        .list => "Could not load the image list.",
        .content => "Could not load an image.",
    });
    self.notice.update(.{ .show = .{ .say = say, .now_ms = self.nowMs() } });
}

fn readStaged(self: *Self, at: u64, bytes: []u8) !void {
    if (try self.files.inspection.readPositionalAll(self.init.io, bytes, at) != bytes.len) return error.TruncatedDisplayScratch;
}

fn stagedRow(self: *Self, row: *const reads.RenderedRow, document: *viewport.Document) !feed_window.Text {
    document.* = .{ .quotes = true, .width_method = self.screen.vx.caps.unicode };
    var buffer: [@max(4096, @import("feed_pieces.zig").max_head_bytes)]u8 = undefined;
    const body = row.length - row.head_bytes;
    var copied: u64 = 0;
    while (copied < body) {
        const part = buffer[0..@min(buffer.len, body - copied)];
        try self.readStaged(row.offset + copied, part);
        try document.append(part);
        copied += part.len;
    }
    if (row.pieces > 1) {
        const head = buffer[0..row.head_bytes];
        try self.readStaged(row.offset + body, head);
        return .finishPiece(document, head);
    }
    try document.prepare();
    return .fromDocument(document);
}

fn expansionAnchor(self: *Self) feed_window.Feed {
    var anchor = self.screen.anchor;
    if (!anchor.following()) return anchor;
    const window = &self.screen.feed;
    const shown = window.anchored(&anchor, self.screen.textLayout(), self.app_content.presentation());
    const at = anchor.visible(shown, self.screen.height, window.edges());
    if (at.first < shown.len) anchor.apply(.{ .pin = .{ .key = shown[at.first].key, .line = at.line, .row = at.row } });
    return anchor;
}

fn adoptExpansionAnchor(self: *Self, proposed: feed_window.Feed, fallback: feed_window.Key) void {
    self.screen.anchor = proposed;
    if (proposed.anchor == .at and self.screen.feed.indexOf(proposed.anchor.at.key) == null) self.screen.anchor.apply(.{ .pin = .{ .key = fallback } });
}

fn stagedEntry(self: *Self, row: *const reads.RenderedRow, document: *viewport.Document, targets: *[16]feed_window.MessageTarget) !feed_window.Entry {
    if (row.steps == .collapsed) return .summary(row.steps.collapsed);
    const text = try self.stagedRow(row, document);
    const messages = feed_window.markTargets(document, row.collapsed_targets[0..row.collapsed_count], targets);
    return .{ .key = row.key, .text = text, .tight = row.tight, .messages = messages, .message_key = row.message_key, .has_source = row.has_source, .ended_turn = row.ended_turn, .error_copy = row.error_copy, .at = row.at, .joins_group = row.joins_group, .steps = row.steps, .images = row.residentImages(), .pieces = row.pieces };
}

fn stagedEntries(self: *Self, temporary: std.mem.Allocator, rows: []const reads.RenderedRow) ![]feed_window.Entry {
    const document = try temporary.create(viewport.Document);
    const entries = try temporary.alloc(feed_window.Entry, rows.len);
    for (rows, entries, 0..) |*row, *entry, i| {
        entry.* = try self.stagedEntry(row, document, try temporary.create([16]feed_window.MessageTarget));
        if (i + 1 < rows.len) {
            entry.text.bytes = try temporary.dupe(u8, entry.text.bytes);
            entry.text.styles = try temporary.dupe(viewport.RetainedStyle, entry.text.styles);
        }
    }
    return entries;
}

fn showMembers(self: *Self, range: feed_window.StepRange) !void {
    if (self.app_content.selectionHeld()) return;
    var arena = std.heap.ArenaAllocator.init(self.init.gpa);
    defer arena.deinit();
    const rows = self.job.result.shownRows();
    const entries = try self.stagedEntries(arena.allocator(), rows);
    const anchor = self.expansionAnchor();
    const taken = self.screen.feed.showMembers(range, entries) orelse return;
    self.adoptExpansionAnchor(anchor, entries[0].key);
    for (rows[0..taken]) |*row| self.rowInstalled(row);
    self.chat.update(.expanded);
    self.retainFeedViewport();
    self.observeFeed();
}

fn showRefreshedRows(self: *Self, refresh: feed_window.Window.RowRefresh) !void {
    if (self.app_content.selectionHeld() or (refresh.reason == .images and !self.viewCaps().placesImages())) return;
    const window = &self.screen.feed;
    var index = window.rowRefreshIndex(refresh) orelse return;
    const rows = self.job.result.shownRows();
    if (!refresh.accepts(rows)) return window.stopRowRefresh(index, refresh, .failed);
    if (refresh.reason == .images and rows[0].images.count == 0) {
        window.stopRowRefresh(index, refresh, .failed);
        return self.showImageFailure(&rows[0]);
    }
    var arena = std.heap.ArenaAllocator.init(self.init.gpa);
    defer arena.deinit();
    const temporary = arena.allocator();
    const entries = try self.stagedEntries(temporary, rows);
    while (true) {
        window.refreshRows(index, refresh, entries, &self.screen.anchor, self.screen.textLayout(), self.app_content.presentation()) catch {
            if (!self.makeFeedRoom(&self.screen.anchor, .{ .replace = refresh.key.item() })) return window.stopRowRefresh(index, refresh, .full);
            index = window.indexOf(refresh.key).?;
            continue;
        };
        break;
    }
    self.rowInstalled(&rows[0]);
}

fn showTool(self: *Self, key: feed_window.Key, open: bool, parts: tool_fold.Parts) !void {
    const window = &self.screen.feed;
    const document = try self.init.gpa.create(viewport.Document);
    defer self.init.gpa.destroy(document);
    const row = &self.job.result.shownRows()[0];
    var targets: [16]feed_window.MessageTarget = undefined;
    const entry = try self.stagedEntry(row, document, &targets);
    var anchor = if (entry.pieces > 1) self.expansionAnchor() else self.screen.anchor;
    const index = while (true) {
        const installed = window.showTool(key, open, parts, entry.text, entry.images, entry.messages, entry.pieces) catch |err| switch (err) {
            error.OutOfMemory => return self.notice.update(.{ .post = Say.attention("Not enough memory to open this row.") }),
            error.WindowFull => {
                if (!self.makeFeedRoom(&anchor, .{ .replace = key })) return;
                continue;
            },
        };
        break installed orelse return;
    };
    anchor.replace(window.anchored(&anchor, self.screen.textLayout(), self.app_content.presentation())[index]);
    self.adoptExpansionAnchor(anchor, key);
    self.rowInstalled(row);
}

fn makeFeedRoom(self: *Self, anchor: *feed_window.Feed, need: feed_window.Window.Room) bool {
    if (self.screen.feed.makeRoom(need, anchor, self.screen.height, self.screen.textLayout(), self.app_content.presentation())) return true;
    if (need == .replace) self.notice.update(.{ .show = .{ .say = Say.attention("This row does not fit this view; scroll and try again."), .now_ms = self.nowMs() } });
    return false;
}

fn insertFeed(self: *Self, entry: feed_window.Entry, backward: bool) bool {
    const window = &self.screen.feed;
    while (true) {
        const inserted = if (backward) window.prepend(&.{entry}) else window.append(&.{entry});
        if (inserted) |_| return true else |_| {}
        if (!self.makeFeedRoom(&self.screen.anchor, if (backward) .prepend else .append)) return false;
    }
}

test "upgrade reading position round trips a wrapped pin, rejects another chat and follows by default" {
    const held = try HeldFrontend.createWithDrafts("k7m2qx", null);
    defer held.destroy();
    const self = &held.self;
    try seedFeed(held.screen, "first\n" ++ @as([240]u8, @splat('x')) ++ "\n");
    try seedFeed(held.screen, "newer\n");
    _ = try held.draw();
    try std.testing.expect(self.readingPosition() == null);
    const pin: feed_window.Feed.Pin = .{ .key = .{ .position = 1 }, .line = 1, .row = 1 };
    held.screen.anchor.apply(.{ .pin = pin });
    const bytes = try std.json.Stringify.valueAlloc(std.testing.allocator, self.readingPosition().?, .{});
    defer std.testing.allocator.free(bytes);
    const parsed = try std.json.parseFromSlice(ReadingPosition, std.testing.allocator, bytes, .{});
    defer parsed.deinit();
    held.screen.anchor.follow();
    self.restoreReadingPosition(.{ .session = "abcdef".*, .pin = pin });
    self.restoreReadingPosition(.{ .session = parsed.value.session, .pin = .{ .key = .{ .position = 0 } } });
    try std.testing.expect(self.chat.asks.reveal == .none);
    self.restoreReadingPosition(parsed.value);
    try std.testing.expect(self.installReadingPosition());
    try std.testing.expectEqualDeep(pin, held.screen.anchor.anchor.at);
    try std.testing.expect(self.chat.asks.reveal == .none);
}

test "upgrade reading position handles an older page, missing target and input during lookup" {
    const Worker = struct {
        fn complete(_: *anyopaque, _: *Task) !void {}
    };
    const Case = enum { found, missing, scroll, width };
    for (std.enums.values(Case)) |case| {
        const held = try HeldFrontend.createWithDrafts("k7m2qx", null);
        defer held.destroy();
        const self = &held.self;
        try seedFeed(held.screen, "new tail\n");
        const file = try held.tmp.dir.createFile(std.testing.io, "target", .{ .read = true });
        defer file.close(std.testing.io);
        self.files.inspection = file;
        const text = "first\nsecond\n";
        try file.writePositionalAll(std.testing.io, text, 0);
        const key: feed_window.Key = .{ .position = 9, .ordinal = 2 };
        self.restoreReadingPosition(.{ .session = "k7m2qx".*, .pin = .{ .key = key, .line = 1 } });
        const target = (try self.nextRead(.allow_margin)).?.reveal;
        self.job = .{ .request = .{ .read = .{ .reveal = .{ .key = target } } }, .result = .{ .page = forward_page } };
        self.job.result.rows[0] = .{ .key = key, .offset = 0, .length = text.len, .tight = false };
        self.job.result.row_count = 1;
        self.job.result.low = key;
        self.job.result.high = key;
        if (case != .missing) self.job.result.landed = key;
        try self.launchWith(&self.job, Worker.complete);
        if (case == .scroll) try self.scroll(true, 1);
        if (case == .width) {
            held.caps.width = .unicode;
            _ = try held.draw();
            try self.settleReader();
            try std.testing.expectEqual(key, self.restoring_pin.?.key);
            try std.testing.expectEqual(key, (try self.nextRead(.allow_margin)).?.reveal);
            self.job.request.width_method = .unicode;
            try self.launchWith(&self.job, Worker.complete);
        }
        try self.settleReader();
        try std.testing.expectEqual(Landing.ready, landing(self, null));
        try std.testing.expect(self.restoring_pin == null);
        try std.testing.expect(self.app_content.selectedSpot() == null);
        if (case == .found or case == .width) {
            try std.testing.expectEqualDeep(feed_window.Feed.Pin{ .key = key, .line = 1 }, held.screen.anchor.anchor.at);
        } else try std.testing.expect(held.screen.feed.indexOf(.{ .position = 1 }) != null);
    }
}

test "Activity reveal publishes only installed targets and discards superseded replies before adoption" {
    const Worker = struct {
        fn complete(_: *anyopaque, _: *Task) !void {}
        fn busy(_: *anyopaque, task: *Task) !void {
            var failure: protocol_reply.ReadFailure = .{ .status = 503, .diagnostic = .{ .type = .{}, .code = .{} } };
            try failure.diagnostic.type.set("busy");
            try failure.diagnostic.code.set("host_busy");
            return task.requests().failRead(failure);
        }
        fn fatal(_: *anyopaque, _: *Task) !void {
            return error.CanonicalStoreFailure;
        }
    };
    const Case = enum { busy, missing, successor, predecessor, stale_success, stale_failure, stale_fatal, paste, cancel };
    const key: feed_window.Key = .{ .position = 9, .ordinal = 2 };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("case: {s}\n", .{@tagName(case)});
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        try seedFeed(held.screen, "tail\n");
        const file = try held.tmp.dir.createFile(std.testing.io, "target", .{ .read = true });
        defer file.close(std.testing.io);
        self.files.inspection = file;
        try file.writePositionalAll(std.testing.io, "target\n", 0);
        self.revealActivity(key);
        const target = (try self.nextRead(.allow_margin)).?.reveal;
        const row: feed_window.Key = switch (case) {
            .predecessor => .{ .position = 8 },
            .successor => .{ .position = 10 },
            else => key,
        };
        self.job = .{ .request = .{ .read = .{ .reveal = .{ .key = target } } }, .result = .{ .page = forward_page } };
        self.job.result.rows[0] = .{ .key = row, .offset = 0, .length = 7, .tight = false };
        self.job.result.row_count = if (case == .missing) 0 else 1;
        self.job.result.low = row;
        self.job.result.high = row;
        self.job.result.landed = row;
        self.job.result.near = case == .predecessor or case == .successor;
        try self.launchWith(&self.job, switch (case) {
            .busy, .stale_failure => Worker.busy,
            .stale_fatal => Worker.fatal,
            else => Worker.complete,
        });
        const replacement: feed_window.Key = .{ .position = 22 };
        switch (case) {
            .stale_success, .stale_failure, .stale_fatal => self.revealActivity(replacement),
            .paste, .cancel => _ = held.root.input.framePaste(.reject),
            else => {},
        }
        if (case == .stale_fatal) {
            try std.testing.expectError(error.CanonicalStoreFailure, self.settleReader());
            continue;
        }
        try self.settleReader();
        if (case != .predecessor) try std.testing.expect(held.screen.feed.indexOf(.{ .position = 1 }) != null);
        switch (case) {
            .busy, .missing, .successor => {
                try std.testing.expectEqual(Landing.unavailable, landing(self, null));
                self.revealActivity(key);
                try std.testing.expectEqualDeep(key, (try self.nextRead(.allow_margin)).?.reveal);
            },
            .stale_success, .stale_failure => {
                try std.testing.expectEqual(Landing.waiting, landing(self, null));
                try std.testing.expect(self.notice.pending() == null and self.chat.diagnostic.owing() == null);
                try std.testing.expectEqualDeep(replacement, (try self.nextRead(.allow_margin)).?.reveal);
            },
            .paste, .cancel => {
                try std.testing.expectEqual(Landing.waiting, landing(self, null));
                if (case == .cancel) self.cancelReveal();
                _ = held.root.input.framePaste(.finish);
                _ = try self.update(.defer_margin);
                try std.testing.expectEqual(Landing.ready, landing(self, null));
                try std.testing.expectEqual(if (case == .paste) Landing.ready else Landing.unavailable, landing(self, .{ .position = 9, .ordinal = 2 }));
                try std.testing.expectEqual(Landing.unavailable, landing(self, .{ .position = 9, .ordinal = 3 }));
                try std.testing.expectEqual(case == .paste, held.screen.feed.indexOf(row) != null);
            },
            .predecessor => {
                try std.testing.expectEqual(Landing.ready, landing(self, .{ .position = 9, .ordinal = 2 }));
                try std.testing.expectEqual(Landing.unavailable, landing(self, .{ .position = 8, .ordinal = 0 }));
                try std.testing.expectEqualDeep(feed_window.Window.Spot{ .key = row }, self.app_content.selectedSpot().?);
                try std.testing.expect(self.notice.pending() != null);
            },
            .stale_fatal => unreachable,
        }
    }
}

test "Activity reveal follows a merged predecessor but requires an exact hit to survive" {
    for ([_]bool{ false, true }) |near| {
        const fixture = try FeedFixture.create();
        defer fixture.destroy();
        const held = fixture.held;
        const self = &held.self;
        const first: feed_window.Key = .{ .position = 17 };
        const last: feed_window.Key = .{ .position = 25 };
        const target: feed_window.Key = if (near) .{ .position = 26 } else last;
        self.revealActivity(target);
        const job = self.freeze(.{ .reveal = .{ .key = (try self.nextRead(.allow_margin)).?.reveal } });
        const step = "Received message\n";
        try fixture.file.writePositionalAll(std.testing.io, step ++ step, 0);
        job.result.page = if (near) .{ .direction = .backward, .kinds = .visible, .started_from = target, .from = target } else forward_page;
        job.result.low = first;
        job.result.high = last;
        job.result.landed = last;
        job.result.near = near;
        for ([_]feed_window.Key{ first, last }, 0..) |key, i| {
            job.result.rows[i] = .{ .key = key, .offset = i * step.len, .length = step.len, .tight = true, .joins_group = true, .steps = .single };
        }
        job.result.row_count = 2;
        try self.launchWith(job, struct {
            fn complete(_: *anyopaque, _: *Task) !void {}
        }.complete);
        try self.settleReader();
        try std.testing.expectEqual(if (near) Landing.ready else Landing.unavailable, landing(self, .{ .position = target.position, .ordinal = 0 }));
        if (!near) continue;
        try std.testing.expectEqualDeep(feed_window.Window.Spot{ .key = first }, self.app_content.selectedSpot().?);
        var ctx = held.context();
        self.presentState(&ctx);
        try std.testing.expect(try rowWith(held, "That item has no row in the chat") != null);
        try fixture.longPage(.fill_above, 1);
        try fixture.longPage(.fill_below, 27);
        try std.testing.expect(try rowWith(held, "2 steps") != null);
        try std.testing.expect(try rowWith(held, "entry 16 line") == null);
        try held.keys("\x1b[5~");
        try std.testing.expect(try rowWith(held, "entry 16 line") != null);
        try held.keys("\x1b[6~");
        try std.testing.expect(try rowWith(held, "2 steps") != null);
        try std.testing.expect(try rowWith(held, "entry 16 line") == null);
        try std.testing.expect(try rowWith(held, "entry 27 line") != null);
    }
}

test "Activity reveal at the end fills the chat through resize without following" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    const file = try held.tmp.dir.createFile(std.testing.io, "reveal", .{ .read = true });
    defer file.close(std.testing.io);
    self.files.inspection = file;
    const key: feed_window.Key = .{ .position = 20 };
    const history: [50][8]u8 = @splat("context\n".*);
    const before = std.mem.asBytes(&history);
    const target = "last reply\n";
    try file.writePositionalAll(std.testing.io, before ++ target, 0);
    self.job = .{ .request = .{ .read = .{ .reveal = .{ .key = key } } }, .result = .{ .page = forward_page } };
    self.job.result.rows[0] = .{ .key = .{ .position = 10 }, .offset = 0, .length = before.len, .tight = false };
    self.job.result.rows[1] = .{ .key = key, .offset = before.len, .length = target.len, .tight = false };
    self.job.result.row_count = 2;
    self.job.result.low = .{ .position = 10 };
    self.job.result.high = key;
    self.job.result.at_end = true;
    _ = self.testReply(.complete);
    try self.showStaged();
    self.landOn(key, false);
    for ([_]vxfw.MaxSize{ .{ .width = 75, .height = 28 }, .{ .width = 140, .height = 40 } }) |size| {
        held.size = size;
        const shown = try held.shown();
        errdefer std.debug.print("{s}\n", .{shown});
        try std.testing.expect(std.mem.indexOf(u8, firstRows(shown, 1), "context") != null);
        try std.testing.expect(std.mem.indexOf(u8, shown, "last reply") != null);
        try std.testing.expect(!held.screen.anchor.following());
    }
}

test "Activity reveal pins the exact row and preserves the draft" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    const page = try held.tmp.dir.createFile(std.testing.io, "reveal-page", .{ .read = true });
    defer page.close(std.testing.io);
    self.files.inspection = page;
    _ = self.input.append("kept draft");
    self.input.editor().setCursor(4);
    try seedFeed(held.screen, "old");
    try page.writePositionalAll(std.testing.io, "before\ntarget\nafter\n", 0);
    self.job = .{ .request = .{ .read = .{ .reveal = .{ .key = .{ .position = 20, .ordinal = 2 } } } }, .result = .{ .page = forward_page } };
    self.job.result.rows[0] = .{ .key = .{ .position = 10 }, .offset = 0, .length = 7, .tight = false };
    self.job.result.rows[1] = .{ .key = .{ .position = 20, .ordinal = 2 }, .offset = 7, .length = 7, .tight = false };
    self.job.result.rows[2] = .{ .key = .{ .position = 30 }, .offset = 14, .length = 6, .tight = false };
    self.job.result.row_count = 3;
    self.job.result.low = .{ .position = 10 };
    self.job.result.high = .{ .position = 30 };
    _ = self.testReply(.complete);
    try self.showStaged();
    try std.testing.expectEqualDeep(feed_window.Feed.Anchor{ .at = .{ .key = .{ .position = 20, .ordinal = 2 } } }, held.screen.anchor.anchor);
    try std.testing.expect(held.screen.feed.indexOf(.{ .position = 20, .ordinal = 2 }) != null);
    try std.testing.expectEqualStrings("kept draft", self.input.composition().bytes);
    try std.testing.expectEqual(@as(usize, 4), self.input.composition().cursor);
    self.revealActivity(.{ .position = 10 });
    try self.scroll(false, 1);
    try std.testing.expect(self.chat.asks.reveal == .none);
}

test "Activity reveal of a call lands on its tool row: pinned, selected and opened in place" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    const page = try held.tmp.dir.createFile(std.testing.io, "call-reveal-page", .{ .read = true });
    defer page.close(std.testing.io);
    self.files.inspection = page;
    try seedFeed(held.screen, "old");
    const heading = tool_fold.heading_marker ++ "✓ List files\n";
    try page.writePositionalAll(std.testing.io, "before\n" ++ heading, 0);
    const call: feed_window.Key = .{ .position = 20 };
    const result: feed_window.Key = .{ .position = 21, .ordinal = 1 };
    self.job = .{ .request = .{ .read = .{ .reveal = .{ .key = call } } }, .result = .{ .page = forward_page } };
    self.job.result.rows[0] = .{ .key = .{ .position = 10 }, .offset = 0, .length = 7, .tight = false };
    self.job.result.rows[1] = .{ .key = result, .offset = 7, .length = heading.len, .tight = false };
    self.job.result.row_count = 2;
    self.job.result.low = .{ .position = 10 };
    self.job.result.high = result;
    self.job.result.landed = result;
    _ = self.testReply(.complete);
    try self.showStaged();
    try std.testing.expectEqualDeep(feed_window.Feed.Anchor{ .at = .{ .key = result } }, held.screen.anchor.anchor);
    self.landOn(result, false);
    try std.testing.expectEqualDeep(feed_window.Window.Spot{ .key = result }, self.app_content.selectedSpot().?);
    const asked = self.chat.asks.queued.ready.target.tool;
    try std.testing.expectEqual(result, asked.key);
    try std.testing.expect(asked.open);
}

test "Activity reveal highlights only the exact message through scrolling until a composer edit" {
    const Check = struct {
        fn paint(held: *HeldFrontend, highlighted: bool) !void {
            const surface = try held.draw();
            const screen = try held.renderScreen(surface);
            const selection = style.of(held.caps, .{ .background = .selection });
            for ([_][]const u8{ "target", "continuation", "neighbor" }, 0..) |text, index| {
                const point = screenTextPoint(surface, text, 0, 0) orelse return error.TestUnexpectedResult;
                const cell = screen.readCell(@intCast(point.col), @intCast(point.row)).?;
                try std.testing.expectEqual(highlighted and index < 2, std.meta.eql(selection.bg, cell.style.bg));
            }
        }
    };
    const fixture = try FeedFixture.create();
    defer fixture.destroy();
    const held = fixture.held;
    held.caps.depth = .direct;
    const before: [32][2]u8 = @splat("a\n".*);
    try fixture.page(.opening, &.{
        .{ .key = 10, .text = std.mem.asBytes(&before) },
        .{ .key = 15, .text = "neighbor\n" },
        .{ .key = 20, .text = "target\ncontinuation\n" },
        .{ .key = 30, .text = "a\nb\nc\nd\n" },
    }, true, true);
    _ = held.self.input.append("draft");
    _ = try held.draw();
    const key: feed_window.Key = .{ .position = 20 };
    held.self.landOn(key, false);
    try Check.paint(held, true);
    try held.self.scroll(false, 1);
    held.self.input.editor().setCursor(2);
    try Check.paint(held, true);
    held.self.landOn(key, true);
    try Check.paint(held, false);
    held.self.landOn(key, false);
    try Check.paint(held, true);
    _ = held.self.input.typed("!");
    try Check.paint(held, false);
}

test "a landed reveal selects its row and opens a closed tool row or a collapsed message in place" {
    const summary = "preview\n" ++ View.Mark.summary ++ "┄ 9 more lines" ++ View.Mark.reset ++ "\n";
    const long: View.Collapsed = .{ .position = 30, .ordinal = 0, .content = .{ .text = .{ .length = 2000, .digest = @splat(7) } } };
    const peer_summary = "\x1b[2;8m← Received message from " ++ TerminalText.link_open ++ TerminalText.session_link ++ "m3n4p5" ++ TerminalText.link_end ++ "\x1b[4mPlan" ++ TerminalText.link_close ++ "\x1b[0m\n" ++ summary;
    const peer_long: View.Collapsed = .{ .position = 70, .ordinal = 0, .content = .{ .text = .{ .length = 2000, .digest = @splat(9) } } };
    const Case = struct { landed: ?u64, open_before: bool = false, near: bool = false, asked: ?reads.Target };
    const cases = [_]Case{
        .{ .landed = 10, .asked = .{ .tool = .{ .key = .{ .position = 10 }, .open = true } } },
        .{ .landed = 10, .open_before = true, .asked = null },
        .{ .landed = 10, .near = true, .asked = null },
        .{ .landed = 30, .near = true, .asked = null },
        .{ .landed = 70, .asked = .{ .tool = .{ .key = .{ .position = 70 }, .open = true } } },
        .{ .landed = 30, .asked = .{ .tool = .{ .key = .{ .position = 30 }, .open = true } } },
        .{ .landed = 30, .open_before = true, .asked = null },
        .{ .landed = 50, .asked = null },
        .{ .landed = null, .asked = null },
    };
    for (cases) |case| {
        errdefer std.debug.print("landed {any} open {any}\n", .{ case.landed, case.open_before });
        const fixture = try FeedFixture.create();
        defer fixture.destroy();
        const held = fixture.held;
        try fixture.page(.opening, &.{
            .{ .key = 10, .text = tool_fold.heading_marker ++ "✓ List files\n" },
            .{ .key = 30, .text = summary, .target = long },
            .{ .key = 50, .text = "plain answer\n" },
            .{ .key = 70, .text = peer_summary, .target = peer_long },
        }, true, true);
        if (case.open_before) try held.screen.feed.tools.set(.{ .position = case.landed.? }, .{ .open = true });
        const before = held.self.app_content.selectedSpot();
        held.self.landOn(if (case.landed) |at| .{ .position = at } else null, case.near);
        if (case.landed) |at| {
            try std.testing.expectEqualDeep(feed_window.Window.Spot{ .key = .{ .position = at } }, held.self.app_content.selectedSpot().?);
        } else try std.testing.expectEqualDeep(before, held.self.app_content.selectedSpot());
        if (case.asked) |asked| {
            try std.testing.expect(held.self.chat.asks.queued == .ready);
            try std.testing.expectEqualDeep(asked, held.self.chat.asks.queued.ready.target);
        } else try std.testing.expect(held.self.chat.asks.queued == .none);
    }
}

test "grouped keyboard disclosure separates the heading from the first tool or peer and ignores repeated Left" {
    const peer = "← Received message from " ++ TerminalText.link_open ++ TerminalText.session_link ++ "m3n4p5" ++ TerminalText.link_end ++ "Plan" ++ TerminalText.link_close ++ "\n";
    for ([_][]const u8{ "✓ Read configuration\n", peer }) |label| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        const window = &held.screen.feed;
        const key: feed_window.Key = .{ .position = 20 };
        var header: viewport.Sized(512, true) = .{};
        try header.append(tool_fold.heading_marker);
        try header.append(label);
        try header.prepare();
        const text = feed_window.Text.fromDocument(&header);
        try window.append(&.{
            .{ .key = key, .text = text, .tight = true, .joins_group = true },
            .{ .key = .{ .position = 30 }, .text = .{ .bytes = "→ Messaged Plan\n" }, .tight = true, .joins_group = true },
        });
        const heading: feed_window.Window.Spot = .{ .key = key, .group = true };
        const first: feed_window.Window.Spot = .{ .key = key };
        _ = self.feedKey(.next);
        try std.testing.expectEqualDeep(heading, self.app_content.selectedSpot().?);
        _ = self.feedKey(.open);
        try std.testing.expect(window.groupOpen(key));
        _ = self.feedKey(.next);
        try std.testing.expectEqualDeep(first, self.app_content.selectedSpot().?);
        for ([_]bool{ true, false }) |open| {
            _ = self.feedKey(if (open) .toggle else .close);
            try std.testing.expect(self.chat.asks.queued == .ready);
            try std.testing.expectEqualDeep(reads.Target{ .tool = .{ .key = key, .open = open } }, self.chat.asks.queued.ready.target);
            self.dropOpenRequest();
            _ = try window.showTool(key, open, .{}, text, .{}, &.{}, 1);
        }
        _ = self.feedKey(.close);
        try std.testing.expect(self.chat.asks.queued == .none);
        try std.testing.expect(window.groupOpen(key));
        _ = self.feedKey(.next);
        try std.testing.expectEqual(@as(u64, 30), self.app_content.selectedSpot().?.key.position);
        _ = self.feedKey(.previous);
        try std.testing.expectEqualDeep(first, self.app_content.selectedSpot().?);
        _ = self.feedKey(.previous);
        try std.testing.expectEqualDeep(heading, self.app_content.selectedSpot().?);
        for (0..2) |_| {
            _ = self.feedKey(.close);
            try std.testing.expect(!window.groupOpen(key));
            try std.testing.expect(self.chat.asks.queued == .none);
        }
    }
}

test "a landed reveal on a step of a closed group opens the group, selects the step and opens it" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    const document = try std.testing.allocator.create(viewport.Document);
    defer std.testing.allocator.destroy(document);
    const rows = [_]struct { key: u64, text: []const u8, joins: bool }{
        .{ .key = 10, .text = "user\n", .joins = false },
        .{ .key = 20, .text = tool_fold.heading_marker ++ "✓ Read the configuration\n", .joins = true },
        .{ .key = 30, .text = tool_fold.heading_marker ++ "× Fail with an excerpt\n", .joins = true },
        .{ .key = 40, .text = "answer\n", .joins = false },
    };
    for (rows, 0..) |row, at| {
        document.* = .{ .width_method = held.screen.vx.caps.unicode };
        try document.append(row.text);
        try document.prepare();
        try held.screen.feed.append(&.{.{ .key = .{ .position = row.key }, .text = feed_window.Text.fromDocument(document), .tight = true, .at = 100 + at, .joins_group = row.joins }});
    }
    const head = held.screen.feed.closedGroupAround(.{ .position = 30 }).?;
    try std.testing.expect(held.screen.feed.closedGroupAround(.{ .position = 40 }) == null);
    held.self.landOn(.{ .position = 30 }, false);
    try std.testing.expect(held.screen.feed.groupOpen(head));
    try std.testing.expectEqualDeep(feed_window.Window.Spot{ .key = .{ .position = 30 } }, held.self.app_content.selectedSpot().?);
    try std.testing.expectEqualDeep(reads.Target{ .tool = .{ .key = .{ .position = 30 }, .open = true } }, held.self.chat.asks.queued.ready.target);
}

test "Activity reveal retains the exact folded row while surrounding rows exceed the window" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    const page = try held.tmp.dir.createFile(std.testing.io, "large-reveal-page", .{ .read = true });
    defer page.close(std.testing.io);
    self.files.inspection = page;
    var block: [30_000]u8 = @splat('a');
    block[block.len - 1] = '\n';
    for (0..3) |i| try page.writePositionalAll(std.testing.io, &block, i * block.len);
    const key: feed_window.Key = .{ .position = 20 };
    self.job = .{ .request = .{ .read = .{ .reveal = .{ .key = key } } }, .result = .{ .page = forward_page } };
    for (0..3) |i| self.job.result.rows[i] = .{
        .key = .{ .position = 10 + @as(u64, @intCast(i)) * 10 },
        .offset = i * block.len,
        .length = block.len,
        .tight = true,
        .joins_group = true,
    };
    self.job.result.row_count = 3;
    self.job.result.low = .{ .position = 10 };
    self.job.result.high = .{ .position = 30 };
    _ = self.testReply(.complete);
    try self.showStaged();
    try std.testing.expect(held.screen.feed.indexOf(key) != null);
    try std.testing.expectEqualDeep(feed_window.Feed.Anchor{ .at = .{ .key = key } }, held.screen.anchor.anchor);
}

test "Activity reveal leaves other pages but waits for a held permission" {
    const key: feed_window.Key = .{ .position = 20, .ordinal = 2 };
    for ([_]Screen.ViewKind{ .feed, .inspection, .details, .action }) |view| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        _ = held.self.input.append("kept draft");
        held.self.input.editor().setCursor(4);
        held.screen.view = view;
        held.self.revealActivity(key);
        try std.testing.expectEqualDeep(key, (try held.self.nextRead(.allow_margin)).?.reveal);
        try std.testing.expectEqual(.feed, held.screen.view);
        try std.testing.expect(reader_policy.answerShows(held.self.chat.asks.reveal.reading.request, held.self.pageAsked()));
        try std.testing.expectEqualStrings("kept draft", held.self.input.composition().bytes);
        try std.testing.expectEqual(@as(usize, 4), held.self.input.composition().cursor);
        const asked = held.self.chat.asks.reveal.reading.request;
        held.self.dropOpenRequest();
        try std.testing.expect(!reader_policy.answerShows(asked, held.self.pageAsked()));
    }
    const held = try HeldFrontend.create();
    defer held.destroy();
    _ = held.self.input.append("kept draft");
    const file = try held.adopt(3);
    defer file.close(std.testing.io);
    held.self.app_consent.highlight = .deny;
    _ = held.self.app_consent.route(.printable);
    held.self.revealActivity(key);
    try std.testing.expectEqual(ConsentPolicy.Row.draft, held.self.app_consent.focus());
    try std.testing.expectEqual(Landing.permission, landing(&held.self, null));
    const held_read = try held.self.nextRead(.allow_margin);
    try std.testing.expect(held_read == null or held_read.? != .reveal);
    try std.testing.expect(held.self.chat.asks.reveal == .queued);
    try std.testing.expectEqual(.action, held.screen.view);
    try std.testing.expectEqual(@as(?u64, 0xa), held.self.app_consent.actionId());
    try std.testing.expectEqual(.deny, held.self.app_consent.highlight);
    held.self.app_consent.apply(.withdraw);
    _ = try held.screen.show(.withdraw_action);
    try std.testing.expectEqual(Landing.waiting, landing(&held.self, null));
    try std.testing.expect(std.mem.indexOf(u8, try held.shown(), "Allow once") == null);
    try std.testing.expectEqualDeep(key, (try held.self.nextRead(.allow_margin)).?.reveal);
    try std.testing.expectEqual(.feed, held.screen.view);
    try std.testing.expectEqualStrings("kept draft", held.self.input.composition().bytes);
}

fn seedFeed(screen: *Screen, bytes: []const u8) !void {
    const document = try std.testing.allocator.create(viewport.Document);
    defer std.testing.allocator.destroy(document);
    document.* = .{ .width_method = screen.vx.caps.unicode };
    try document.append(bytes);
    try document.prepare();
    const key: feed_window.Key = .{ .position = if (screen.feed.high) |high| high.position + 1 else 1 };
    try screen.feed.append(&.{.{ .key = key, .text = feed_window.Text.fromDocument(document) }});
    screen.feed.settle(.backward, true, .{ .complete = true, .low = screen.feed.low orelse key, .high = key, .at_start = true, .at_end = true });
}

fn joinReader(self: *Self) ReadEnd {
    const report = self.drainReader() orelse return .absent;
    return self.read.finish(&self.chat, report, self.watch(report.end));
}

fn drainReader(self: *Self) ?chat_core.Report {
    if (self.reader.thread == null) return null;
    const joined = self.reader.joinRead();
    const progress: ReadEnd.Progress = .{ .phase = self.job.request.read.purpose().phase(), .rendering = self.job.result.rendering };
    const end: ReadEnd = if (joined.outcome) |_| .complete else |err| if (err == error.Cancelled) .{ .cancelled = progress } else .{ .failed = .{ .err = err, .progress = progress } };
    if (self.job.request.read.purpose().pageRead() == .scan) if (self.app_hooks.thumbnails_retry) |retry| retry(self.app_hooks.context);
    return .{ .end = end, .failure = joined.read_failure, .transport_failed = self.reader.result.failure_origin == .host_transport };
}

fn presentReadDiagnostic(self: *Self) !void {
    var out = self.notice.compose();
    try self.chat.status().diagnostic.?.writeNotice(self.readInspection(), &out);
    self.notice.update(.{ .post = Say.attention(out.buffered()) });
    self.chat.update(.diagnostic_presented);
}

test "a tool read the Host refuses says which output is unavailable and why" {
    const Worker = struct {
        fn refused(_: *anyopaque, task: *Task) !void {
            var failure: protocol_reply.ReadFailure = .{ .status = 503, .diagnostic = .{ .type = .{}, .code = .{} } };
            try failure.diagnostic.type.set("busy");
            try failure.diagnostic.code.set("host_busy");
            return task.requests().failRead(failure);
        }
    };
    const held = try HeldFrontend.create();
    defer held.destroy();
    held.size.width = 120;
    try held.read(.{ .tool = .{ .tool = .{ .key = .{ .position = 1 }, .open = true } } }, Worker.refused);
    try std.testing.expect(try rowWith(held, "! Tool output unavailable. HTTP 503; type: busy; code: host_busy") != null);
}

test "a read lost to the Host's transport or its fence loses the Host and keeps the draft, and any other failure ends the Session" {
    const Worker = struct {
        fn transport(_: *anyopaque, task: *Task) !void {
            task.result.failure_origin = .host_transport;
            return error.ConnectionRefused;
        }
        fn fenced(_: *anyopaque, task: *Task) !void {
            var failure: protocol_reply.ReadFailure = .{ .status = 503, .diagnostic = .{ .type = .{}, .code = .{} } };
            try failure.diagnostic.code.set("dispatch_fenced");
            return task.requests().failRead(failure);
        }
        fn local(_: *anyopaque, _: *Task) !void {
            return error.AccessDenied;
        }
    };
    for ([_]Task.Run{ Worker.transport, Worker.fenced }) |worker| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        var host: HostLink = .{};
        host.link(held);
        held.instance = @splat(1);
        held.self.chat.update(.{ .inspect = .{ .copy = .answer } });
        try held.self.launchWith(held.self.freeze(.{ .inspection = .{ .copy_answer = .answer } }), worker);
        held.instance = @splat(2);
        try awaitReader(held);
        try held.settle();
        try std.testing.expectEqual(0, host.lost);
        try std.testing.expect(try rowWith(held, "Copy unavailable.") != null);
    }
    for ([_]Task.Run{ Worker.transport, Worker.fenced }) |worker| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        var host: HostLink = .{};
        host.link(held);
        try held.keys("kept draft");
        try held.read(held.self.activityRead(), worker);
        try std.testing.expectEqual(1, host.lost);
        try std.testing.expect(held.left == null);
        try std.testing.expect(try rowWith(held, "kept draft") != null);
        try std.testing.expect(try rowWith(held, "unavailable") == null);
        try std.testing.expect(held.self.chat.diagnostic.owing() == null);
    }
    {
        const held = try HeldFrontend.create();
        defer held.destroy();
        var host: HostLink = .{};
        host.link(held);
        const key: feed_window.Key = .{ .position = 41, .ordinal = 1 };
        held.self.toggleTool(key);
        try held.read(.{ .tool = (try held.self.nextRead(.allow_margin)).?.open.target }, Worker.fenced);
        try std.testing.expectEqual(1, host.lost);
        host.stopped = false;
        held.self.toggleTool(key);
        const again = (try held.self.nextRead(.allow_margin)).?.open.target;
        try std.testing.expectEqual(key, again.tool.key);
        try std.testing.expect(again.tool.open);
        try held.read(.{ .tool = again }, Worker.fenced);
        try std.testing.expectEqual(2, host.lost);
        host.stopped = false;
        held.self.revealActivity(key);
        try held.read(.{ .reveal = .{ .key = (try held.self.nextRead(.allow_margin)).?.reveal } }, Worker.fenced);
        try std.testing.expectEqual(3, host.lost);
        try std.testing.expectEqual(Landing.unavailable, landing(&held.self, null));
        try std.testing.expect(try rowWith(held, "Activity target unavailable.") == null);
    }
    const held = try HeldFrontend.create();
    defer held.destroy();
    var host: HostLink = .{};
    host.link(held);
    try std.testing.expectError(error.AccessDenied, held.read(held.self.activityRead(), Worker.local));
    try std.testing.expectEqual(0, host.lost);
}

test "a replacement Host after an Activity reply survives a later failure on settle or Esc" {
    const wire = @import("testing/fake_host.zig");
    const Failure = error{ TruncatedResponse, HostInvocationFailed, CanonicalStoreFailure };
    const Case = struct {
        operation: enum { recall, reveal, message, answer },
        failure: Failure,
        on_exit: bool,
        calls: usize = 0,

        pub fn answer(case: *@This(), fd: std.posix.fd_t) !void {
            var buffer: [8192]u8 = undefined;
            const request = try wire.readRequest(fd, &buffer) orelse return;
            case.calls += 1;
            if (case.calls == 1) {
                if (!request.is("/v1/activity-page")) return error.UnexpectedRequest;
                const backward = case.operation == .recall or case.operation == .answer;
                var page: protocol.ActivityFacts = .{ .end = 1, .count = 1, .direction = if (backward) .backward else .forward, .work = .{ .revision = 1, .work = .{ .state = .{ .idle = .{ .since = 1 } } } } };
                if (!backward) page.aggregates = .{ .as_of = 1 };
                try page.work.workspace.set("/w");
                page.work.read_version.instance = @splat(1);
                const value: content_value.Value = .{ .text = .{ .length = 4, .digest = protocol.contentDigest("body") } };
                page.items[0] = .{ .position = 1, .at = 1, .value = if (case.operation == .recall)
                    .{ .admission = .{ .admission = 1, .key = .{}, .turn = null, .state = .queued, .content = .{ .value = value }, .admitted_at = 1 } }
                else
                    .{ .assistant = .{ .content = .{ .value = value }, .final = true } } };
                var out = std.Io.Writer.fixed(&buffer);
                try activity_reply.writePage(&out, &page);
                return wire.respond(fd, "200 OK", "application/json", "", out.buffered());
            }
            switch (case.failure) {
                error.TruncatedResponse => return,
                error.HostInvocationFailed => wire.respond(fd, "503 Service Unavailable", "application/json", "", "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"host_unavailable\",\"code\":\"dispatch_fenced\"}"),
                error.CanonicalStoreFailure => wire.respond(fd, "500 Internal Server Error", "application/json", "", "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"invocation_error\",\"code\":\"canonical_store_failure\"}"),
            }
        }

        pub fn run(case: *@This(), _: *@This(), _: std.Io.Dir, root: []const u8) !void {
            const fixture = try FeedFixture.createWithDrafts("k7m2qx", null);
            defer fixture.destroy();
            const held = fixture.held;
            const self = &held.self;
            self.store = root;
            var host: HostLink = .{};
            host.link(held);
            const key: feed_window.Key = .{ .position = 1 };
            const copy = case.operation == .message or case.operation == .answer;
            if (copy) self.chat.update(.{ .inspect = .{ .copy = .answer } });
            const read: reads.Read = switch (case.operation) {
                .recall => .{ .recall = .{ .older = true, .revision = 0, .from = null } },
                .reveal => blk: {
                    self.revealActivity(key);
                    break :blk .{ .reveal = .{ .key = (try self.nextRead(.allow_margin)).?.reveal } };
                },
                .message => .{ .inspection = .{ .copy_message = .{ .key = key, .tiles = false } } },
                .answer => .{ .inspection = .{ .copy_answer = .answer } },
            };
            try self.launch(self.freeze(read));
            try awaitReader(held);
            held.instance = @splat(2);
            const canonical = case.failure == error.CanonicalStoreFailure;
            try std.testing.expectError(case.failure, self.reader.result.outcome.?);
            if (case.on_exit) {
                self.presence = .{ .leaving = .returned };
                const went = self.back(true);
                if (canonical) try std.testing.expectError(case.failure, went.ended) else try std.testing.expect(went == .overview);
            } else if (canonical) {
                try std.testing.expectError(case.failure, self.settleReader());
            } else {
                try self.settleReader();
                if (copy) {
                    var ctx = held.context();
                    self.presentState(&ctx);
                    try std.testing.expect(try rowWith(held, "Copy unavailable.") != null);
                }
            }
            try std.testing.expectEqual(0, host.lost);
        }
    };
    for (std.enums.values(@FieldType(Case, "operation"))) |operation| for ([_]Failure{ error.TruncatedResponse, error.HostInvocationFailed, error.CanonicalStoreFailure }) |failure| for ([_]bool{ false, true }) |on_exit| {
        errdefer std.debug.print("{t} {t} on_exit={}\n", .{ operation, failure, on_exit });
        var case: Case = .{ .operation = operation, .failure = failure, .on_exit = on_exit };
        try wire.withHost(&case, &case);
        try std.testing.expectEqual(2, case.calls);
    };
}

test "reader failure provenance keeps transport loss separate from local copy failures, reachable or held" {
    const Probe = struct {
        const Mode = enum { read_disconnect, copy_disconnect, command_disconnect, temporary, sink, rename };
        var mode: Mode = undefined;
        var local_effects: usize = 0;
        fn create(userdata: ?*anyopaque, dir: std.Io.Dir, path: []const u8, options: std.Io.Dir.CreateFileOptions) std.Io.File.OpenError!std.Io.File {
            if (mode == .temporary and std.mem.startsWith(u8, path, ".rui-")) {
                local_effects += 1;
                return error.FileNotFound;
            }
            return std.testing.io.vtable.dirCreateFile(userdata, dir, path, options);
        }
        fn write(userdata: ?*anyopaque, file: std.Io.File, header: []const u8, data: []const []const u8, splat: usize, offset: u64) std.Io.File.WritePositionalError!usize {
            if (mode == .sink) {
                local_effects += 1;
                return error.BrokenPipe;
            }
            return std.testing.io.vtable.fileWritePositional(userdata, file, header, data, splat, offset);
        }
        fn rename(_: ?*anyopaque, _: std.Io.Dir, _: []const u8, _: std.Io.Dir, _: []const u8) std.Io.Dir.RenameError!void {
            local_effects += 1;
            return error.FileNotFound;
        }
        fn command(_: std.process.Init, read: client.ReadContext, store: []const u8, session: []const u8, _: []u8) !void {
            const requests = read.requests();
            try std.testing.expect(requests.cancellation != null);
            _ = try requests.activityPage(.{ .selected = store }, session, .{});
            return error.TestUnexpectedResult;
        }
    };
    const Peer = struct {
        mode: Probe.Mode,
        listener: *std.Io.net.Server,
        stopping: std.atomic.Value(bool) = .init(false),
        result: anyerror!void = {},
        pages: usize = 0,
        contents: usize = 0,
        const answer = "answer";
        fn run(self: *@This()) void {
            self.result = self.serve();
        }
        fn request(self: *@This(), route: []const u8) !std.Io.net.Stream {
            const stream = try self.listener.accept(std.testing.io);
            errdefer stream.close(std.testing.io);
            if (self.stopping.load(.acquire)) return error.Cancelled;
            var bytes: [4096]u8 = undefined;
            var used: usize = 0;
            while (true) {
                const count = try std.posix.read(stream.socket.handle, bytes[used..]);
                if (count == 0) return error.UnexpectedEof;
                used += count;
                if (std.mem.indexOf(u8, bytes[0..used], "\r\n\r\n")) |end| {
                    const start = std.mem.indexOf(u8, bytes[0..end], "Content-Length: ").? + "Content-Length: ".len;
                    const finish = std.mem.indexOf(u8, bytes[start..end], "\r\n").? + start;
                    if (used == end + 4 + try std.fmt.parseInt(usize, bytes[start..finish], 10)) break;
                }
            }
            var prefix: [96]u8 = undefined;
            try std.testing.expectStringStartsWith(bytes[0..used], try std.fmt.bufPrint(&prefix, "POST {s} HTTP/1.1\r\n", .{route}));
            return stream;
        }
        fn reply(stream: std.Io.net.Stream, content_type: []const u8, length: usize, extra: []const u8, body: []const u8) !void {
            var header: [512]u8 = undefined;
            var writer = stream.writer(std.testing.io, &.{});
            try writer.interface.writeAll(try std.fmt.bufPrint(&header, "HTTP/1.1 200 OK\r\nContent-Type: {s}\r\nContent-Length: {d}\r\n{s}Connection: close\r\nX-Rui-Wire-Version: " ++ protocol.wire_version ++ "\r\n\r\n", .{ content_type, length, extra }));
            try writer.interface.writeAll(body);
        }
        fn serve(self: *@This()) !void {
            {
                const page = try self.request("/v1/activity-page");
                defer page.close(std.testing.io);
                self.pages += 1;
                if (self.mode == .read_disconnect or self.mode == .command_disconnect) return;
                var facts: protocol.ActivityFacts = .{ .end = 1, .direction = .backward, .work = .{ .revision = 1, .work = .{ .state = .{ .idle = .{ .since = 1 } } } } };
                try facts.work.workspace.set("/");
                facts.items[0] = .{ .position = 1, .ordinal = 0, .at = 1, .value = .{ .assistant = .{ .content = .{ .value = .{ .text = .{ .length = answer.len, .digest = protocol.contentDigest(answer) } } }, .final = true } } };
                facts.count = 1;
                var bytes: [4096]u8 = undefined;
                var body = std.Io.Writer.fixed(&bytes);
                try activity_reply.writePage(&body, &facts);
                try reply(page, "application/json", body.buffered().len, "", body.buffered());
            }
            if (self.mode == .temporary) return;
            const content = try self.request("/v1/activity-content");
            defer content.close(std.testing.io);
            self.contents += 1;
            var extra: [128]u8 = undefined;
            try reply(content, "application/octet-stream", answer.len, try std.fmt.bufPrint(&extra, "X-Rui-Content-Bytes: {d}\r\nX-Rui-Next-Offset: {d}\r\n", .{ answer.len, answer.len }), if (self.mode == .copy_disconnect) answer[0..1] else answer);
        }
    };
    const Discovery = struct {
        unavailable: bool = false,
        losses: usize = 0,
        fn held(raw: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return self.unavailable;
        }
        fn lost(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.unavailable = true;
            self.losses += 1;
        }
        fn start(_: *anyopaque, _: *vxfw.EventContext) !bool {
            return error.TestUnexpectedResult;
        }
        fn notice(_: *anyopaque) ?vxfw.Widget {
            return null;
        }
    };
    const io = std.testing.io;
    for (std.enums.values(Probe.Mode)) |mode| for ([_]bool{ false, true }) |already_unavailable| {
        errdefer std.debug.print("mode={s}, already unavailable={}\n", .{ @tagName(mode), already_unavailable });
        Probe.mode = mode;
        Probe.local_effects = 0;
        var fixture: ChromeFixture = undefined;
        try fixture.init();
        defer fixture.deinit();
        const self = fixture.self;
        var tmp = try @import("socket_fixture.zig").Directory.init();
        defer tmp.cleanup();
        const root = tmp.root[0..tmp.root_len];
        var lease: ?@import("platform.zig").StoreLease = try .acquire(io, root);
        defer if (lease) |*held| held.release();
        try lease.?.prepareForServing(false);
        const paths = lease.?.paths;
        var endpoint = try host_endpoint.claim(io, try .init(std.fs.path.dirname(paths.socket.slice()).?));
        defer endpoint.retire() catch @panic("unable to retire fixture endpoint");
        var listener: ?std.Io.net.Server = try endpoint.listen(.{});
        defer if (listener) |*server| server.deinit(io);
        var peer: Peer = .{ .mode = mode, .listener = if (listener) |*server| server else undefined };
        const thread: ?std.Thread = if (listener != null) try std.Thread.spawn(.{}, Peer.run, .{&peer}) else null;
        var joined = false;
        defer if (!joined and thread != null) {
            peer.stopping.store(true, .release);
            if ((std.Io.net.UnixAddress.init(paths.socket.slice()) catch unreachable).connect(io)) |wake| wake.close(io) else |_| {}
            thread.?.join();
        };
        var vtable = io.vtable.*;
        vtable.dirCreateFile = Probe.create;
        vtable.fileWritePositional = Probe.write;
        if (mode == .rename) vtable.dirRename = Probe.rename;
        self.init.io = .{ .userdata = io.userdata, .vtable = &vtable };
        self.store = root;
        self.chat.pace.cycle.cursor = .{ .position = 19 };
        self.chat.opening.on(if (mode == .read_disconnect) .created else .draft);
        _ = self.input.replace(.{ .start = 0, .end = 0, .text = "kept draft" });
        var discovery: Discovery = .{};
        self.app_hooks.host = .{ .context = &discovery, .held = Discovery.held, .lost = Discovery.lost, .startable = TestHost.always, .start = Discovery.start, .notice = Discovery.notice };
        self.command = Probe.command;
        self.chat.inspection.update(.{ .chose = if (mode == .command_disconnect) .command else .{ .copy = if (mode == .temporary or mode == .rename) .file else .answer } });
        const job = self.freeze(if (mode == .read_disconnect) self.activityRead() else .{ .inspection = if (mode == .command_disconnect) .{ .command = .{} } else .{ .copy_answer = self.chat.status().inspection.copy } });
        try self.launch(job);
        discovery.unavailable = already_unavailable;
        try self.settleReader();
        const transport = mode == .read_disconnect or mode == .copy_disconnect or mode == .command_disconnect;
        try std.testing.expectEqual(if (transport) client.FailureOrigin.host_transport else .local, self.reader.result.failure_origin);
        try std.testing.expectError(if (transport) error.TruncatedResponse else if (mode == .sink) error.BrokenPipe else error.FileNotFound, self.reader.result.outcome.?);
        if (thread) |worker| worker.join();
        joined = true;
        try peer.result;
        try std.testing.expectEqual(@as(usize, @intFromBool(transport)), discovery.losses);
        try std.testing.expectEqual(already_unavailable or transport, self.hostHeld());
        try std.testing.expectEqual(@as(usize, @intFromBool(!transport)), Probe.local_effects);
        try std.testing.expectEqual(@as(usize, 1), peer.pages);
        try std.testing.expectEqual(@as(usize, @intFromBool(mode != .read_disconnect and mode != .command_disconnect and mode != .temporary)), peer.contents);
        try std.testing.expect(self.reader.thread == null and self.presence == .here);
        try std.testing.expectEqual(mode == .read_disconnect, self.chat.status().opening_owed);
        try std.testing.expectEqual(@as(u64, 19), self.chat.pace.cycle.cursor.?.position);
        try std.testing.expectEqualStrings("kept draft", self.input.composition().bytes);
        if (transport) {
            try std.testing.expect(self.notice.pending() == null);
        } else {
            try say_text.expect("! Copy unavailable.", self.notice.pending().?);
            try self.afterInput(&fixture.ctx);
            const rows = try fixture.rows();
            for (rows) |line| {
                if (std.mem.indexOf(u8, line, "Copy unavailable.") != null) break;
            } else {
                for (rows) |line| std.debug.print("{s}\n", .{line});
                return error.TestUnexpectedResult;
            }
        }
    };
}

test "a history page that cannot be prepared says so and keeps the chat open" {
    const Worker = struct {
        fn local(_: *anyopaque, _: *Task) !void {
            return error.AccessDenied;
        }
    };
    const held = try HeldFrontend.create();
    defer held.destroy();
    held.size.width = 120;
    try held.read(readOf(&held.self, .fill), Worker.local);
    try std.testing.expect(try rowWith(held, "Messages unavailable; scroll to retry.") != null);
    try std.testing.expect(held.left == null);
}

fn applicationFacts(self: *const Self) reader_policy.Application {
    const request = &self.job.request;
    const asked = request.read.activityOrIdle();
    return .{
        .hint_owed = self.hint.owed(),
        .labelled = self.line.labelled(),
        .first = self.line.firstMessage(),
        .hint_first = request.read.hintFirst(),
        .status_adopted = self.job.result.status,
        .open_status = asked.scan.open_status,
        .watch_status = asked.scan.watch_status,
    };
}

fn testReply(self: *Self, end: ReadEnd) chat_core.Settlement {
    const purpose = self.job.request.read.purpose();
    if (purpose == .reveal) {
        self.chat.update(.draft);
        self.revealActivity(self.job.request.read.reveal.key);
        const feed = self.chat.feedState(.{ .viewport = .{ .at_end = true } }, 0, .own);
        const request = self.input.nextRead(&self.chat, feed, .defer_margin).?;
        std.debug.assert(std.meta.eql(request.reveal, self.job.request.read.reveal.key));
    }
    self.read = chat_core.Read.start(&self.chat, purpose, null, null);
    return self.read.complete(&self.chat, .{
        .report = .{ .end = end },
        .watch = .{ .page = self.job.result.page },
        .presentation = .{ .asked = self.pageAsked(), .landed = true, .restoring = false },
        .application = self.applicationFacts(),
    }).?;
}

fn applyReader(self: *Self, end: ReadEnd) !void {
    const result = self.testReply(end);
    if (result.plan.then == .show and result.plan.then.show == .staged) try self.showStaged();
    try self.presentRead(result.plan.end, result.applied);
}

fn presentRead(self: *Self, end: ReadEnd, applied: reader_policy.Apply) !void {
    const request = &self.job.request;
    const asked = request.read.activityOrIdle();
    const result = switch (applied) {
        .none => return,
        .unavailable => |unavailable| {
            if (unavailable.fill) {
                const page = request.read.fill.page;
                self.chat.update(.{ .interrupted = .{ .source = self.read, .page = page, .reason = .unavailable } });
                self.observeFeed();
            }
            if (unavailable.say)
                self.notice.update(.{ .post = switch (self.readUnavailable()) {
                    .say => |said| said,
                    .copy => reader_policy.copyFailure(self.chat.status().inspection.copy == .file, end.failed.err),
                } });
            return;
        },
        .result => |result| result,
    };
    if (result.withdraw_notice) self.notice.update(.withdraw);
    var observed: ?chat_core.Observation = null;
    if (result.adopt) {
        const adopted = &self.job.result;
        if (result.status) try self.applyStatus();
        if (adopted.line) |*line| self.line.update(.{ .read = line.* });
        if (adopted.tools) |*rows| {
            self.tool_rows = rows.*;
            try self.toolsEvent(.rows);
        }
        const cursor = adopted.cursor;
        const evidence = self.submission.receive(&self.chat, self.read, .{ .landed = .{
            .snapshot = .{
                .cutoff = adopted.queue_cutoff,
                .queued = adopted.queued,
                .line = adopted.queued_line,
                .admission = adopted.watched_admission,
                .preview = if (self.submission.message()) |message| queued_line.local(message.text, message.has_image) else null,
                .probe = asked.accepted,
                .verdict = adopted.accepted,
                .at_end = self.screen.feed.at_end,
            },
            .work = adopted.work.snapshot(),
            .calls = adopted.calls,
            .scan = .{
                .asked = asked.scan.page,
                .position = cursor.position,
                .ordinal = cursor.ordinal,
                .end = cursor.end,
                .now_ns = self.awakeNs(),
                .status_owed = self.panel.statusRead().owed,
                .tools_shown = self.tools.shown(),
                .tools_received = adopted.tools != null,
            },
        } });
        self.presentEvidence(evidence);
        observed = evidence.observed;
    }
    if (result.prepared_action) self.app_consent.apply(.{ .prepared = self.job.result.action });
    if (result.hint) if (self.job.result.hint) |found| self.hint.update(.{ .found = found });
    if (observed) |resulting| try self.lender.observed(self.lender.context, .{
        .reference = self.chatReference(),
        .read_version = resulting.snapshot.read_version,
        .work = resulting.snapshot.work,
        .opening = resulting.opening,
    });
}

fn settleConfigureObservations(self: *Self, end: ReadEnd) !void {
    if (end == .absent or self.job.request.read != .inspection or self.job.request.read.inspection != .requests) return;
    const resolved = self.job.result.resolvedConfigures();
    if (resolved.len == 0) return;
    self.toPanel(.{ .save = .receipt_observed });
    for (resolved) |receipt| {
        _ = try self.reportToOverview(.{ .configure = .{ .observed = receipt } });
        self.app_info.clearUnconfirmed(receipt);
    }
}

test "draft edits resize a following feed without measuring resident history again" {
    const held = try HeldFrontend.withEmptySkills();
    defer held.destroy();
    const page = try std.testing.allocator.alloc(feed_window.Entry, feed_window.entry_capacity);
    defer std.testing.allocator.free(page);
    for (page, 1..) |*entry, i| entry.* = .{ .key = .{ .position = i }, .text = .{ .bytes = if (i == page.len) "newest" else "earlier" } };
    try held.screen.feed.append(page);
    viewport.measured_lines = 0;
    _ = try held.draw();
    try std.testing.expect(viewport.measured_lines >= page.len);
    const height = held.screen.height;
    for ([_]struct { keys: []const u8, draft: []const u8 }{
        .{ .keys = "a", .draft = "a" },
        .{ .keys = "\x1b[200~b\rc\rd\x1b[201~", .draft = "ab\nc\nd" },
        .{ .keys = "\x1f", .draft = "a" },
    }) |edit| {
        viewport.measured_lines = 0;
        try held.keys(edit.keys);
        try std.testing.expectEqualStrings(edit.draft, held.self.input.composition().bytes);
        try std.testing.expectEqual(0, viewport.measured_lines);
        const frame = try held.draw();
        try std.testing.expect(viewport.measured_lines < page.len);
        try std.testing.expect(screenTextPoint(frame, "newest", 0, 0) != null);
        try std.testing.expectEqual(height - std.mem.count(u8, edit.draft, "\n"), held.screen.height);
    }
}

test "feed reads wait for a measured viewport before the optional title" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    self.line = .{ .read = .{ .revision = 1, .end = 1 }, .first = .{ .position = 1, .content = .{ .value = .{ .text = .{ .length = 1, .digest = @splat(1) } } } } };
    try std.testing.expect(!self.feedState().geometry_ready);
    try std.testing.expect(FeedPolicy.nextRead(self.feedState(), .allow_margin) == null);
    _ = try held.draw();
    try std.testing.expect(self.feedState().geometry_ready);
    try std.testing.expectEqual(feed_reads.Read.hint, FeedPolicy.nextRead(self.feedState(), .allow_margin).?);
    held.screen.feed.at_start = false;
    const state = self.feedState();
    try std.testing.expectEqual(feed_reads.Read.fill_above, FeedPolicy.nextRead(state, .allow_margin).?);
    self.chat.fills = self.chat.fills.failed(.fill_above, FeedPolicy.request(.fill_above, state).?);
    try std.testing.expectEqual(feed_reads.Read.hint, FeedPolicy.nextRead(self.feedState(), .allow_margin).?);
    self.hint.update(.unavailable);
    try std.testing.expect(FeedPolicy.nextRead(self.feedState(), .allow_margin) == null);
}

test "a deferred hint shows the title it found, and an absent one ends the hint" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    const first: reads.Line.First = .{ .position = 3, .content = .{ .value = .{ .text = .{ .length = 1, .digest = @splat(1) } } } };
    for ([_]enum { same, absence }{ .same, .absence }) |case| {
        self.line = .{ .read = .{ .revision = 1, .end = 3 }, .first = first };
        self.hint = .{};
        self.job = .{ .request = .{ .read = .{ .hint = first } } };
        var text: @import("bounded.zig").Bounded(@import("session_line.zig").max_line_bytes) = .{};
        try text.set("First message");
        self.job.result.hint = .{ .line = text };
        if (case == .absence) self.job.result.hint = .absent;
        try self.applyReader(.complete);
        if (case == .same) {
            try std.testing.expectEqualStrings("First message", self.line.title(self.hint.line(), "k7m2qx"));
        } else {
            try std.testing.expect(!self.hint.owed() and self.hint.line() == null);
        }
    }
}

test "archive badges follow only completed server snapshots and stay distinct from work" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    self.line = .{ .read = .{ .revision = 1, .end = 1 } };
    self.chat.live.work.state = .{ .working = .{ .since = 1 } };
    self.chat.live.work.actions.stop = true;
    self.job.request.read = self.scheduledRead(.scan, FeedPolicy.request(.scan, self.feedState()));
    for ([_]struct { archive: protocol.SessionArchiveState, work: protocol.WorkState }{
        .{ .archive = .archiving, .work = .{ .stopping = .{ .since = 1 } } },
        .{ .archive = .archived, .work = .{ .stopped = .{ .since = 1, .cause = .stop } } },
        .{ .archive = .active, .work = .{ .stopped = .{ .since = 1, .cause = .stop } } },
    }) |case| {
        const previous = self.line.archive_state;
        self.job.result = .{ .line = .{ .read = .{ .revision = 1, .end = 2 }, .archive_state = case.archive }, .work = .{ .work = .{ .state = case.work } } };
        try self.applyReader(.{ .cancelled = .{ .phase = .activity, .rendering = false } });
        try std.testing.expectEqual(previous, self.line.archive_state);
        self.job.result.page = FeedPolicy.request(.scan, self.feedState());
        self.job.request.read = self.scheduledRead(.scan, self.job.result.page);
        try self.applyReader(.complete);
        try std.testing.expectEqual(case.archive, self.line.archive_state);
        try std.testing.expectEqualDeep(case.work, self.chat.live.work.state);
        try std.testing.expectEqualStrings("unused", self.session);
    }
}

fn queuedProjection() !void {
    const some: protocol.Queued = .{ .count = 2, .oldest_position = 30, .newest_admission = 9, .newest_position = 34 };
    const Case = struct { queued: protocol.Queued, state: protocol.WorkState, line: ?u64 = 9, count: u64 = 2, shown: bool };
    var line: queued_line.Line = .{ .len = 0 };
    try line.set("check the cache");
    for ([_]Case{
        .{ .queued = some, .state = .{ .working = .{ .since = 1 } }, .shown = true },
        .{ .queued = some, .state = .{ .approval = .{ .since = 1 } }, .shown = true },
        .{ .queued = some, .state = .{ .pending = .{ .since = 1 } }, .shown = true },
        .{ .queued = some, .state = .{ .idle = .{ .since = 1 } }, .shown = true },
        .{ .queued = some, .state = .{ .pending = .{ .since = 1 } }, .shown = true },
        .{ .queued = .{}, .state = .{ .working = .{ .since = 1 } }, .shown = false },
        .{ .queued = .{ .count = 1, .oldest_position = 34, .newest_admission = 9, .newest_position = 34 }, .state = .{ .pending = .{ .since = 1 } }, .count = 1, .shown = true },
        .{ .queued = some, .state = .{ .working = .{ .since = 1 } }, .line = 8, .shown = false },
        .{ .queued = some, .state = .{ .working = .{ .since = 1 } }, .line = null, .shown = false },
    }) |case| {
        var self: Self = .{
            .init = undefined,
            .store = "unused",
            .session = "unused",
            .directory = "unused",
            .files = undefined,
            .command = undefined,
            .submission = .{ .io = undefined, .store = "unused", .directory = "unused", .input = undefined, .environment = .empty, .core = .{ .destination = .{ .existing = "unused" } } },
            .chat = .{ .live = .{ .work = .{ .state = case.state } }, .queue = .{ .queued = case.queued, .line = if (case.line) |admission| .{ .admission = admission, .line = line } else null } },
        };
        const row = self.queuedRow() orelse {
            try std.testing.expect(!case.shown);
            continue;
        };
        try std.testing.expect(case.shown);
        try std.testing.expectEqual(@as(u64, 9), row.newest);
        try std.testing.expectEqual(case.count, row.waiting.count);
        try std.testing.expectEqualStrings("check the cache", row.waiting.line);
    }
}

fn showInspection(self: *Self) !void {
    if (self.job.request.read.slashConfigure() == .refresh_skills) if (self.dropSkills()) |err| return err;
    const size = (try self.files.inspection.stat(self.init.io)).size;
    if (self.job.request.read.purpose().phase() == .inspection and self.chat.status().inspection == .command) {
        if (size == 0 and self.job.result.configure.accepted()) {
            const line = self.lender.line(self.lender.context, self.chatReference(), false);
            if (line.notice) |notice| if (notice.tone == .attention) {
                self.notice.update(.withdraw);
                return;
            };
        }
        var bytes: [slash_commands_shared.short_result_bytes + 1]u8 = undefined;
        const read = try self.files.inspection.readPositionalAll(self.init.io, bytes[0..@intCast(@min(size, bytes.len))], 0);
        if (self.panel.footerEdit() and self.job.result.configure.accepted() and std.mem.eql(u8, bytes[0..read], "Rui: Configured.\n")) return;
        if (slash_commands_shared.resultNotice(self.notice.scratch(slash_commands_shared.short_result_bytes), bytes[0..read])) |said| {
            self.notice.update(.{ .post = said });
            return;
        }
    } else if (size == 0) {
        self.notice.update(.{ .post = slash_commands_shared.no_output });
        return;
    }
    _ = try self.screen.show(.{ .inspection = .{ .io = self.init.io, .file = self.files.inspection } });
    if (self.chat.status().inspection == .requests) self.saved_requests = self.job.result.requests;
    self.notice.update(.withdraw);
}

fn showCopy(self: *Self, answers: session_chrome.NoticeAnswers) !void {
    if (self.job.request.read.messageCopy()) |message| if (message.selection_revision != self.app_content.selection_revision) return;
    errdefer if (answers == .panel_copy) {
        self.toPanel(.{ .save = .copy_failed });
    };
    self.notice.update(.{ .post = switch (self.job.result.copied) {
        .no_answer => .quiet("No answer to copy"),
        .no_code => .quiet("No code block"),
        .clipboard => |range| {
            try self.app_hooks.copy(self.app_hooks.context, self.files.scratch, range.start, range.length);
            if (self.job.request.read.messageCopy()) |message| self.app_content.copiedMessage(message, self.init.io);
            self.notice.update(.withdraw);
            self.notice.update(.{ .copied = .{ .now_ms = self.nowMs(), .answers = answers } });
            return;
        },
        .saved => saved: {
            var name: [reads.copy_name_bytes]u8 = undefined;
            var writer = self.notice.compose();
            writer.print("Saved to ./{s}", .{reads.copyName(&name, self.session)}) catch unreachable;
            break :saved Say.quiet(writer.buffered());
        },
    } });
}

fn applyStatus(self: *Self) !void {
    if (!self.job.result.status and self.panel.statusPage() == null) return;
    if (self.job.result.status) self.toPanel(.stored);
    if (self.job.request.read.activityOrIdle().scan.open_status) self.toPanel(.served);
    self.app_info.capture(if (self.panel.covers(self.footer.waiting())) .shown else .retained);
}

fn leaveFor(self: *Self, _: Inspection) !void {
    if (!self.panel.shown()) try self.showLatestPage();
}

fn statusShown(self: *const Self) bool {
    return self.panel.watched(self.footer.waiting());
}

const TestHost = struct {
    fn always(_: *anyopaque) bool {
        return true;
    }
    fn never(_: *anyopaque) bool {
        return false;
    }
};

fn testEnsureQueue(self: *Self) void {
    const key = self.submission.facts().message_key orelse return;
    if (self.submission.facts().last_key) |current| if (std.mem.eql(u8, &current, &key)) return;
    _ = self.submission.send(.{ .observe = .{ .begin = .{ .key = key, .before = null } } }) catch unreachable;
}

fn composerFrame(arena: std.mem.Allocator, composer: *Composer, width: u16) !vxfw.Surface {
    const ctx: vxfw.DrawContext = .{ .arena = arena, .cell_arena = arena, .min = .{}, .max = .{ .width = width, .height = 3 }, .cell_size = .{} };
    return composer.widget().draw(ctx);
}

fn composerShowsCaret(arena: std.mem.Allocator, composer: *Composer, width: u16) !bool {
    return (try composerFrame(arena, composer, width)).cursor != null;
}

fn composerPromptRow(arena: std.mem.Allocator, composer: *Composer, width: u16) ![]const u8 {
    const frame = try composerFrame(arena, composer, width);
    var text: std.ArrayList(u8) = .empty;
    for (0..width) |col| try text.appendSlice(arena, frame.readCell(col, 1).char.grapheme);
    return text.items;
}

const HostLink = struct {
    stopped: bool = false,
    starts_when_stopped: bool = false,
    lost: usize = 0,
    starts: usize = 0,

    fn link(fake: *HostLink, held: *HeldFrontend) void {
        held.self.app_hooks.host = .{ .context = fake, .held = isHeld, .lost = lose, .startable = startable, .start = start, .notice = notice };
    }

    fn isHeld(raw: *anyopaque) bool {
        return @as(*HostLink, @ptrCast(@alignCast(raw))).stopped;
    }

    fn lose(raw: *anyopaque) void {
        const fake: *HostLink = @ptrCast(@alignCast(raw));
        fake.stopped = true;
        fake.lost += 1;
    }

    fn startable(raw: *anyopaque) bool {
        const fake: *HostLink = @ptrCast(@alignCast(raw));
        return fake.starts_when_stopped and fake.stopped;
    }

    fn start(raw: *anyopaque, _: *vxfw.EventContext) !bool {
        const fake: *HostLink = @ptrCast(@alignCast(raw));
        if (!fake.starts_when_stopped) return error.UnexpectedHostStart;
        fake.starts += 1;
        return fake.stopped;
    }

    fn notice(_: *anyopaque) ?vxfw.Widget {
        return null;
    }
};

const HeldFrontend = struct {
    self: Self,
    screen: *Screen,
    environ: std.process.Environ.Map,
    tmp: std.testing.TmpDir,
    directory: [std.Io.Dir.max_path_bytes]u8 = undefined,
    interrupted: client.Cancellation = .{},
    peer_opened: usize = 0,
    peer_id: [session_id.bytes]u8 = @splat(0),
    root: Root = .{ .overview = empty_app_text.widget(), .list = empty_app_text.widget() },
    arena: std.heap.ArenaAllocator,
    caps: Caps = .{ .depth = .none },
    left: ?Outcome = null,
    upgrade: session_upgrade.Upgrade = .{},
    instance: ?[16]u8 = null,
    pacing: overview_view.ChatReads = .own,
    size: vxfw.MaxSize = .{ .width = 80, .height = 24 },

    fn create() !*HeldFrontend {
        return createWithDrafts("unused", null);
    }

    fn withEmptySkills() !*HeldFrontend {
        return withSkillsFor("unused");
    }

    fn withSkillsFor(id: []const u8) !*HeldFrontend {
        const held = try createWithDrafts(id, null);
        errdefer held.destroy();
        const ask = held.self.skills.next("", false).?;
        try std.testing.expect(held.self.skills.end(ask, .{ .answered = .{} }, "") == .none);
        return held;
    }

    fn createWithDrafts(id: []const u8, drafts: ?*session_drafts.Drafts) !*HeldFrontend {
        const held = try std.testing.allocator.create(HeldFrontend);
        errdefer std.testing.allocator.destroy(held);
        const screen = try std.testing.allocator.create(Screen);
        held.* = .{ .self = undefined, .screen = screen, .environ = try std.testing.environ.createMap(std.testing.allocator), .tmp = std.testing.tmpDir(.{}), .arena = .init(std.testing.allocator) };
        try screen.init(std.testing.io, &held.environ, false);
        const directory = try held.tmp.dir.realPath(std.testing.io, &held.directory);
        var init: std.process.Init = undefined;
        init.io = std.testing.io;
        init.gpa = std.testing.allocator;
        init.environ_map = &held.environ;
        var lender = quiet_overview;
        lender.context = held;
        lender.connection = shownConnection;
        lender.image_directory = held.directory[0..directory];
        held.self.begin(init, "unused", id, held.directory[0..directory], undefined, undefined, undefined, undefined, screen, &held.interrupted, lender);
        held.self.chat.opening.on(.{ .landed = .opening });
        screen.feed.at_end = true;
        screen.feed.at_start = true;
        held.self.chat.pace.update(.hold);
        held.self.submission.environment = .empty;
        const child = held.self.attach(.{ .drafts = drafts, .root = .of(&held.root), .context = held, .leave = onLeave, .copy = onCopy, .on_open = onOpen, .caps = &held.caps, .keep_image = keepImage });
        held.root.session = child.widget;
        held.root.session_keys = child.keys;
        held.root.session_readiness = child.readiness;
        return held;
    }

    fn destroy(held: *HeldFrontend) void {
        _ = held.self.dropSkills();
        held.self.stop();
        _ = held.self.joinReader();
        _ = held.self.submission.join();
        held.self.submission.close();
        held.self.input.deinit();
        held.screen.deinit();
        std.testing.allocator.destroy(held.screen);
        held.tmp.cleanup();
        held.environ.deinit();
        held.arena.deinit();
        std.testing.allocator.destroy(held);
    }

    fn onLeave(raw: *anyopaque, _: *vxfw.EventContext, outcome: Outcome) !void {
        const held: *HeldFrontend = @ptrCast(@alignCast(raw));
        held.left = outcome;
    }

    fn keepImage(raw: *anyopaque, image: Input.Image, bytes: []const u8) !void {
        const held: *HeldFrontend = @ptrCast(@alignCast(raw));
        try held.tmp.dir.writeFile(std.testing.io, .{ .sub_path = &@import("draft_image_store.zig").fileName(image.digest()), .data = bytes });
    }

    fn shownConnection(raw: *anyopaque, _: ?overview_view.Reference) client_core.Connection {
        const held: *HeldFrontend = @ptrCast(@alignCast(raw));
        return .{ .upgrading = held.upgrade, .instance = held.instance, .pacing = held.pacing };
    }

    fn onCopy(_: *anyopaque, _: std.Io.File, _: u64, _: u64) !void {
        return error.UnexpectedCopy;
    }

    fn onOpen(_: *anyopaque, _: *vxfw.EventContext, _: *const [session_id.bytes]u8) !void {
        return error.UnexpectedOpen;
    }

    fn recordPeerOpen(raw: *anyopaque, _: *vxfw.EventContext, id: *const [session_id.bytes]u8) !void {
        const held: *HeldFrontend = @ptrCast(@alignCast(raw));
        held.peer_opened += 1;
        held.peer_id = id.*;
    }

    fn read(held: *HeldFrontend, what: reads.Read, worker: Task.Run) !void {
        try held.self.launchWith(held.self.freeze(what), worker);
        try awaitReader(held);
        try held.settle();
    }

    fn click(held: *HeldFrontend, text: []const u8) !void {
        const surface = try held.root.widget().draw(.{ .arena = held.arena.allocator(), .cell_arena = held.arena.allocator(), .min = .{}, .max = held.size, .cell_size = .{} });
        const at = screenTextPoint(surface, text, 0, 0) orelse return error.TestUnexpectedResult;
        try held.clickAt(surface, at);
        try held.settle();
    }

    fn clickAt(held: *HeldFrontend, surface: vxfw.Surface, at: ScreenPoint) !void {
        var ctx = held.context();
        for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| try @import("testing/app_events.zig").mouse(&ctx, surface, .{ .col = at.col, .row = at.row, .button = .left, .type = kind, .mods = .{} });
    }

    fn observeAction(held: *HeldFrontend, action: ?u64) !void {
        held.pacing = .linked;
        const job = held.self.freeze(held.self.activityRead());
        job.result.work.work = held.self.chat.status().work;
        job.result.work.work.first_action = action;
        try held.self.applyReader(.complete);
    }

    fn withdrawAction(held: *HeldFrontend) !void {
        try held.observeAction(null);
        try held.settle();
    }

    fn context(held: *HeldFrontend) vxfw.EventContext {
        return .{ .io = std.testing.io, .alloc = held.arena.allocator(), .cmds = .empty };
    }

    fn deliver(held: *HeldFrontend, ctx: *vxfw.EventContext, event: vxfw.Event) !void {
        testEnsureQueue(&held.self);
        try @import("testing/app_events.zig").deliver(ctx, event, held.root.widget(), held.self.widget());
    }

    fn keys(held: *HeldFrontend, bytes: []const u8) !void {
        var ctx = held.context();
        var events: @import("testing/app_events.zig").Events = .init(bytes);
        while (events.next()) |event| try held.deliver(&ctx, event);
    }

    fn clickStatus(held: *HeldFrontend) !void {
        var ctx = held.context();
        try chromeClick(.status)(&held.self, &ctx);
    }

    fn clickDetails(held: *HeldFrontend) !void {
        _ = try held.draw();
        var ctx = held.context();
        try chromeClick(.details)(&held.self, &ctx);
    }

    fn settle(held: *HeldFrontend) !void {
        var ctx = held.context();
        try held.deliver(&ctx, .tick);
        _ = try held.draw();
    }

    fn frame(held: *HeldFrontend) !void {
        _ = try held.root.widget().draw(.{ .arena = held.arena.allocator(), .cell_arena = held.arena.allocator(), .min = .{}, .max = held.size, .cell_size = .{} });
    }

    fn writeFrame(held: *HeldFrontend) !void {
        try held.frame();
        frames.render(.begin);
        defer frames.render(.end);
        frames.wrote(timing.begin(), frames.take());
    }

    fn draw(held: *HeldFrontend) !vxfw.Surface {
        testEnsureQueue(&held.self);
        return held.self.widget().draw(.{ .arena = held.arena.allocator(), .cell_arena = held.arena.allocator(), .min = .{}, .max = held.size, .cell_size = .{} });
    }

    fn drawnInput(held: *HeldFrontend, base: vxfw.Surface) !vxfw.SubSurface {
        for (base.children) |child| if (child.surface.widget.eql(held.self.app_input.widget())) return child;
        return error.TestUnexpectedResult;
    }

    fn drawnPanel(held: *HeldFrontend, base: vxfw.Surface) !vxfw.SubSurface {
        const input = try held.drawnInput(base);
        const composer = input.surface.children[0];
        var panel = composer.surface.children[0];
        panel.origin.row += input.origin.row + composer.origin.row;
        panel.origin.col += input.origin.col + composer.origin.col;
        return panel;
    }

    fn shown(held: *HeldFrontend) ![]const u8 {
        return held.rendered(try held.draw());
    }

    fn shownThroughRoot(held: *HeldFrontend) ![]const u8 {
        testEnsureQueue(&held.self);
        return held.rendered(try held.root.widget().draw(.{ .arena = held.arena.allocator(), .cell_arena = held.arena.allocator(), .min = .{}, .max = held.size, .cell_size = .{} }));
    }

    fn renderScreen(held: *HeldFrontend, surface: vxfw.Surface) !vaxis.Screen {
        const width = held.size.width.?;
        const height = held.size.height.?;
        const gpa = held.arena.allocator();
        var screen: vaxis.Screen = try .init(gpa, .{ .rows = height, .cols = width, .x_pixel = 0, .y_pixel = 0 });
        const window: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = width, .height = height, .screen = &screen };
        try surface.render(window, held.self.app_input.composer.widget());
        return screen;
    }

    fn rendered(held: *HeldFrontend, surface: vxfw.Surface) ![]const u8 {
        const width = held.size.width.?;
        const height = held.size.height.?;
        const gpa = held.arena.allocator();
        const screen = try held.renderScreen(surface);
        var text: std.Io.Writer.Allocating = .init(gpa);
        for (0..height) |row| {
            const faded = fadedColumn(&screen, @intCast(row));
            for (0..width) |col| {
                if (faded == col) try text.writer.writeAll(faded_tag);
                try text.writer.writeAll(screen.readCell(@intCast(col), @intCast(row)).?.char.grapheme);
            }
            try text.writer.writeByte('\n');
        }
        return text.written();
    }

    fn adopt(held: *HeldFrontend, rows: usize) !std.Io.File {
        const file = try held.tmp.dir.createFile(std.testing.io, "action", .{ .read = true });
        var line: [16]u8 = undefined;
        for (0..rows) |row| try file.writePositionalAll(std.testing.io, try std.fmt.bufPrint(&line, "row {d:0>3}\n", .{row}), row * 8);
        try held.prepareAction(file);
        return file;
    }

    fn adoptOversized(held: *HeldFrontend) !std.Io.File {
        const file = try held.tmp.dir.createFile(std.testing.io, "action", .{ .read = true });
        errdefer file.close(std.testing.io);
        const lines: [256][16]u8 = @splat("preview line   \n".*);
        const block = std.mem.asBytes(&lines);
        var offset: usize = 0;
        while (offset < viewport.capacity) : (offset += block.len) try file.writePositionalAll(std.testing.io, block, offset);
        try file.writePositionalAll(std.testing.io, "x", viewport.capacity);
        try held.prepareAction(file);
        return file;
    }

    fn prepareAction(held: *HeldFrontend, file: std.Io.File) !void {
        held.self.files.action = file;
        held.self.app_consent.apply(.{ .prepared = 0xa });
        try held.observeAction(0xa);
        try held.settle();
    }
};

test "App Session request overflow opens in place with a continuation click" {
    for ([_]struct { size: vxfw.MaxSize, typing: bool }{
        .{ .size = .{ .width = 46, .height = 30 }, .typing = true },
        .{ .size = .{ .width = 140, .height = 40 }, .typing = false },
    }) |case| {
        const typing = case.typing;
        const held = try HeldFrontend.create();
        defer held.destroy();
        held.size = case.size;
        const file = try held.adopt(40);
        defer file.close(std.testing.io);
        const initial = try held.shown();
        try std.testing.expect(std.mem.indexOf(u8, initial, "Allow once") != null);
        try std.testing.expect(std.mem.indexOf(u8, initial, "Deny") != null);
        if (typing) try held.keys("kept draft");
        const before = try held.shown();
        if (typing) try std.testing.expect(std.mem.indexOf(u8, before, "kept draft") != null);
        try std.testing.expect(std.mem.indexOf(u8, before, "shift+") == null);
        const expected = if (case.size.height.? == 30) "┄ 14 more lines" else "┄ 4 more lines";
        try std.testing.expect(std.mem.indexOf(u8, before, expected) != null);
        try std.testing.expect(std.mem.indexOf(u8, before, "row 039") == null);
        try std.testing.expectEqual(.action, held.screen.view);
        var ctx = held.context();
        const preview = &held.self.app_preview;
        const row: i16 = @intCast(preview.drawn.height);
        _ = try held.draw();
        for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| {
            try preview.widget().handleEvent(&ctx, .{ .mouse = .{ .col = 2, .row = row, .button = .left, .mods = .{}, .type = kind } });
        }
        const opened = try held.shown();
        try std.testing.expect(std.mem.indexOf(u8, opened, "row 039") != null);
        try std.testing.expect(std.mem.indexOf(u8, opened, "more lines") == null);
        if (typing) try std.testing.expect(std.mem.indexOf(u8, opened, "kept draft") != null);
        try std.testing.expectEqual(.action, held.screen.view);
        try std.testing.expectEqual(@as(?u64, 0xa), held.self.app_consent.actionId());
        try std.testing.expectEqualStrings(if (typing) "kept draft" else "", held.self.input.composition().bytes);
        try held.keys("\x1b[5~\x1b[5~\x1b[5~\x1b[5~");
        try std.testing.expect(std.mem.indexOf(u8, try held.shown(), "row 000") != null);
    }
}

test "App Session draws with the width method its Overview currently reports, not the one it attached with" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    for ([_]vaxis.gwidth.Method{ .unicode, .wcwidth, .no_zwj, .unicode }) |method| {
        errdefer std.debug.print("method={s}\n", .{@tagName(method)});
        held.caps.width = method;
        _ = try held.draw();
        try std.testing.expectEqual(method, held.screen.vx.caps.unicode);
        try std.testing.expectEqual(method, held.screen.vx.screen.width_method);
        try std.testing.expectEqual(method, held.screen.browsing.width_method);
    }
}

test "App Session binds the hover role to every widget it owns with a hover style at every depth" {
    for ([_]Caps.Depth{ .direct, .indexed, .none }) |depth| {
        errdefer std.debug.print("depth={s}\n", .{@tagName(depth)});
        const held = try HeldFrontend.withEmptySkills();
        defer held.destroy();
        held.caps = .{ .depth = depth };
        try held.keys("/c");
        _ = try held.draw();
        try std.testing.expect(held.self.menu.shown != null);
        const role = style.of(held.caps, .{ .background = .hover });
        var bound: usize = 0;
        const info = @typeInfo(Self).@"struct";
        inline for (info.field_names, info.field_types) |name, Field| {
            if (@typeInfo(Field) == .@"struct" and @hasField(Field, "hover_style")) {
                errdefer std.debug.print("field={s}\n", .{name});
                try std.testing.expectEqualDeep(role, @field(held.self, name).hover_style);
                bound += 1;
            }
        }
        try std.testing.expectEqualDeep(role, held.self.app_content.look.hover_style);
        try std.testing.expectEqualDeep(role, held.self.app_preview.look.hover_style);
        try std.testing.expectEqualDeep(role, held.self.app_document.look.hover_style);
        try std.testing.expectEqualDeep(role, held.self.app_card.look.hover_style);
        bound += 4;
        try std.testing.expectEqual(5, bound);
    }
}

test "App Session fitting request has no overflow state" {
    for ([_]vxfw.MaxSize{ .{ .width = 46, .height = 30 }, .{ .width = 140, .height = 40 } }) |size| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        held.size = size;
        const file = try held.adopt(3);
        defer file.close(std.testing.io);
        const before = try std.testing.allocator.dupe(u8, try held.shown());
        defer std.testing.allocator.free(before);
        try std.testing.expect(std.mem.indexOf(u8, before, "Allow once") != null);
        try std.testing.expect(std.mem.indexOf(u8, before, "Deny") != null);
        try std.testing.expect(std.mem.indexOf(u8, before, "row 002") != null);
        try std.testing.expect(std.mem.indexOf(u8, before, "more lines") == null);
        try std.testing.expectEqual(null, held.self.app_preview.continuation());
    }
}

test "a held frontend stops a read still running and joins it before it is freed" {
    const Worker = struct {
        var stopped: std.atomic.Value(bool) = .init(false);
        fn read(_: *anyopaque, task: *Task) !void {
            while (!task.cancellation.stopped.load(.acquire)) std.Thread.yield() catch {};
            stopped.store(true, .release);
            return error.Cancelled;
        }
    };
    const held = try HeldFrontend.create();
    try held.self.launchWith(&held.self.job, Worker.read);
    held.destroy();
    try std.testing.expect(Worker.stopped.load(.acquire));
}

const ScreenPoint = struct { row: i16, col: i16 };

fn screenTextPoint(surface: vxfw.Surface, text: []const u8, row: i32, col: i32) ?ScreenPoint {
    const width: usize = surface.size.width;
    const height: usize = surface.size.height;
    if (surface.buffer.len == width * height and text.len <= width) {
        for (0..height) |y| for (0..width - text.len + 1) |x| {
            for (text, 0..) |byte, offset| {
                const cell = surface.buffer[y * width + x + offset];
                if (cell.char.grapheme.len != 1 or cell.char.grapheme[0] != byte) break;
            } else return .{ .row = @intCast(row + @as(i32, @intCast(y))), .col = @intCast(col + @as(i32, @intCast(x))) };
        };
    }
    for (surface.children) |child| if (screenTextPoint(child.surface, text, row + @as(i32, @intCast(child.origin.row)), col + @as(i32, @intCast(child.origin.col)))) |point| return point;
    return null;
}

test "whole message source queues the drawn Activity across a redraw" {
    const Clock = struct {
        fn now(_: ?*anyopaque, _: std.Io.Clock) std.Io.Timestamp {
            return .fromNanoseconds(0);
        }
    };
    var vtable = std.testing.io.vtable.*;
    vtable.now = Clock.now;
    const Pointer = @import("testing/app_events.zig");
    const T = TerminalText;
    for ([_]struct { bytes: []const u8, text: []const u8 }{
        .{ .bytes = T.user_message_on ++ T.body_on ++ "User message" ++ T.body_off ++ "\n" ++ T.user_message_off, .text = "User message" },
        .{ .bytes = T.body_on ++ "Assistant answer" ++ T.body_off ++ "\n", .text = "Assistant answer" },
        .{ .bytes = "Received message from Reviewer\n" ++ T.body_on ++ "Peer message" ++ T.body_off ++ "\n", .text = "Peer message" },
    }) |message| {
        for ([_]bool{ false, true }) |starts_shown| {
            const held = try HeldFrontend.create();
            defer held.destroy();
            held.size = .{ .width = 140, .height = 25 };
            try seedFeed(held.screen, message.bytes);
            held.screen.feed.entries[0].has_source = true;
            var ctx = held.context();
            ctx.io.vtable = &vtable;
            const arena = held.arena.allocator();
            if (starts_shown) held.self.app_content.select(held.screen.feed.spot(null, .newest).?);
            for (0..3) |click| {
                const frame = try held.root.widget().draw(.{ .arena = arena, .cell_arena = arena, .min = .{}, .max = held.size, .cell_size = .{} });
                const at = screenTextPoint(frame, message.text, 0, 0) orelse return error.MissingMessageCell;
                for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| try Pointer.mouse(&ctx, frame, .{ .col = at.col, .row = at.row, .button = .left, .type = kind, .mods = .{} });
                try std.testing.expectEqual(0, clipboardCount(&ctx));
                try std.testing.expectEqual(click != 0, !held.self.pending.admitsCommand());
            }
            const queued = held.self.pending.takeCopy().?;
            try std.testing.expectEqualDeep(held.screen.feed.entries[0].key, queued.key);
            try std.testing.expect(!held.self.app_content.reveal.done());
        }
    }
}

fn clipboardCount(ctx: *const vxfw.EventContext) usize {
    var count: usize = 0;
    for (ctx.cmds.items) |command| {
        if (command == .copy_to_clipboard) count += 1;
    }
    return count;
}

fn lastClipboard(ctx: *const vxfw.EventContext) ?[]const u8 {
    for (ctx.cmds.items) |command| {
        if (command == .copy_to_clipboard) return command.copy_to_clipboard;
    }
    return null;
}

test "SUI-143 SessionFrontend selection routes Root targets while links and quotes keep their own gestures" {
    const Pointer = @import("testing/app_events.zig");
    const Actions = struct {
        frontend: *Self,
        opened: usize = 0,
        uri: [128]u8 = undefined,
        uri_len: usize = 0,
        quotes: usize = 0,
        quote: [128]u8 = undefined,
        quote_len: usize = 0,

        fn external(raw: *anyopaque, _: *vxfw.EventContext, uri: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.opened += 1;
            @memcpy(self.uri[0..uri.len], uri);
            self.uri_len = uri.len;
        }
        fn notice(_: *anyopaque, _: *vxfw.EventContext, _: []const u8) !void {}
        fn scrollNoop(_: *anyopaque, _: *vxfw.EventContext, _: bool) !void {}
        fn quoteBegin(raw: *anyopaque) ?Input.Insertion {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return self.frontend.input.insertionTarget();
        }
        fn quoteInsert(raw: *anyopaque, _: *vxfw.EventContext, _: Input.Insertion, body: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.quotes += 1;
            @memcpy(self.quote[0..body.len], body);
            self.quote_len = body.len;
        }
        fn handler(self: *@This()) FeedView.Handler {
            return .{ .userdata = self, .on_external = external, .on_notice = notice, .on_scroll = scrollNoop, .quote = .{ .begin = quoteBegin, .insert = quoteInsert } };
        }
    };
    const FocusPath = struct {
        fn deliver(held: *HeldFrontend, ctx: *vxfw.EventContext, event: vxfw.Event) !void {
            const field = held.root.input.field;
            ctx.consume_event = false;
            ctx.phase = .capturing;
            try held.root.widget().captureEvent(ctx, event);
            try std.testing.expect(!ctx.consume_event);
            try std.testing.expectEqual(field, held.root.input.field);
            try std.testing.expect(held.root.input.mainFocused());
            try held.self.widget().captureEvent(ctx, event);
            try std.testing.expect(!ctx.consume_event);
            try std.testing.expectEqual(field, held.root.input.field);
            try std.testing.expect(held.root.input.mainFocused());
            ctx.phase = .at_target;
            try held.self.app_input.composer.widget().handleEvent(ctx, event);
            try std.testing.expectEqual(field, held.root.input.field);
            try std.testing.expect(held.root.input.mainFocused());
        }
    };

    const held = try HeldFrontend.create();
    defer held.destroy();
    held.size = .{ .width = 140, .height = 25 };
    const url = "https://example.com/selection";
    const link = TerminalText.link_open ++ url ++ TerminalText.link_end ++ "LinkText" ++ TerminalText.link_close;
    const shown = TerminalText.user_message_on ++ TerminalText.body_on ++ "UserAlpha" ++ TerminalText.body_off ++ TerminalText.user_message_off ++
        "\n" ++ TerminalText.body_on ++ link ++ TerminalText.body_off ++ "\n";
    try seedFeed(held.screen, shown);
    var actions: Actions = .{ .frontend = &held.self };
    held.self.app_content.handler = actions.handler();
    const frame = try held.root.widget().draw(.{ .arena = held.arena.allocator(), .cell_arena = held.arena.allocator(), .min = .{}, .max = held.size, .cell_size = .{} });
    const user = screenTextPoint(frame, "UserAlpha", 0, 0) orelse return error.MissingUserCell;
    const web = screenTextPoint(frame, "LinkText", 0, 0) orelse return error.MissingLinkCell;
    try std.testing.expectEqual(@import("app_input.zig").Field.input, held.root.input.field);
    try std.testing.expect(held.root.input.mainFocused());
    var ctx = held.context();

    try Pointer.mouse(&ctx, frame, .{ .col = user.col + 4, .row = user.row, .button = .left, .type = .press, .mods = .{} });
    try held.self.app_content.widget().handleEvent(&ctx, .mouse_leave);
    try Pointer.mouse(&ctx, frame, .{ .col = 40, .row = user.row, .button = .left, .type = .release, .mods = .{} });
    try std.testing.expectEqual(@as(usize, 1), clipboardCount(&ctx));
    try std.testing.expectEqualStrings("UserA", lastClipboard(&ctx).?);
    try std.testing.expectEqual(@as(usize, 0), actions.opened);

    ctx.cmds.clearRetainingCapacity();
    try Pointer.mouse(&ctx, frame, .{ .col = web.col, .row = web.row, .button = .left, .type = .press, .mods = .{} });
    try Pointer.mouse(&ctx, frame, .{ .col = web.col, .row = web.row, .button = .left, .type = .release, .mods = .{} });
    try std.testing.expectEqual(@as(usize, 1), actions.opened);
    try std.testing.expectEqualStrings(url, actions.uri[0..actions.uri_len]);
    try std.testing.expectEqual(@as(usize, 0), clipboardCount(&ctx));

    try Pointer.mouse(&ctx, frame, .{ .col = web.col, .row = web.row, .button = .left, .type = .press, .mods = .{} });
    try FocusPath.deliver(held, &ctx, .focus_in);
    try std.testing.expect(held.self.app_content.selectionHeld());
    try FocusPath.deliver(held, &ctx, .focus_out);
    try std.testing.expect(!held.self.app_content.selectionHeld());
    try FocusPath.deliver(held, &ctx, .focus_in);
    try Pointer.mouse(&ctx, frame, .{ .col = web.col, .row = web.row, .button = .left, .type = .release, .mods = .{} });
    try std.testing.expectEqual(@as(usize, 1), actions.opened);
    try std.testing.expectEqual(@as(usize, 0), clipboardCount(&ctx));

    try Pointer.mouse(&ctx, frame, .{ .col = user.col + 4, .row = user.row, .button = .left, .type = .press, .mods = .{ .alt = true } });
    try Pointer.mouse(&ctx, frame, .{ .col = user.col + 5, .row = user.row, .button = .left, .type = .drag, .mods = .{} });
    try Pointer.mouse(&ctx, frame, .{ .col = user.col + 5, .row = user.row, .button = .left, .type = .release, .mods = .{} });
    try std.testing.expectEqual(@as(usize, 1), actions.quotes);
    try std.testing.expectEqual(@as(usize, 0), clipboardCount(&ctx));

    const peer = TerminalText.link_open ++ TerminalText.session_link ++ "k7m2qx" ++ TerminalText.link_end ++ "Plan" ++ TerminalText.link_close;
    for ([_][]const u8{TerminalText.body_on ++ peer ++ TerminalText.body_off}) |content| {
        const document = try HeldFrontend.create();
        defer document.destroy();
        document.size = .{ .width = 140, .height = 25 };
        document.self.app_hooks.on_open = HeldFrontend.recordPeerOpen;
        try document.screen.browsing.append(content);
        try document.screen.browsing.prepare();
        document.screen.view = .inspection;
        const document_frame = try document.root.widget().draw(.{ .arena = document.arena.allocator(), .cell_arena = document.arena.allocator(), .min = .{}, .max = document.size, .cell_size = .{} });
        const document_link = screenTextPoint(document_frame, "Plan", 0, 0) orelse return error.MissingDocumentLink;
        var document_ctx = document.context();
        try Pointer.mouse(&document_ctx, document_frame, .{ .col = document_link.col, .row = document_link.row, .button = .left, .type = .press, .mods = .{} });
        try FocusPath.deliver(document, &document_ctx, .focus_in);
        try std.testing.expect(document.self.app_document.dragging());
        try FocusPath.deliver(document, &document_ctx, .focus_out);
        try std.testing.expect(!document.self.app_document.dragging());
        try FocusPath.deliver(document, &document_ctx, .focus_in);
        try Pointer.mouse(&document_ctx, document_frame, .{ .col = document_link.col, .row = document_link.row, .button = .left, .type = .release, .mods = .{} });
        try std.testing.expectEqual(@as(usize, 0), document.peer_opened);
        try Pointer.mouse(&document_ctx, document_frame, .{ .col = document_link.col, .row = document_link.row, .button = .left, .type = .press, .mods = .{} });
        try Pointer.mouse(&document_ctx, document_frame, .{ .col = document_link.col, .row = document_link.row, .button = .left, .type = .release, .mods = .{} });
        try std.testing.expectEqual(@as(usize, 1), document.peer_opened);
        try std.testing.expectEqualStrings("k7m2qx", &document.peer_id);
    }
}

test "SUI-197 SessionFrontend uses the same release endpoint for copy and quote across feed edges" {
    for (std.enums.values(DragEndpointPath)) |path| try dragEndpointWitness(path);
}

const DragEndpointPath = enum { inside, release_outside };

fn dragEndpointWitness(path: DragEndpointPath) !void {
    const Pointer = @import("testing/app_events.zig");
    const Reports = struct {
        fn send(ctx: *vxfw.EventContext, frame: vxfw.Surface, code: u8, point: ScreenPoint, suffix: u8) !void {
            var buffer: [32]u8 = undefined;
            const bytes = try std.fmt.bufPrint(&buffer, "\x1b[<{d};{d};{d}{c}", .{ code, point.col + 1, point.row + 1, suffix });
            var parser: vaxis.Parser = .{};
            const parsed = try parser.parse(bytes, null);
            try std.testing.expectEqual(bytes.len, parsed.n);
            try Pointer.mouse(ctx, frame, parsed.event.?.mouse);
        }
    };
    for ([_]bool{ false, true }) |alt| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        held.size = .{ .width = 140, .height = 25 };
        try seedFeed(held.screen, TerminalText.body_on ++ "abcdef\n" ++ TerminalText.body_off);
        _ = held.self.input.append("leftRIGHT");
        held.self.input.editor().setCursor(4);
        const frame = try held.root.widget().draw(.{ .arena = held.arena.allocator(), .cell_arena = held.arena.allocator(), .min = .{}, .max = held.size, .cell_size = .{} });
        const start = screenTextPoint(frame, "abcdef", 0, 0) orelse return error.MissingDragText;
        const last_motion: ScreenPoint = .{ .row = start.row, .col = start.col + 2 };
        const release: ScreenPoint = .{
            .row = start.row,
            .col = if (path == .release_outside) Root.list_width else start.col + 4,
        };
        var ctx = held.context();

        const press: ScreenPoint = if (path == .release_outside) .{ .row = start.row, .col = start.col + 4 } else start;
        try Reports.send(&ctx, frame, if (alt) 8 else 0, press, 'M');
        try std.testing.expect(held.self.feedState().selection_held);
        try std.testing.expect(!held.self.app_content.dragging());
        try Reports.send(&ctx, frame, 32, last_motion, 'M');
        try std.testing.expect(held.self.feedState().selection_held);
        try std.testing.expect(held.self.app_content.dragging());
        try std.testing.expectEqualStrings("leftRIGHT", held.self.input.composition().bytes);
        try std.testing.expectEqual(@as(usize, 0), clipboardCount(&ctx));

        if (path == .release_outside) {
            try held.self.app_content.widget().handleEvent(&ctx, .mouse_leave);
            try Reports.send(&ctx, frame, 32, .{ .row = start.row, .col = Root.list_width }, 'M');
            try std.testing.expect(held.self.app_content.dragging());
            try std.testing.expect(held.self.feedState().selection_held);
        }

        try Reports.send(&ctx, frame, 0, release, 'm');
        try std.testing.expect(!held.self.feedState().selection_held);
        try std.testing.expect(!held.self.app_content.dragging());
        try std.testing.expectEqual(@as(usize, if (alt) 0 else 1), clipboardCount(&ctx));
        if (!alt) try std.testing.expectEqualStrings("abcde", lastClipboard(&ctx).?);
        const expected_draft = if (alt) "left\n\n> abcde\nRIGHT" else "leftRIGHT";
        try std.testing.expectEqualStrings(expected_draft, held.self.input.composition().bytes);
        try std.testing.expectEqual(@as(usize, if (alt) "left\n\n> abcde\n".len else 4), held.self.input.composition().cursor);
        try std.testing.expect(!held.self.input.lent());
        try std.testing.expectEqual(null, held.self.submission.core.intent);

        try Reports.send(&ctx, frame, 0, release, 'm');
        try std.testing.expectEqual(@as(usize, if (alt) 0 else 1), clipboardCount(&ctx));
        try std.testing.expectEqualStrings(expected_draft, held.self.input.composition().bytes);
    }
}

test "SUI-144 SessionFrontend cancels copy selection when its feed context is covered" {
    const Pointer = @import("testing/app_events.zig");
    const Context = enum { consent, paste, focus, resize };
    const Gesture = enum { press, drag };
    const contexts = std.enums.values(Context);
    const gestures = std.enums.values(Gesture);
    for (contexts) |context| for (gestures) |gesture| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        const initial_width: u16 = if (context == .focus) 140 else 46;
        held.size = .{ .width = initial_width, .height = 30 };
        const text = TerminalText.user_message_on ++ "UserAlpha" ++ TerminalText.user_message_off;
        try seedFeed(held.screen, text);
        const frame = try held.root.widget().draw(.{ .arena = held.arena.allocator(), .cell_arena = held.arena.allocator(), .min = .{}, .max = held.size, .cell_size = .{} });
        const user = screenTextPoint(frame, "UserAlpha", 0, 0) orelse return error.MissingUserCell;
        var ctx = held.context();
        try Pointer.mouse(&ctx, frame, .{ .col = user.col + 4, .row = user.row, .button = .left, .type = .press, .mods = .{} });
        if (gesture == .drag) try Pointer.mouse(&ctx, frame, .{ .col = user.col + 5, .row = user.row, .button = .left, .type = .drag, .mods = .{} });
        try std.testing.expect(held.self.app_content.capturesSelection());

        switch (context) {
            .consent => {
                held.self.app_consent.apply(.{ .adopt = .{ .action = 41, .complete = true } });
            },
            .paste => held.root.input.paste = .forwarding,
            .focus => {
                try std.testing.expect(try held.root.focusList(&ctx));
                try std.testing.expect(!held.self.app_content.selectionHeld());
            },
            .resize => {
                held.size.width = (held.size.width orelse 0) + 1;
                _ = try held.self.widget().draw(.{ .arena = held.arena.allocator(), .cell_arena = held.arena.allocator(), .min = .{}, .max = held.size, .cell_size = .{} });
            },
        }

        if ((gesture == .press and context != .focus) or context == .resize) {
            _ = try held.self.widget().draw(.{ .arena = held.arena.allocator(), .cell_arena = held.arena.allocator(), .min = .{}, .max = held.size, .cell_size = .{} });
        }
        ctx.consume_event = false;
        try held.self.widget().captureEvent(&ctx, .{ .mouse = .{ .col = user.col, .row = user.row, .button = .left, .type = .release, .mods = .{} } });
        try std.testing.expect(ctx.consume_event);
        try std.testing.expect(!held.self.app_content.dragging());
        try std.testing.expect(!held.self.app_content.selectionHeld());
        try std.testing.expectEqual(@as(usize, 0), clipboardCount(&ctx));

        held.self.app_consent.apply(.withdraw);
        held.root.input.area = .main;
        held.root.input.paste = .idle;
        held.size = .{ .width = 46, .height = 30 };
        try held.frame();
        try std.testing.expect(!held.self.app_content.dragging());
    };
}

test "Session deadlines advance only the live document surface and expire hidden copy confirmation" {
    const Probe = struct {
        scrolls: usize = 0,

        fn scroll(raw: *anyopaque, _: *vxfw.EventContext, _: bool) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.scrolls += 1;
        }
    };
    const Case = enum { document, preview, settings, replacement, departure };
    for (std.enums.values(Case)) |case| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        var probe: Probe = .{};
        const view = if (case == .document) &self.app_document else &self.app_preview;
        view.handler.?.userdata = &probe;
        view.handler.?.on_scroll = Probe.scroll;
        held.screen.view = if (case == .document) .inspection else .action;
        if (case != .document) {
            self.app_consent.apply(.{ .adopt = .{ .action = 41, .complete = true } });
        }
        try held.screen.browsing.append("first\nsecond\nthird\n");
        try held.screen.browsing.prepare();
        _ = try held.draw();
        var ctx = held.context();
        try view.widget().handleEvent(&ctx, .{ .mouse = .{ .col = 0, .row = 1, .button = .left, .type = .press, .mods = .{} } });
        try view.widget().handleEvent(&ctx, .{ .mouse = .{ .col = 0, .row = 0, .button = .left, .type = .drag, .mods = .{} } });
        const due = view.edgeScrollDeadline().?;
        self.app_content.reveal = .{ .mark = .{ .copied = .{ .key = .{ .position = 1 }, .until_ms = due } } };
        switch (case) {
            .document, .preview => {},
            .settings => held.root.input.layer = .settings,
            .replacement => held.screen.browsing.clear(),
            .departure => self.presence = .{ .leaving = .returned },
        }
        try self.advanceViews(&ctx, due - 1);
        try std.testing.expectEqual(@as(usize, 0), probe.scrolls);
        try std.testing.expect(self.app_content.reveal.done());
        try self.advanceViews(&ctx, due);
        try self.advanceViews(&ctx, due);
        try std.testing.expectEqual(@as(usize, if (case == .document or case == .preview) 1 else 0), probe.scrolls);
        try std.testing.expectEqual(case == .departure, self.app_content.reveal.done());
        if (case == .settings) {
            held.root.input.layer = .main;
            try self.advanceViews(&ctx, due + 50);
            try std.testing.expectEqual(@as(usize, 0), probe.scrolls);
        }
        try std.testing.expectEqual(@as(usize, 0), ctx.cmds.items.len);
    }
}

var bar_shown: [2048]u8 = undefined;

fn barShows(held: *HeldFrontend) ![]const u8 {
    _ = try held.draw();
    const said = held.self.chrome.status.bar.notice orelse return held.self.chrome.state.text;
    return std.fmt.bufPrint(&bar_shown, "{s}{s}", .{ said.sign(), said.words });
}

fn departHeld(held: *HeldFrontend) !void {
    held.self.presence = .{ .leaving = .returned };
    var ctx = held.context();
    try held.self.depart(&ctx);
}

const RowWorkers = struct {
    var release: std.atomic.Value(bool) = .init(false);
    fn ok(_: *anyopaque, _: *Task) !void {}
    fn fail(_: *anyopaque, _: *Task) !void {
        return error.TestWorkerFailed;
    }
    fn cancelled(_: *anyopaque, _: *Task) !void {
        return error.Cancelled;
    }
    fn untilReleased(_: *anyopaque, _: *Task) !void {
        while (!release.load(.acquire)) std.Thread.yield() catch {};
    }
};

const forward_page: FeedPolicy.Page = .{ .direction = .forward, .kinds = .visible, .started_from = null, .from = null };

fn readOf(self: *Self, phase: ReadPhase) reads.Read {
    const key = feed_window.Key.init(1, 0);
    return switch (phase) {
        .activity => self.activityRead(),
        .permission => self.scheduledRead(.permission, null),
        .fill => self.scheduledRead(.fill_below, FeedPolicy.request(.fill_below, self.feedState())),
        .tool => .{ .tool = .{ .tool = .{ .key = key, .open = true } } },
        .images => .{ .images = .{ .key = key, .inserted = 0 } },
        .recall => .{ .recall = .{ .from = null, .older = true, .revision = 0 } },
        .hint => .{ .hint = .{ .position = 1, .content = .unavailable } },
        .inspection => .{ .inspection = .{ .command = .{} } },
    };
}

fn armActivityRead(held: *HeldFrontend) void {
    const page = FeedPolicy.request(.scan, held.self.feedState());
    held.self.job.request.read = held.self.scheduledRead(.scan, page);
    held.self.job.result.page = page;
}

fn awaitReader(held: *HeldFrontend) !void {
    try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), &held.self.reader, struct {
        fn done(reader: *Task) bool {
            return reader.completed();
        }
    }.done);
}

fn startReader(held: *HeldFrontend, worker: Task.Run) !void {
    try held.self.launchWith(&held.self.job, worker);
    try awaitReader(held);
}

fn finishReader(held: *HeldFrontend, ctx: *vxfw.EventContext, worker: Task.Run) !void {
    try startReader(held, worker);
    try held.deliver(ctx, .tick);
}

fn settleFollowUps(held: *HeldFrontend) !void {
    var scratch = held.context();
    var settled: usize = 0;
    while (held.self.reader.thread != null) : (settled += 1) {
        if (settled == 8) return error.TestUnexpectedResult;
        try awaitReader(held);
        try held.deliver(&scratch, .tick);
    }
}

test "SUI-232 a Session frame is requested exactly when input was handled or a worker result reached the screen" {
    const Pointer = @import("testing/app_events.zig");
    const Row = enum {
        typed_key,
        paste_start,
        wheel_down,
        idle_tick,
        shown_notice_tick,
        focus_out_without_selection,
        drag_scroll_up,
        reader_completed,
        reader_failed,
        reader_cancelled,
        reader_cancelled_on_wake,
        interrupted_on_wake,
        reader_pending,
        idle_worker,
        admission_settled,
        skill_result,
        focus_loss_with_selection,
    };
    const today = std.EnumArray(Row, bool).init(.{
        .typed_key = true,
        .paste_start = true,
        .wheel_down = true,
        .idle_tick = false,
        .shown_notice_tick = true,
        .focus_out_without_selection = false,
        .drag_scroll_up = true,
        .reader_completed = true,
        .reader_failed = true,
        .reader_cancelled = false,
        .reader_cancelled_on_wake = false,
        .interrupted_on_wake = false,
        .reader_pending = false,
        .idle_worker = false,
        .admission_settled = true,
        .skill_result = true,
        .focus_loss_with_selection = true,
    });
    for (std.enums.values(Row)) |row| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        _ = try held.draw();
        var ctx = held.context();
        ctx.redraw = false;
        var parser: vaxis.Parser = .{};
        switch (row) {
            .typed_key => try held.deliver(&ctx, .{ .key_press = .{ .codepoint = 'a', .text = "a" } }),
            .paste_start => try held.deliver(&ctx, .paste_start),
            .wheel_down => {
                const parsed = try parser.parse("\x1b[<65;1;1M", null);
                try held.deliver(&ctx, .{ .mouse = parsed.event.?.mouse });
            },
            .idle_tick => try held.deliver(&ctx, .tick),
            .shown_notice_tick => {
                held.self.notice.update(.{ .post = Say.attention("Test notice") });
                try held.deliver(&ctx, .tick);
            },
            .focus_out_without_selection => try held.deliver(&ctx, .focus_out),
            .drag_scroll_up => try appDragScroll(&held.self, &ctx, true),
            .reader_completed => {
                armActivityRead(held);
                try finishReader(held, &ctx, RowWorkers.ok);
            },
            .reader_failed => {
                armActivityRead(held);
                held.self.job.request.read = readOf(&held.self, .fill);
                try finishReader(held, &ctx, RowWorkers.fail);
            },
            .reader_cancelled => {
                armActivityRead(held);
                try startReader(held, RowWorkers.cancelled);
                held.deliver(&ctx, .tick) catch |err| try std.testing.expectEqual(error.Cancelled, err);
            },
            .reader_cancelled_on_wake => {
                armActivityRead(held);
                try startReader(held, RowWorkers.cancelled);
                try std.testing.expectError(error.Cancelled, held.self.readerWake(&ctx));
                try held.self.readerWake(&ctx);
            },
            .interrupted_on_wake => {
                armActivityRead(held);
                try startReader(held, RowWorkers.ok);
                held.interrupted.requestStop();
                try held.self.readerWake(&ctx);
                try std.testing.expect(held.self.reader.thread != null);
            },
            .reader_pending => {
                armActivityRead(held);
                RowWorkers.release.store(false, .release);
                try held.self.launchWith(&held.self.job, RowWorkers.untilReleased);
                try held.deliver(&ctx, .tick);
                RowWorkers.release.store(true, .release);
                var scratch = held.context();
                try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), &held.self.reader, struct {
                    fn done(reader: *Task) bool {
                        return reader.completed();
                    }
                }.done);
                try held.deliver(&scratch, .tick);
            },
            .idle_worker => {
                held.pacing = .linked;
                armActivityRead(held);
                try finishReader(held, &ctx, RowWorkers.ok);
                try settleFollowUps(held);
                ctx.redraw = false;
                try held.deliver(&ctx, .tick);
            },
            .admission_settled => {
                try held.keys("hi\r");
                try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), &held.self.submission, struct {
                    fn done(owner: *Submission) bool {
                        return owner.task.completed();
                    }
                }.done);
                ctx.redraw = false;
                try held.deliver(&ctx, .tick);
            },
            .skill_result => {
                try held.self.skill_task.start(std.testing.io, &held.self.skill_job, RowWorkers.fail);
                try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), &held.self.skill_task, struct {
                    fn done(task: *Task) bool {
                        return task.completed();
                    }
                }.done);
                try held.deliver(&ctx, .tick);
            },
            .focus_loss_with_selection => {
                const text = TerminalText.user_message_on ++ "UserAlpha" ++ TerminalText.user_message_off;
                try seedFeed(held.screen, text);
                const frame = try held.draw();
                const user = screenTextPoint(frame, "UserAlpha", 0, 0) orelse return error.MissingUserCell;
                try Pointer.mouse(&ctx, frame, .{ .col = user.col + 4, .row = user.row, .button = .left, .type = .press, .mods = .{} });
                try std.testing.expect(held.self.app_content.capturesSelection());
                ctx.redraw = false;
                try held.deliver(&ctx, .focus_out);
            },
        }
        if (ctx.redraw != today.get(row)) {
            std.debug.print("SUI-232 row {s}: redraw {}, expected {}\n", .{ @tagName(row), ctx.redraw, today.get(row) });
            return error.TestUnexpectedResult;
        }
    }
}

test "unbound chat input posts no notice and redraws" {
    for ([_][]const u8{ "", "abc" }) |draft| {
        for ([_]bool{ false, true }) |notice_present| {
            const held = try HeldFrontend.create();
            defer held.destroy();
            try held.keys(draft);
            if (notice_present) held.self.notice.update(.{ .show = .{ .say = Say.quiet("existing"), .now_ms = held.self.nowMs() } });
            var parser: vaxis.Parser = .{};
            const parsed = try parser.parse("\x1bx", null);
            var ctx = held.context();
            ctx.redraw = false;
            try held.deliver(&ctx, .{ .key_press = parsed.event.?.key_press });
            try std.testing.expect(ctx.redraw);
            try std.testing.expectEqualStrings(draft, held.self.input.composition().bytes);
            try std.testing.expect(held.self.notice.current(held.self.nowMs()) == null);
        }
    }
}

test "App Session draft storage still guards pending originals Actions and commands" {
    for ([_]enum { original, action, command }{ .original, .action, .command }) |pending| {
        var drafts: session_drafts.Drafts = .{};
        defer drafts.deinit(std.testing.allocator);
        const a = try HeldFrontend.createWithDrafts("aaaaaa", &drafts);
        defer a.destroy();
        try a.keys("kept");
        switch (pending) {
            .original => {
                a.self.submission.core.intent = .{ .decision = .{ .action = 1, .choice = .deny } };
                a.self.submission.core.progress.state = .submitting;
            },
            .action => a.self.chat.live.work.first_action = 1,
            .command => a.self.chat.inspection.busy = true,
        }
        defer {
            a.self.submission.core.intent = null;
            a.self.chat.live.work.first_action = null;
            a.self.chat.inspection.update(.ended);
        }
        var ctx = a.context();
        try a.self.openPeer(&ctx, "bbbbbb");
        try std.testing.expect(a.left == null);
        try std.testing.expectEqualStrings("kept", a.self.input.composition().bytes);
        try std.testing.expect(drafts.take(std.testing.allocator, "aaaaaa") == null);
    }
}

test "App Session draft save failure retains the active text and does not leave" {
    var drafts: session_drafts.Drafts = .{};
    defer drafts.deinit(std.testing.allocator);
    const a = try HeldFrontend.createWithDrafts("aaaaaa", &drafts);
    defer a.destroy();
    try a.keys("kept\x1b[D");
    var space: [0]u8 = .{};
    var failing: std.heap.FixedBufferAllocator = .init(&space);
    a.self.init.gpa = failing.allocator();
    defer a.self.init.gpa = std.testing.allocator;
    try std.testing.expectError(error.OutOfMemory, departHeld(a));
    try std.testing.expect(a.left == null);
    try std.testing.expectEqualStrings("kept", a.self.input.composition().bytes);
    try std.testing.expectEqual(@as(usize, 3), a.self.input.composition().cursor);
    try std.testing.expect(drafts.take(std.testing.allocator, "aaaaaa") == null);
}

test "App Session draft handoff preserves overflow-rejected and malformed-rejected input" {
    const gpa = std.testing.allocator;
    const full = try gpa.alloc(u8, Input.capacity);
    defer gpa.free(full);
    @memset(full, 'x');
    const cases = [_]struct { bytes: []const u8, rejected: keymap.Refusal }{
        .{ .bytes = full, .rejected = .overflow },
        .{ .bytes = "first\nαbeta", .rejected = .invalid },
        .{ .bytes = "", .rejected = .invalid },
    };
    for (cases) |case| {
        var drafts: session_drafts.Drafts = .{};
        defer drafts.deinit(gpa);
        const cursor = case.bytes.len - @min(case.bytes.len, 2);
        {
            const a = try HeldFrontend.createWithDrafts("aaaaaa", &drafts);
            defer a.destroy();
            try a.keys(case.bytes);
            if (case.bytes.len != 0) try a.keys("\x1b[D\x1b[D");
            try a.keys(if (case.rejected == .overflow) "x" else "\xff");
            try std.testing.expectEqualStrings(case.bytes, a.self.input.composition().bytes);
            try std.testing.expectEqual(cursor, a.self.input.composition().cursor);
            try std.testing.expectEqual(@as(?keymap.Refusal, case.rejected), a.self.input.snapshot().rejected);
            try departHeld(a);
            try std.testing.expectEqual(Outcome.returned, a.left.?);
        }
        {
            const a = try HeldFrontend.createWithDrafts("aaaaaa", &drafts);
            defer a.destroy();
            try std.testing.expectEqualStrings(case.bytes, a.self.input.composition().bytes);
            try std.testing.expectEqual(cursor, a.self.input.composition().cursor);
            try a.keys("\r");
            try std.testing.expectEqual(@as(u64, 0), a.self.chat.asks.sent);
            try say_text.expect(refusedNotice(case.rejected), a.self.notice.current(a.self.nowMs()).?);
            try std.testing.expectEqualStrings("", a.self.input.composition().bytes);
        }
    }
}

test "App Session drafts survive switching chats with their caret and sending removes only that chat's draft" {
    const Open = struct {
        fn peer(_: *anyopaque, _: *vxfw.EventContext, _: *const [session_id.bytes]u8) !void {}
    };
    for ([_]enum { back, peer, detached }{ .back, .peer, .detached }) |path| {
        var drafts: session_drafts.Drafts = .{};
        defer drafts.deinit(std.testing.allocator);
        {
            const a = try HeldFrontend.createWithDrafts("aaaaaa", &drafts);
            defer a.destroy();
            try a.keys("first\nαbeta\x1b[D\x1b[D");
            try std.testing.expectEqualStrings("first\nαbeta", a.self.input.composition().bytes);
            try std.testing.expectEqual(@as(usize, "first\nαbe".len), a.self.input.composition().cursor);
            switch (path) {
                .back => try departHeld(a),
                .peer => {
                    a.self.app_hooks.on_open = Open.peer;
                    var ctx = a.context();
                    try a.self.openPeer(&ctx, "bbbbbb");
                },
                .detached => try a.keys("\x03"),
            }
            try std.testing.expectEqual(if (path == .detached) Outcome.detached else Outcome.returned, a.left.?);
        }
        {
            const b = try HeldFrontend.createWithDrafts("bbbbbb", &drafts);
            defer b.destroy();
            try std.testing.expectEqualStrings("", b.self.input.composition().bytes);
            try b.keys("second\x1b[D");
            try departHeld(b);
            try std.testing.expectEqual(Outcome.returned, b.left.?);
        }
        {
            const a = try HeldFrontend.createWithDrafts("aaaaaa", &drafts);
            defer a.destroy();
            try std.testing.expectEqualStrings("first\nαbeta", a.self.input.composition().bytes);
            try std.testing.expectEqual(@as(usize, "first\nαbe".len), a.self.input.composition().cursor);
            try std.testing.expect(drafts.take(std.testing.allocator, "aaaaaa") == null);
            try a.keys("\r");
            try std.testing.expectEqual(@as(u64, 1), a.self.chat.asks.sent);
            try std.testing.expectEqualStrings("", a.self.input.composition().bytes);
            try a.keys("\x03");
            try std.testing.expectEqual(Outcome.detached, a.left.?);
            try std.testing.expect(drafts.take(std.testing.allocator, "aaaaaa") == null);
        }
        {
            const a = try HeldFrontend.createWithDrafts("aaaaaa", &drafts);
            defer a.destroy();
            try std.testing.expectEqualStrings("", a.self.input.composition().bytes);
            try std.testing.expectEqual(@as(usize, 0), a.self.input.composition().cursor);
            const b = try HeldFrontend.createWithDrafts("bbbbbb", &drafts);
            defer b.destroy();
            try std.testing.expectEqualStrings("second", b.self.input.composition().bytes);
            try std.testing.expectEqual(@as(usize, 5), b.self.input.composition().cursor);
            const fresh = try HeldFrontend.createWithDrafts("cccccc", &drafts);
            defer fresh.destroy();
            try std.testing.expectEqualStrings("", fresh.self.input.composition().bytes);
        }
    }
}

test "sending a Message drops a closed chat-info capture still waiting to start" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    try held.clickStatus();
    try held.keys("\x1b");
    try std.testing.expect(!held.self.panel.open and held.self.panel.status.owed);
    try std.testing.expect(held.self.reader.thread == null);
    try held.keys("hello\r");
    try std.testing.expect(held.self.submission.core.intent.? == .message);
    try std.testing.expect(!held.self.panel.status.owed);
    try std.testing.expect(held.self.reader.thread == null);
}

test "sending a Message from a browsed page returns the screen to the latest conversation" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    try seedFeed(held.screen, "OLDER ROW\n");
    for (0..60) |_| try seedFeed(held.screen, "conversation row\n");
    try seedFeed(held.screen, "LATEST ROW\n");
    try held.settle();
    for (0..16) |_| try held.keys("\x1b[5~");
    try std.testing.expect(std.mem.indexOf(u8, try held.shown(), "OLDER ROW") != null);
    try held.keys("hello\r");
    const shown = try held.shown();
    try std.testing.expect(std.mem.indexOf(u8, shown, "LATEST ROW") != null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "OLDER ROW") == null);
}

fn stepKeys(held: *HeldFrontend, bytes: []const u8) !void {
    try held.keys(bytes);
    var ctx = held.context();
    try held.deliver(&ctx, .tick);
}

test "Ctrl-R waits for an Action before card adoption and Stop remains available" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    var overview: ArchiveOverview = .{ .state = undefined };
    try overview.init();
    defer overview.deinit();
    self.lender = overview.lender();
    const key = "01234567-89ab-4cde-8012-0123456789ab";
    self.submission.core.intent = .{ .message = self.input.submitText("original") };
    self.submission.core.progress.state = .unconfirmed;
    self.submission.core.key = key.*;
    try held.keys("kept\x12");
    try std.testing.expectEqual(key.*, self.submission.core.retry.?);
    self.chat.live.work = .{ .state = .{ .approval = .{ .since = 1 } }, .first_action = 17, .actions = .{ .stop = true } };
    try std.testing.expect(!try self.admit());
    try std.testing.expect(self.submission.core.retry == null);
    try std.testing.expect(self.composeFacts().view().recoverable == null);
    try std.testing.expect(try rowWith(held, "Not confirmed · details") != null);
    try std.testing.expect(try rowWith(held, keymap.retry_hint) == null);
    try held.keys("\x12");
    var ctx = held.context();
    try self.slashCommand(&ctx, "/recover " ++ key);
    try std.testing.expect(self.submission.core.retry == null);
    try std.testing.expect(try rowWith(held, "another viewer") != null);
    try std.testing.expect(try rowWith(held, session_chrome.stop_key) != null);
    try held.keys("\x18");
    try std.testing.expectEqual(@as(usize, 1), overview.stops);
    try std.testing.expect(try rowWith(held, session_chrome.stop_key) == null);
    try std.testing.expect(try rowWith(held, "another viewer") != null);
    try std.testing.expect(try rowWith(held, "Not confirmed · details") != null);
    self.chat.live.work = .idle;
    try std.testing.expectEqual(key.*, self.composeFacts().view().recoverable.?);
    try self.slashCommand(&ctx, "/recover 01234567-89ab-4cde-8012-0123456789ac");
    try std.testing.expect(self.submission.core.retry == null);
    try say_text.expectOptional("! Recovery key does not match this original submission; nothing sent.", self.notice.pending());
    try self.slashCommand(&ctx, "/recover " ++ key);
    try std.testing.expectEqual(key.*, self.submission.core.retry.?);
    try std.testing.expectEqualStrings("kept", self.input.composition().bytes);
}

test "a waiting Action blocks Ctrl-R and /recover for an unconfirmed original" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    const key = "01234567-89ab-4cde-8012-0123456789ab";
    self.submission.core.intent = .{ .message = self.input.submitText("original") };
    self.submission.core.progress.state = .unconfirmed;
    self.submission.core.key = key.*;
    try held.keys("kept");
    const file = try held.adopt(3);
    defer file.close(std.testing.io);
    try held.keys("\x12");
    try std.testing.expect(self.submission.core.retry == null);
    try std.testing.expect(try rowWith(held, "Action needs a decision") != null);
    var ctx = held.context();
    try self.slashCommand(&ctx, "/recover " ++ key);
    try std.testing.expect(self.submission.core.retry == null);
    try std.testing.expect(self.composeFacts().view().recoverable == null);
    try std.testing.expectEqualStrings("kept", self.input.composition().bytes);
    try held.withdrawAction();
    try std.testing.expectEqual(key.*, self.composeFacts().view().recoverable.?);
    try held.keys("\x12");
    try std.testing.expectEqual(key.*, self.submission.core.retry.?);
}

test "losing the Host just before Enter drops the Action without submitting it" {
    for ([_]bool{ false, true }) |oversized| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        var host: HostLink = .{};
        host.link(held);
        const file = if (oversized) try held.adoptOversized() else try held.adopt(3);
        defer file.close(std.testing.io);
        const text = if (oversized) "preview line" else "row 000";
        try std.testing.expect(try rowWith(held, "Allow once") != null);
        try std.testing.expect(try rowWith(held, text) != null);
        host.stopped = true;
        try held.keys("\r");
        try std.testing.expect(held.self.submission.facts().view == null and held.self.submission.task.thread == null);
        try std.testing.expect(try rowWith(held, "Allow once") == null);
        try std.testing.expect(try rowWith(held, text) == null);
    }
}

test "the Action preview limit blocks Allow once but leaves Deny available" {
    for ([_]bool{ false, true }) |click| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        const file = try held.adoptOversized();
        defer file.close(std.testing.io);
        const later = held.self.feedStateAt(held.self.awakeNs() + reader_policy.scan_interval_ns);
        try std.testing.expect(FeedPolicy.nextRead(later, .defer_margin) != .scan);
        const warning = "Action exceeds in-app preview. Approval disabled.";
        try held.keys("\x12");
        try std.testing.expect(try rowWith(held, warning) != null);
        try std.testing.expect(held.self.submission.facts().view == null and held.self.submission.task.thread == null);
        try std.testing.expectEqual(@as(?u64, 0xa), held.self.app_consent.actionId());
        try held.keys("\x1b[D");
        try std.testing.expect(try rowWith(held, warning) == null);
        if (click) try held.click("Allow once") else try held.keys("\r");
        try std.testing.expect(held.self.submission.facts().view == null);
        try std.testing.expect(try rowWith(held, warning) != null);
        if (click) try held.click("Deny") else try held.keys("\x1b[C\r");
        try std.testing.expectEqualDeep(Submission.Intent{ .decision = .{ .action = 0xa, .choice = .deny } }, held.self.submission.core.intent.?);
    }
}

test "Ctrl-D on the consent card detaches only with an empty draft while Ctrl-C always detaches" {
    const Case = struct { keys: []const []const u8, empty_only: bool };
    for ([_]Case{
        .{ .keys = &.{ "\x03", "\x1b[99;5u" }, .empty_only = false },
        .{ .keys = &.{ "\x04", "\x1b[100;5u" }, .empty_only = true },
    }) |case| for (case.keys) |key| for ([_][]const u8{ "", "kept" }) |draft| {
        errdefer std.debug.print("key={x} draft={s}\n", .{ key, draft });
        const held = try HeldFrontend.create();
        defer held.destroy();
        if (draft.len != 0) _ = held.self.input.append(draft);
        held.self.input.editor().setCursor(0);
        const file = try held.adopt(3);
        defer file.close(std.testing.io);
        try std.testing.expect(held.self.app_consent.asking());
        try stepKeys(held, key);
        const stays = case.empty_only and draft.len != 0;
        try std.testing.expectEqual(if (stays) departure.Presence.here else departure.Presence{ .leaving = .detached }, held.self.presence);
        try std.testing.expectEqual(@as(?Outcome, if (stays) null else .detached), held.left);
        if (stays) {
            try std.testing.expect(held.self.app_consent.asking());
        } else {
            const result = held.self.settleDeparture(.detached, {});
            try std.testing.expectEqual(@as(?u64, 0xa), result.action);
        }
        try std.testing.expectEqualStrings(draft, held.self.input.composition().bytes);
    };
}

test "MCP panel opens from /mcp without submitting a message" {
    const held = try HeldFrontend.withEmptySkills();
    defer held.destroy();
    try held.keys("/mcp\r");
    try std.testing.expect(held.root.input.settingsOpen());
    try std.testing.expect(held.root.settings_page.shownPage() == .mcp);
    try std.testing.expectEqualStrings("", held.self.input.composition().bytes);
    try std.testing.expect(held.self.pending.command() == null);
}

test "dismissing a slash menu or running a built-in command keeps the composer attachment" {
    const held = try HeldFrontend.withEmptySkills();
    defer held.destroy();
    const self = &held.self;
    const image = try Input.Image.validate(@embedFile("codecs/fixtures/image-input/pixel.png"));
    try self.input.addImage(image);
    self.app_hooks.thumbnails = fakeThumbnails;
    try held.keys("/req");
    try std.testing.expect((try rowWith(held, "/requests")) != null);
    try held.keys("\x1b");
    try std.testing.expectEqualStrings("", self.input.composition().bytes);
    try std.testing.expect((try rowWith(held, "/requests")) == null);
    try std.testing.expect((try rowWith(held, "[Image 1]")) != null);
    try expectDraftThumbnail(held);
    try held.keys("/requests\r");
    try std.testing.expectEqualStrings("/requests", self.pending.command().?);
    try std.testing.expectEqualStrings("", self.input.composition().bytes);
    try std.testing.expectEqual(1, self.input.images().len);
    try std.testing.expectEqual(image.digest(), self.input.images()[0].digest());
    try std.testing.expect((try rowWith(held, "[Image 1]")) != null);
    try expectDraftThumbnail(held);
}

test "each source admits a slash command while another is active as it always did" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    self.chat.inspection.update(.launched);
    try held.keys("/requests\r");
    try std.testing.expectEqualStrings("/requests", self.pending.command().?);
    try std.testing.expectEqualStrings("", self.input.composition().bytes);
    for ([_][]const u8{ "/discard", "/archive", "/requests" }) |text| {
        self.notice.update(.withdraw);
        self.notice.update(.dismiss);
        try held.keys(text);
        try held.keys("\r");
        try std.testing.expectEqualStrings(text, self.input.composition().bytes);
        try std.testing.expectEqualStrings("! Command still running.", try barShows(held));
        try std.testing.expect(self.presence == .here);
        try std.testing.expectEqualStrings("/requests", self.pending.command().?);
        self.input.clear();
    }
}

test "Esc at the latest view returns to the overview unless unsent text or a choice would be lost" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    try held.keys("draft\x1b[27u");
    try std.testing.expect(held.left == null);
    try std.testing.expectEqualStrings("esc again to clear", try barShows(held));
    try held.keys("\x1b[27u");
    self.submission.core.intent = .{ .decision = .{ .action = 1, .choice = .deny } };
    defer self.submission.core.intent = null;
    try held.keys("\x1b[27u");
    try std.testing.expect(held.left == null);
    try std.testing.expectEqualStrings("Esc returns to the overview once ctrl+r retries the original.", try barShows(held));
    self.submission.core.intent = null;
    self.chat.inspection.update(.launched);
    try held.keys("\x1b[27u");
    try std.testing.expect(held.left == null);
    self.chat.inspection.update(.ended);
    const file = try held.adopt(4);
    defer file.close(std.testing.io);
    try held.keys("\x1b[27u");
    try std.testing.expect(held.left == null);
    try std.testing.expect(try rowWith(held, "Allow once") != null);
    try held.withdrawAction();
    try held.keys("\x1b[27u");
    try std.testing.expectEqual(@as(?Outcome, .returned), held.left);
}

test "Tab accepts the drawn slash row exactly as Enter without submitting a Message" {
    const Case = struct {
        text: []const u8,
        caret: ?usize = null,
        cursor: ?usize = null,
        down: bool = false,
        draft: []const u8,
        command: ?[]const u8 = null,
    };
    const cases = [_]Case{
        .{ .text = "/eff", .draft = "/effort " },
        .{ .text = "/r", .draft = "", .command = "/reload-skills" },
        .{ .text = "/r", .down = true, .draft = "", .command = "/reload-tools" },
        .{ .text = "/ren", .draft = "/rename " },
        .{ .text = "/set", .draft = "", .command = "/setup" },
        .{ .text = "/eff later", .caret = "/eff".len, .cursor = "/effort".len, .draft = "/effort later" },
    };
    for (cases) |case| for ([_][]const u8{ "\r", "\t" }) |key| {
        const held = try HeldFrontend.withEmptySkills();
        defer held.destroy();
        const self = &held.self;
        errdefer std.debug.print("row acceptance: text={s} key={any}\n", .{ case.text, key });
        _ = self.input.append(case.text);
        self.input.editor().setCursor(case.caret orelse case.text.len);
        _ = try held.draw();
        try std.testing.expect(self.menu.accepting(self.menuSource(), .enter) != null);
        if (case.down) {
            try held.keys("\x1b[B");
            _ = try held.draw();
        }
        try held.keys(key);
        try std.testing.expectEqualStrings(case.draft, self.input.composition().bytes);
        try std.testing.expectEqual(case.cursor orelse case.draft.len, self.input.composition().cursor);
        try std.testing.expectEqual(session_chrome.FooterFocus.input, self.app_hooks.root.input().field);
        try std.testing.expect(self.submission.core.intent == null);
        if (case.command) |command| {
            try std.testing.expectEqualStrings(command, self.pending.takeCommand().?);
            try std.testing.expect(self.pending.takeCommand() == null);
        } else try std.testing.expect(self.pending.command() == null);
    };
}

test "Tab beside a drawn row of a rejected draft takes no row and moves to the footer, keeping the draft" {
    const held = try HeldFrontend.withEmptySkills();
    defer held.destroy();
    const self = &held.self;
    _ = self.input.append("/eff");
    _ = try held.draw();
    self.input.editor().rejected = .invalid;
    try held.keys("\t");
    try std.testing.expectEqualStrings("/eff", self.input.composition().bytes);
    try std.testing.expectEqual("/eff".len, self.input.composition().cursor);
    try std.testing.expectEqual(session_chrome.FooterFocus.model, self.app_hooks.root.input().field);
    try std.testing.expect(self.submission.core.intent == null);
    try std.testing.expect(self.pending.command() == null);
}

test "a key before a new Session's first frame finds no list the previous Session drew" {
    const held = try HeldFrontend.withEmptySkills();
    defer held.destroy();
    const self = &held.self;
    try held.settle();
    try stepKeys(held, "/s");
    try held.settle();
    try std.testing.expectEqual(.drawn, held.self.menu.shown.?.seen);
    self.startInput();
    try stepKeys(held, "/set\r");
    try std.testing.expect(self.submission.core.intent.? == .message);
    try std.testing.expectEqualStrings("/set", try self.input.message(self.submission.core.intent.?.message));
}

test "Esc twice in a row clears a typed draft, and any other key in between disarms the clear" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    try held.keys("draft\x1b");
    try std.testing.expectEqualStrings("esc again to clear", try barShows(held));
    try std.testing.expectEqualStrings("draft", self.input.composition().bytes);
    try held.keys("\x1b");
    try std.testing.expectEqualStrings("", self.input.composition().bytes);
    try std.testing.expect(self.presence == .here);
    try held.keys("draft\x1b");
    try held.keys("x");
    try held.keys("\x1b");
    try std.testing.expectEqualStrings("draftx", self.input.composition().bytes);
    try std.testing.expectEqualStrings("esc again to clear", try barShows(held));
    try std.testing.expect(self.presence == .here);
}

test "the /requests page lists its rows over an empty draft, Enter takes a row and Tab focuses the footer" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    const original = "01234567-89ab-4cde-8012-0123456789ab";
    const older = "22222222-89ab-4cde-8012-0123456789ab";
    const newer = "33333333-89ab-4cde-8012-0123456789ab";
    self.submission.core.intent = .{ .message = self.input.submitText("unconfirmed original") };
    self.submission.core.progress.state = .unconfirmed;
    self.submission.core.key = original.*;
    self.saved_requests.offer(.{ .nanoseconds = 1 }, "09:00", older);
    self.saved_requests.offer(.{ .nanoseconds = 2 }, "09:05", newer);
    self.saved_requests.offer(.{ .nanoseconds = 3 }, "09:10", original);
    try held.settle();
    try std.testing.expect(held.self.menu.shown == null);
    const page = try held.tmp.dir.createFile(std.testing.io, "page", .{ .read = true });
    defer page.close(std.testing.io);
    try page.writePositionalAll(std.testing.io, "Rui: Local recovery handles (not Host work status):\n", 0);
    _ = try held.screen.show(.{ .inspection = .{ .io = std.testing.io, .file = page } });
    self.chat.inspection.update(.{ .chose = .requests });
    try held.settle();
    const image = try Input.Image.validate(@embedFile("codecs/fixtures/image-input/pixel.png"));
    try self.input.addImage(image);
    try std.testing.expect((try rowWith(held, "/result " ++ newer)) == null);
    self.input.dropImage(0);
    try std.testing.expect((try rowWith(held, "/result " ++ newer)) != null);
    const drawn = held.self.menu.shown.?;
    try std.testing.expectEqual(.drawn, drawn.seen);
    try std.testing.expectEqual(@as(usize, 3), drawn.list.count);
    try std.testing.expectEqualStrings("/recover " ++ original, drawn.list.entries[0].shown);
    try std.testing.expectEqualStrings("/result " ++ newer, drawn.list.entries[1].shown);
    try std.testing.expectEqualStrings("09:05 · read this Message's saved answer", drawn.list.entries[1].description);
    try held.keys("\r");
    try std.testing.expectEqualSlices(u8, original, &(self.submission.core.retry orelse return error.TestUnexpectedResult));
    try std.testing.expectEqualStrings("", self.input.composition().bytes);
    self.submission.core.retry = null;
    try held.settle();
    try held.keys("\x1b[B\x1b[B");
    try std.testing.expectEqual(@as(usize, 2), held.self.menu.shown.?.highlight);
    try held.keys("\r");
    try std.testing.expectEqualStrings("/result " ++ older, self.pending.takeCommand().?);
    try std.testing.expectEqualStrings("", self.input.composition().bytes);
    try held.settle();
    try std.testing.expectEqualStrings("/recover " ++ original, held.self.menu.shown.?.completion());
    self.submission.core.intent = null;
    try held.keys("\r");
    try std.testing.expect(self.pending.command() == null);
    try std.testing.expect(self.submission.core.retry == null);
    try held.settle();
    try std.testing.expectEqualStrings("/result " ++ original, held.self.menu.shown.?.list.entries[0].word);
    try held.keys("\x1b[B");
    self.line.read = .{ .revision = 1, .end = 1 };
    try self.line.model.set("gpt-5.5");
    try held.frame();
    try held.keys("\t\t\t");
    try std.testing.expectEqual(@as(usize, 1), held.self.menu.shown.?.highlight);
    try std.testing.expectEqualStrings("", self.input.composition().bytes);
    try std.testing.expectEqual(session_chrome.FooterFocus.model, self.app_hooks.root.input().field);
    try held.keys("\x1b");
    try held.keys("\r");
    try std.testing.expectEqualStrings("/result " ++ newer, self.pending.takeCommand().?);
    try held.settle();
    try held.keys("\x15");
    try held.settle();
    try std.testing.expectEqual(.drawn, held.self.menu.shown.?.seen);
    try held.keys("\x1b");
    try held.settle();
    try std.testing.expectEqual(.closed, held.self.menu.shown.?.seen);
    try std.testing.expectEqual(Screen.ViewKind.inspection, held.screen.view);
    try held.keys("\x1b");
    try held.settle();
    try std.testing.expect(held.screen.view != .inspection);
    try std.testing.expect(held.self.menu.shown == null);
    try held.keys("\r");
    try std.testing.expect(self.pending.command() == null);
    try held.frame();
    try held.keys("\t\t");
    try std.testing.expectEqualStrings("", self.input.composition().bytes);
    try std.testing.expectEqual(session_chrome.FooterFocus.model, self.app_hooks.root.input().field);
}

test "a pending decision, or a Message that carries one, has no /recover row, and Enter on the page sends nothing" {
    for (0..3) |case| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        const original = "01234567-89ab-4cde-8012-0123456789ab";
        const newer = "33333333-89ab-4cde-8012-0123456789ab";
        self.submission.core.intent = switch (case) {
            0 => .{ .decision = .{ .action = 0xa, .choice = .allow_once } },
            1 => .{ .message_then_deny = .{ .ticket = self.input.submitText("reason"), .action = 0xa } },
            else => .{ .message = self.input.submitText("in flight") },
        };
        self.submission.core.progress.state = if (case == 2) .submitting else .unconfirmed;
        self.submission.core.key = original.*;
        self.saved_requests.offer(.{ .nanoseconds = 2 }, null, newer);
        const page = try held.tmp.dir.createFile(std.testing.io, "page", .{ .read = true });
        defer page.close(std.testing.io);
        try page.writePositionalAll(std.testing.io, "Rui: Local recovery handles (not Host work status):\n", 0);
        _ = try held.screen.show(.{ .inspection = .{ .io = std.testing.io, .file = page } });
        self.chat.inspection.update(.{ .chose = .requests });
        try held.settle();
        const drawn = held.self.menu.shown.?;
        try std.testing.expectEqual(@as(usize, 1), drawn.list.count);
        try std.testing.expectEqualStrings("/result " ++ newer, drawn.list.entries[0].word);
        try held.keys("\r");
        try std.testing.expect(self.submission.core.retry == null);
        try std.testing.expectEqualStrings("/result " ++ newer, self.pending.takeCommand().?);
        self.submission.core.intent = null;
    }
}

test "TUI profile links skills to the result frame after the loading frame" {
    const Fake = struct {
        fn read(_: client.ReadContext, _: std.mem.Allocator, _: []const u8, _: skill_suggestions.Scope, _: []const u8) !skill_suggestions.Page {
            return .{};
        }
        fn done(self: *Self) bool {
            return self.skill_task.completed();
        }
    };
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    self.skill_read = Fake.read;
    timing.testStart();
    defer timing.testStop();
    frames.reset();
    defer frames.reset();
    try held.keys("use /");
    try held.writeFrame();
    try std.testing.expect(timing.testCount(.input_route) > 0);
    try std.testing.expectEqual(1, timing.testCount(.input_to_write));
    try std.testing.expectEqual(0, timing.testCount(.skills_to_write));
    const io = std.testing.io;
    try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(10)), self, Fake.done);
    try std.testing.expect(try self.serviceSkills());
    try std.testing.expectEqual(1, timing.testCount(.skills_wait));
    try std.testing.expectEqual(1, timing.testCount(.task_apply));
    try held.writeFrame();
    try std.testing.expectEqual(1, timing.testCount(.skills_to_write));
}

test "TUI profile attributes a skill write only to the read accepted over an older page" {
    const Fake = struct {
        fn read(_: client.ReadContext, _: std.mem.Allocator, _: []const u8, _: skill_suggestions.Scope, prefix: []const u8) !skill_suggestions.Page {
            if (std.mem.eql(u8, prefix, "fail")) return error.FileNotFound;
            return .{};
        }
        fn done(self: *Self) bool {
            return self.skill_task.completed();
        }
    };
    const Case = struct { request: []const u8, current: []const u8, accepted: bool };
    for ([_]Case{
        .{ .request = "use /new", .current = "use /old", .accepted = false },
        .{ .request = "use /new", .current = "use", .accepted = false },
        .{ .request = "use /fail", .current = "use /fail", .accepted = false },
        .{ .request = "use /new", .current = "use /new", .accepted = true },
    }) |case| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        self.skill_read = Fake.read;
        const old = self.skills.next("old", false).?;
        try std.testing.expect(self.skills.end(old, .{ .answered = .{} }, "old") == .none);
        timing.testStart();
        defer timing.testStop();
        frames.reset();
        defer frames.reset();
        _ = self.input.replace(.{ .start = 0, .end = 0, .text = case.request });
        _ = try self.serviceSkills();
        const requested = self.skill_job.ask.read;
        const io = std.testing.io;
        try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(10)), self, Fake.done);
        _ = self.input.replace(.{ .start = 0, .end = case.request.len, .text = case.current });
        try std.testing.expect(try self.serviceSkills());
        try std.testing.expectEqual(if (case.accepted) requested else old.read, self.skills.held.?.read);
        try held.writeFrame();
        try std.testing.expectEqual(1, timing.testCount(.skills_wait));
        try std.testing.expectEqual(1, timing.testCount(.task_apply));
        try std.testing.expectEqual(@as(usize, @intFromBool(case.accepted)), timing.testCount(.skills_to_write));
    }
}

test "Enter on a rejected draft clears it even while a skill list shows" {
    const Fake = struct {
        fn read(_: client.ReadContext, gpa: std.mem.Allocator, _: []const u8, _: skill_suggestions.Scope, _: []const u8) !skill_suggestions.Page {
            const entries = try gpa.alloc(skill_suggestions.Entry, 1);
            entries[0] = .{ .name = try gpa.dupe(u8, "recap"), .description = try gpa.dupe(u8, "") };
            return .{ .entries = entries, .total = 1 };
        }
        fn done(self: *Self) bool {
            return self.skill_task.completed();
        }
    };
    const io = std.testing.io;
    const held = try HeldFrontend.create();
    defer held.destroy();
    held.self.skill_read = Fake.read;
    try held.keys("use /re");
    try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(10)), &held.self, Fake.done);
    try held.settle();
    try std.testing.expect(std.mem.indexOf(u8, try held.shown(), "/recap") != null);
    try held.keys("\xff");
    try held.keys("\r");
    try std.testing.expectEqualStrings("", held.self.input.composition().bytes);
    try std.testing.expect(held.self.submission.facts().view == null);
    try held.keys("hi");
    try std.testing.expectEqualStrings("hi", held.self.input.composition().bytes);
}

test "End on an empty draft stays at latest and never leaves the conversation" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    for ([_][]const u8{ "\x1b[F", "\x1bOF" }) |end| {
        try held.keys(end);
        try std.testing.expect(self.presence == .here);
    }
    try held.keys("\xff\x1b[27u");
    try std.testing.expectEqual(departure.Presence{ .leaving = .returned }, self.presence);
}

const idleCurrentForTest =
    "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"session_report\",\"delta\":\"full\",\"since\":null,\"profile\":\"current\",\"session\":{\"reference\":\"k7m2qx\",\"parent\":null,\"workspace\":\"/w\",\"connection\":\"codex\",\"model\":\"gpt-5.5\",\"revision\":\"1\",\"tools\":[],\"loaded_tools\":[],\"app_tools\":[],\"permission_mode\":\"ask\",\"instructions\":{\"type\":\"text\",\"bytes\":\"0\",\"sha256\":\"0000000000000000000000000000000000000000000000000000000000000000\"},\"output_schema\":null,\"reasoning_effort\":null,\"reasoning_effort_override\":null,\"compaction_trigger\":null,\"context_estimate\":null,\"output_reservation\":\"0\",\"compaction_trigger_override\":null,\"output_reservation_override\":null,\"label\":null,\"created_at\":\"1\"},\"archive_state\":\"active\",\"pending_messages\":\"0\",\"work\":{\"state\":{\"kind\":\"idle\",\"since\":\"1\"},\"turn\":null,\"operation\":null,\"first_action\":null,\"actions\":{\"stop\":false,\"interrupt\":null,\"decide\":null},\"latest_outcome\":null},\"peers\":{\"from_person_at\":null},\"first_message\":null,\"selected_message\":null,\"recent_messages\":[],\"actions\":{\"count\":\"0\",\"unresolved\":[],\"resolved\":[]},\"rejected_calls\":{\"count\":\"0\",\"items\":[]},\"actionable_permissions\":[],\"background_actions\":[],\"execution\":{\"status\":\"partial\",\"dispatch_fenced\":false,\"custody_occupied\":\"0\",\"scratch_used_bytes\":\"0\",\"unavailable\":[\"structured_output\"]}}";

test "permission resolved between the activity scan and Current keeps the frontend open without approval" {
    const io = std.testing.io;
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    var tmp = try @import("socket_fixture.zig").Directory.init();
    defer tmp.cleanup();
    const root = tmp.root[0..tmp.root_len];
    var lease = try @import("platform.zig").StoreLease.acquire(io, root);
    defer lease.release();
    try lease.prepareForServing(false);
    const paths = lease.paths;
    var endpoint = try host_endpoint.claim(io, try .init(std.fs.path.dirname(paths.socket.slice()).?));
    defer endpoint.retire() catch @panic("unable to retire fixture endpoint");
    var listener = try endpoint.listen(.{});
    defer listener.deinit(io);
    const scratch = try held.tmp.dir.createFile(io, "scratch", .{ .read = true });
    defer scratch.close(io);
    const action = try held.tmp.dir.createFile(io, "action", .{ .read = true });
    defer action.close(io);
    const inspection = try held.tmp.dir.createFile(io, "inspection", .{ .read = true });
    defer inspection.close(io);
    self.files = .{ .scratch = scratch, .action = action, .inspection = inspection, .details = inspection, .actions = .{ inspection, inspection }, .parts = inspection };
    self.store = root;
    self.session = "k7m2qx";
    self.line.read = .{ .revision = 1, .end = 0 };
    try held.keys("draft retained");
    defer {
        self.reader.cancel();
        self.reader.join() catch |err| switch (err) {
            error.Cancelled => {},
            else => @panic(@errorName(err)),
        };
    }
    try self.launch(self.freeze(self.scheduledRead(.permission, null)));
    var facts: protocol.ActivityFacts = .{ .end = 0, .aggregates = .{ .as_of = 0 }, .work = .{ .revision = 1, .work = .{ .state = .{ .approval = .{ .since = 1 } }, .turn = 1, .operation = 1, .first_action = 7 } } };
    try facts.work.workspace.set("/w");
    var page_buffer: [4096]u8 = undefined;
    var page = std.Io.Writer.fixed(&page_buffer);
    try activity_reply.writePage(&page, &facts);
    try FakeHost.respond(&listener, "/v1/activity-page", "application/json", "", page.buffered());
    try FakeHost.respond(&listener, "/v1/inspect-session", "application/json", "", idleCurrentForTest);
    try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(2)), self, FakeHost.completed);
    try self.settleReader();
    try std.testing.expect(held.left == null);
    try std.testing.expect(try rowWith(held, "Allow once") == null);
    try std.testing.expectEqual(@as(u64, 0), try action.length(io));
    try std.testing.expect(!self.composeFacts().view().send.preparing);
    try std.testing.expect(self.chat.diagnostic.owing() == null);
    try std.testing.expect(try rowWith(held, "draft retained") != null);
    try self.launch(self.freeze(self.activityRead()));
    facts.work.work = .{ .state = .{ .idle = .{ .since = 1 } } };
    page = std.Io.Writer.fixed(&page_buffer);
    try activity_reply.writePage(&page, &facts);
    try FakeHost.respond(&listener, "/v1/activity-page", "application/json", "", page.buffered());
    try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(2)), self, FakeHost.completed);
    try self.settleReader();
    try held.settle();
    try std.testing.expect(held.left == null);
    try std.testing.expect(try rowWith(held, "Allow once") == null);
    try held.keys("!");
    try std.testing.expect(try rowWith(held, "draft retained!") != null);
}

const quiet_overview: Lender = .{ .context = undefined, .step = struct {
    fn step(_: *anyopaque, event: overview_view.Conversed) !overview_view.IntentAdmission {
        const input = event.input;
        if (input == .configure and input.configure == .reserve) return .{ .reserved = .{ .serial = 1, .instance = null, .visit = 0 } };
        return .refused;
    }
}.step, .line = struct {
    fn line(_: *anyopaque, _: overview_view.Reference, _: bool) Lender.Said {
        return .{ .stoppable = false };
    }
}.line, .observed = struct {
    fn observed(_: *anyopaque, _: overview_view.Observed) !void {}
}.observed, .connection = struct {
    fn connection(_: *anyopaque, _: ?overview_view.Reference) client_core.Connection {
        return .{};
    }
}.connection };

fn heldUpgrade(hold: usize, afters: [2]session_upgrade.After) session_upgrade.Upgrade {
    return if (hold == 0) .{ .run = .checking } else .{ .after = afters[hold - 1] };
}

const FakeOverview = struct {
    stopping: bool = false,
    stops: usize = 0,
    shown: session_upgrade.Upgrade = .{},

    fn step(raw: *anyopaque, event: overview_view.Conversed) !overview_view.IntentAdmission {
        const input = event.input;
        const work = event.work;
        const fake: *FakeOverview = @ptrCast(@alignCast(raw));
        if (input != .stop) return .refused;
        if (!fake.stopping and work == .working) {
            fake.stops += 1;
            fake.stopping = true;
        }
        return .refused;
    }

    fn line(raw: *anyopaque, _: overview_view.Reference, can_stop: bool) Lender.Said {
        const fake: *FakeOverview = @ptrCast(@alignCast(raw));
        return .{ .stoppable = can_stop and !fake.stopping };
    }

    fn connection(raw: *anyopaque, _: ?overview_view.Reference) client_core.Connection {
        const fake: *FakeOverview = @ptrCast(@alignCast(raw));
        return .{ .upgrading = fake.shown };
    }

    fn lender(fake: *FakeOverview) Lender {
        return .{ .context = fake, .step = FakeOverview.step, .line = FakeOverview.line, .observed = quiet_overview.observed, .connection = FakeOverview.connection };
    }
};

test "Ctrl-X stops the open Session through the overview at once, asking nothing" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    var overview: FakeOverview = .{};
    held.self.lender = overview.lender();
    held.self.line = .{ .read = .{ .revision = 1, .end = 1 } };
    try held.self.line.model.set("gpt-6-sol");
    held.self.chat.live.work.state = .{ .working = .{ .since = 1 } };
    held.self.chat.live.work.actions.stop = true;
    try held.keys("x\x18");
    try std.testing.expectEqual(@as(usize, 1), overview.stops);
    try std.testing.expectEqualStrings("x", held.self.input.composition().bytes);
    try std.testing.expect(held.self.presence == .here);
    try std.testing.expect(!held.self.app_consent.asking());
    try held.keys("\x18");
    try std.testing.expectEqual(@as(usize, 1), overview.stops);
    overview = .{};
    held.self.chat.update(.created);
    try held.keys("\x18");
    try std.testing.expectEqual(@as(usize, 0), overview.stops);
    try std.testing.expect(try rowWith(held, "Session is opening.") != null);
    try std.testing.expectEqualStrings("x", held.self.input.composition().bytes);
    held.self.chat.opening.on(.{ .landed = .opening });
    overview.shown = .{ .run = .checking };
    try held.keys("\x18");
    try std.testing.expectEqual(@as(usize, 0), overview.stops);
    try std.testing.expect(try rowWith(held, session_upgrade.refusal(.quiescing).words) != null);
}

fn rowWith(held: *HeldFrontend, needle: []const u8) !?[]const u8 {
    var rows = std.mem.splitScalar(u8, try held.shown(), '\n');
    while (rows.next()) |row| {
        const text = std.mem.trimEnd(u8, row, " ");
        if (std.mem.indexOf(u8, text, needle) != null) return text;
    }
    return null;
}

fn captureInfo(held: *HeldFrontend, label: []const u8) !void {
    const self = &held.self;
    const session = self.panel.status.taking().page;
    status_page.sample(session);
    session.tools = try @import("command_input.zig").ToolsField.of(&.{"bash"});
    try session.model.set("gpt-5.5");
    try session.label.set(label);
    self.job.env.status_taken = session;
    self.job.result.status = true;
    try self.applyStatus();
    try std.testing.expectEqual(session, &self.panel.status.pages[self.panel.status.shown.?]);
    self.chat.pace.next_ns = std.math.maxInt(i96);
}

test "Chat info opens from the accepted opening Current and preserves its fields through a failed refresh" {
    const wire = @import("testing/fake_host.zig");
    const Host = struct {
        report: []const u8,
        pub fn answer(host: *@This(), fd: std.posix.fd_t) !void {
            var buffer: [8192]u8 = undefined;
            const request = try wire.readRequest(fd, &buffer) orelse return;
            if (request.is("/v1/inspect-session")) return wire.respond(fd, "200 OK", "application/json", "", host.report);
            if (!request.is("/v1/activity-page")) return error.UnexpectedRequest;
            var page: protocol.ActivityFacts = .{ .direction = .backward, .end = 0, .aggregates = .{ .as_of = 0 }, .work = .{ .revision = 1, .work = .{ .state = .{ .idle = .{ .since = 1 } } } } };
            try page.work.workspace.set("/w");
            var out = std.Io.Writer.fixed(&buffer);
            try activity_reply.writePage(&out, &page);
            wire.respond(fd, "200 OK", "application/json", "", out.buffered());
        }
    };
    const Open = struct {
        size: vxfw.MaxSize,
        fn fail(_: *anyopaque, _: *Task) !void {
            return error.ConnectionResetByPeer;
        }
        pub fn run(case: *@This(), _: *Host, _: std.Io.Dir, store: []const u8) !void {
            {
                const cold = try FeedFixture.createWithDrafts("k7m2qx", null);
                defer cold.destroy();
                const held = cold.held;
                held.size = case.size;
                held.self.chat.update(.created);
                try held.self.launchWith(held.self.freeze(held.self.activityRead()), fail);
                try held.clickStatus();
                const waiting = try held.shown();
                try std.testing.expect(std.mem.indexOf(u8, waiting, "Loading") != null);
                try std.testing.expect(std.mem.indexOf(u8, waiting, "Permissions") == null);
                try held.keys("\r");
                try std.testing.expectError(error.ConnectionResetByPeer, held.self.settleReader());
                try std.testing.expect(try rowWith(held, "Couldn't read chat") != null);
                try held.keys("\x1b");
                try std.testing.expect(!held.self.panel.open);
            }
            const fixture = try FeedFixture.createWithDrafts("k7m2qx", null);
            defer fixture.destroy();
            const held = fixture.held;
            held.size = case.size;
            const self = &held.self;
            self.store = store;
            self.chat.update(.created);
            try held.keys("draft");
            try self.launch(self.freeze(self.activityRead()));
            try self.settleReader();
            try std.testing.expect(!self.panel.open);
            try held.clickStatus();
            const warm = try held.shown();
            try std.testing.expect(std.mem.indexOf(u8, warm, "ask first") != null);
            try std.testing.expect(std.mem.indexOf(u8, warm, "gpt-5.5") != null);
            try std.testing.expect(std.mem.indexOf(u8, warm, "unavailable") == null);
            try std.testing.expect(std.mem.indexOf(u8, warm, "0 of 64") != null);
            try self.launchWith(self.freeze(self.activityRead()), fail);
            try std.testing.expectError(error.ConnectionResetByPeer, self.settleReader());
            const stale = try held.shown();
            try std.testing.expect(std.mem.indexOf(u8, stale, " Couldn't refresh · esc") != null);
            try std.testing.expect(std.mem.indexOf(u8, stale, "ask first") != null);
            try held.keys("\x1b");
            try std.testing.expectEqualStrings("draft", self.input.composition().bytes);
        }
    };
    const measured_report = try std.mem.replaceOwned(u8, std.testing.allocator, idleCurrentForTest, "\"compaction_trigger\":null,\"context_estimate\":null", "\"compaction_trigger\":\"64\",\"context_estimate\":\"0\"");
    defer std.testing.allocator.free(measured_report);
    var host: Host = .{ .report = measured_report };
    var open: Open = .{ .size = .{ .width = 46, .height = 30 } };
    try wire.withHost(&host, &open);
}

test "chat info opens from the chat line above the input at 140 and 46 columns and Escape closes only the top choice" {
    for ([_]u16{ 140, 46 }) |width| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        held.size = .{ .width = width, .height = 36 };
        try seedFeed(held.screen, "feed stays here\n");
        try captureInfo(held, "Fix retry deadline");
        try held.keys("kept draft\x1b[D\x1b[D");
        const before = held.self.input.composition();
        const cursor = before.cursor;
        try held.clickStatus();
        try std.testing.expect(held.self.panel.open and held.self.panel.status.owed);
        try std.testing.expectEqual(Screen.ViewKind.feed, held.screen.view);
        const surface = try held.draw();
        try std.testing.expectEqual(@as(usize, 1), surface.children.len);
        const base = surface.children[0].surface;
        const panel = try held.drawnPanel(base);
        const input = try held.drawnInput(base);
        try std.testing.expectEqual(input.origin.row + 1, panel.origin.row);
        try std.testing.expectEqual(held.self.app_screen.column.?.width - 4, panel.surface.size.width);
        try std.testing.expect(panel.surface.size.height > 0);
        try std.testing.expectEqual(input.surface.children[1].origin.row - 2, panel.surface.size.height);
        try std.testing.expect((try rowWith(held, "Fix retry deadline")) != null);
        try std.testing.expect((try rowWith(held, "Folder")) != null);
        try std.testing.expect((try rowWith(held, "alt+i info")) == null);
        try std.testing.expect((try rowWith(held, "esc")) != null);
        try held.keys("\r");
        try std.testing.expect(held.self.app_info.hasChoice());
        try held.keys("\x1b");
        try std.testing.expect(held.self.panel.open and !held.self.app_info.hasChoice());
        try held.keys("\x1b[B\x1b[B\x1b[B\r");
        try std.testing.expect(held.self.app_info.model_choice.state.active);
        try std.testing.expect((try rowWith(held, "gpt-5.5")) != null);
        try held.keys("\x1b");
        try held.keys("\x1b");
        try std.testing.expect(!held.self.panel.open and held.left == null);
        try std.testing.expectEqualStrings("kept draft", held.self.input.composition().bytes);
        try std.testing.expectEqual(cursor, held.self.input.composition().cursor);
        try std.testing.expectEqual(Screen.ViewKind.feed, held.screen.view);
    }
}

test "chat footer separator keeps feed focus until release opens Chat Info" {
    for ([_]u16{ 46, 140 }) |width| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        held.size = .{ .width = width, .height = 30 };
        try captureInfo(held, "Chat");
        held.self.line = .{ .read = .{ .revision = 1, .end = 0 }, .model = try .from("gpt-5.5"), .effort = .high };
        held.root.input.field = .feed;
        const draw: vxfw.DrawContext = .{ .arena = held.arena.allocator(), .cell_arena = held.arena.allocator(), .min = .{}, .max = held.size, .cell_size = .{} };
        var frame = try held.root.widget().draw(draw);
        const model = @import("focus_place.zig").find(frame, held.self.chrome.focusWidget(.model).?) orelse return error.TestExpectedModelButton;
        var ctx = held.context();
        for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| {
            try @import("testing/app_events.zig").mouse(&ctx, frame, .{ .row = @intCast(model.row), .col = @intCast(model.col + model.width), .button = .left, .type = kind, .mods = .{} });
            frame = try held.root.widget().draw(draw);
            try std.testing.expectEqual(kind == .release, held.self.panel.shown());
            if (kind == .press) try std.testing.expectEqual(@import("app_input.zig").Target.feed, @import("app_input.zig").currentFocus(held.root.input));
            try std.testing.expect(!try composerShowsCaret(held.arena.allocator(), &held.self.app_input.composer, width));
        }
    }
}

test "Session retires the Chat Info panel frame when the root skips the Session" {
    const Hold = struct {
        fn held(_: *anyopaque, _: u16) bool {
            return true;
        }
    };
    const held = try HeldFrontend.create();
    defer held.destroy();
    try captureInfo(held, "Chat");
    try held.clickStatus();
    const page = &held.self.app_info;
    try held.frame();
    try held.keys("\t");
    const focused = page.panel.selectedIndex();
    try std.testing.expect(focused != 0);
    held.root.presentation_hold = .{ .context = held, .held = Hold.held };
    try held.frame();
    held.root.presentation_hold = null;
    try held.keys("\t");
    try std.testing.expectEqual(focused, page.panel.selectedIndex());
    try held.frame();
    try held.keys("\t");
    try std.testing.expect(page.panel.selectedIndex() != focused);
}

test "chat footer background click and the status click share natural panel opening and Escape restores the feed" {
    const picker = @import("model_picker.zig");
    const entries = comptime blk: {
        var result: [10]picker.Entry = undefined;
        for (&result, 0..) |*entry, index| entry.* = .{
            .id = if (index < 2) std.fmt.comptimePrint("luna-{d}", .{index}) else std.fmt.comptimePrint("model-{d}", .{index}),
            .offers = &.{.{ .provider = provider_route.nameOf(.codex) }},
        };
        break :blk result;
    };
    const menu: picker.Menu = .{ .entries = &entries };
    for ([_]vxfw.Size{ .{ .width = 140, .height = 40 }, .{ .width = 46, .height = 30 }, .{ .width = 46, .height = 18 } }) |size| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        held.size = .{ .width = size.width, .height = size.height };
        try seedFeed(held.screen, "earlier feed line\nlatest feed line\n");
        try captureInfo(held, "Fix retry deadline");
        try held.keys("kept draft\x1b[D");
        const cursor = held.self.input.composition().cursor;
        const ordinary = try held.draw();
        const input = ordinary.children[0].surface.children[1];
        const facts = input.surface.children[1];
        const col: i16 = @intCast(input.origin.col + facts.origin.col);
        const row: i16 = @intCast(input.origin.row + facts.origin.row);
        var ctx = held.context();
        defer ctx.cmds.deinit(held.arena.allocator());
        for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| try @import("testing/app_events.zig").mouse(&ctx, ordinary, .{ .row = row, .col = col, .button = .left, .mods = .{}, .type = kind });
        try std.testing.expect(held.self.panel.open and held.self.panel.status.owed);
        const clicked = try held.draw();
        const base = clicked.children[0].surface;
        const panel = try held.drawnPanel(base);
        const draft = (try held.drawnInput(base));
        if (size.height >= 30) try std.testing.expect(panel.origin.row > 0);
        try std.testing.expectEqual(base.children[0].surface.size.height, draft.origin.row);
        try std.testing.expectEqual(draft.origin.row + 1, panel.origin.row);
        try std.testing.expectEqual(draft.origin.row + draft.surface.children[1].origin.row - 1, panel.origin.row + panel.surface.size.height);
        if (size.height >= 30) try std.testing.expect((try rowWith(held, "latest feed line")) != null);
        const footer_row: i16 = @intCast(draft.origin.row + draft.surface.children[1].origin.row);
        for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| try @import("testing/app_events.zig").mouse(&ctx, clicked, .{ .row = footer_row, .col = col, .button = .left, .mods = .{}, .type = kind });
        try std.testing.expect(held.self.panel.open and !held.self.app_info.hasChoice());
        try std.testing.expectEqual(@as(usize, 0), held.self.app_info.panel.cursor.selected);
        try held.keys("\x1b");
        try std.testing.expect(!held.self.panel.open and held.left == null);
        try held.clickStatus();
        const keyed = try held.draw();
        try std.testing.expect(held.self.panel.open);
        const keyed_panel = try held.drawnPanel(keyed.children[0].surface);
        try std.testing.expectEqual(panel.origin, keyed_panel.origin);
        try std.testing.expectEqual(panel.surface.size, keyed_panel.surface.size);
        held.self.app_info.panel.cursor.selected = 4;
        held.self.app_info.model_choice.open(&menu, provider_route.nameOf(.codex), "model-2");
        const expanded_frame = try held.draw();
        const expanded_input = try held.drawnInput(expanded_frame.children[0].surface);
        const expanded_panel = try held.drawnPanel(expanded_frame.children[0].surface);
        try std.testing.expect(std.mem.indexOf(u8, try held.shown(), "kept draft") != null);
        if (size.height >= 30) {
            try std.testing.expectEqual(panel.origin.row - 8, expanded_panel.origin.row);
            try std.testing.expectEqual(draft.origin.row + draft.surface.children[1].origin.row, expanded_input.origin.row + expanded_input.surface.children[1].origin.row);
            try std.testing.expect((try rowWith(held, "latest feed line")) != null);
            try held.keys("luna");
            const filtered_frame = try held.draw();
            const filtered_input = try held.drawnInput(filtered_frame.children[0].surface);
            const filtered_panel = try held.drawnPanel(filtered_frame.children[0].surface);
            try std.testing.expectEqual(panel.origin.row - 2, filtered_panel.origin.row);
            try std.testing.expectEqual(@as(usize, 2), held.self.app_info.model_choice.hits.len);
            try std.testing.expectEqual(draft.origin.row + draft.surface.children[1].origin.row, filtered_input.origin.row + filtered_input.surface.children[1].origin.row);
        }
        try held.keys("\x1b");
        const restored = try held.draw();
        const restored_panel = try held.drawnPanel(restored.children[0].surface);
        try std.testing.expectEqual(panel.origin, restored_panel.origin);
        try std.testing.expectEqual(panel.surface.size, restored_panel.surface.size);
        try held.keys("\x1b");
        try std.testing.expect(!held.self.panel.open and held.left == null);
        try std.testing.expectEqualStrings("kept draft", held.self.input.composition().bytes);
        try std.testing.expectEqual(cursor, held.self.input.composition().cursor);
        try std.testing.expect((try rowWith(held, "latest feed line")) != null);
    }
}

test "chat info owns typed keys before Host restart across every modal editor and choice" {
    const Mode = enum { rows, effort, permissions, tools, rename, model };
    const stopped = true;
    const draft = false;
    for (std.enums.values(Mode)) |mode| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        try captureInfo(held, "Before");
        if (draft) try held.keys("kept draft");
        var host: HostLink = .{ .stopped = stopped, .starts_when_stopped = true };
        host.link(held);
        try held.clickStatus();
        const page = &held.self.app_info;
        page.panel.cursor.selected = switch (mode) {
            .rows, .effort => 0,
            .permissions => 1,
            .tools => 2,
            .model => 4,
            .rename => 7,
        };
        if (mode != .rows) try held.keys("\r");
        const selected = page.panel.cursor.selected;
        for ("rra") |key| {
            try held.keys(&.{key});
            try std.testing.expectEqual(@as(usize, 0), host.starts);
            try std.testing.expectEqual(0, host.lost);
            try std.testing.expect(held.self.panel.open and held.left == null);
            try std.testing.expect(held.self.submission.core.intent == null and held.self.pending.edit() == null);
            try std.testing.expectEqual(selected, page.panel.cursor.selected);
            try std.testing.expectEqualStrings(if (draft) "kept draft" else "", held.self.input.composition().bytes);
        }
        switch (mode) {
            .rename => {
                try std.testing.expect(page.editing.isRenaming());
                try std.testing.expectEqualStrings("Beforerra", page.rename_editor.text());
            },
            .model => {
                try std.testing.expect(page.model_choice.state.active);
                try std.testing.expectEqualStrings("rra", page.model_choice.editor.text());
            },
            .rows => try std.testing.expect(!page.hasChoice()),
            .effort, .permissions, .tools => try std.testing.expect(page.panel.cursor.choice != null),
        }
        page.cancelChoice();
        try held.keys("\x1b");
        try held.keys("r");
        try std.testing.expectEqual(@as(usize, @intFromBool(!draft and stopped)), host.starts);
        try std.testing.expectEqualStrings(if (draft) "kept draftr" else if (stopped) "" else "r", held.self.input.composition().bytes);
    }
}

test "chat info inspection refresh preserves a choice and late captures never reopen a closed panel" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    try captureInfo(held, "Before");
    try held.clickStatus();
    try held.keys("\r");
    try captureInfo(held, "After");
    try std.testing.expect(held.self.app_info.hasChoice());
    try held.keys("\x1b");
    try held.keys("\x1b");
    try captureInfo(held, "Late");
    try std.testing.expect(!held.self.panel.open);
    try held.clickStatus();
    try std.testing.expect((try rowWith(held, "Late")) != null);
}

test "SUI-4 late activity inspection cannot cover Settings Keys" {
    const Frame = struct {
        fn text(held: *HeldFrontend) ![]const u8 {
            const width = held.size.width.?;
            const height = held.size.height.?;
            const allocator = held.arena.allocator();
            const surface = try held.root.widget().draw(.{ .arena = allocator, .cell_arena = allocator, .min = .{}, .max = held.size, .cell_size = .{} });
            var screen: vaxis.Screen = try .init(allocator, .{ .rows = height, .cols = width, .x_pixel = 0, .y_pixel = 0 });
            const window: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = width, .height = height, .screen = &screen };
            try surface.render(window, held.root.settings_page.widget());
            var result: std.Io.Writer.Allocating = .init(allocator);
            for (0..height) |row| {
                for (0..width) |col| try result.writer.writeAll(screen.readCell(@intCast(col), @intCast(row)).?.char.grapheme);
                try result.writer.writeByte('\n');
            }
            return result.written();
        }
        fn keys(held: *HeldFrontend) ![]const u8 {
            const shown = try text(held);
            errdefer std.debug.print("Keys frame:\n{s}\n", .{shown});
            try std.testing.expect(held.root.input.layer.settingsOpen());
            try std.testing.expect(held.root.settings_page.shown.referenceOpen());
            try std.testing.expect(!held.self.panel.open);
            try std.testing.expect(std.mem.indexOf(u8, shown, "ctrl+n") != null and std.mem.indexOf(u8, shown, "new chat") != null);
            try std.testing.expect(std.mem.indexOf(u8, shown, "Copy last answer") == null);
            return shown;
        }
    };
    for ([_]vxfw.MaxSize{.{ .width = 140, .height = 40 }}) |size| {
        var checkpoint: []const u8 = "fixture";
        errdefer std.debug.print("late inspection width={d} checkpoint={s}\n", .{ size.width.?, checkpoint });
        const fixture = try FeedFixture.create();
        defer fixture.destroy();
        const held = fixture.held;
        const self = &held.self;
        held.size = size;
        checkpoint = "opening";
        try fixture.page(.opening, &.{.{ .key = 1, .text = "answer before inspection\n" }}, true, true);
        checkpoint = "open info";
        try captureInfo(held, "Before");
        try held.clickStatus();
        try std.testing.expect(self.panel.open and self.panel.status.owed);
        try std.testing.expect(std.mem.indexOf(u8, try held.shown(), "Copy last answer") != null);

        checkpoint = "freeze activity";
        const job = self.freeze(self.activityRead());
        try std.testing.expect(job.request.read.activity.scan.open_status and job.request.read.activity.scan.watch_status);
        status_page.sample(job.env.status_taken.?);
        try job.env.status_taken.?.label.set("Late inspection");
        job.result.status = true;
        try self.launchWith(job, struct {
            fn complete(_: *anyopaque, _: *Task) !void {}
        }.complete);
        checkpoint = "close info";
        try held.keys("\x1b");
        try std.testing.expect(!self.panel.open);
        var ctx = held.context();
        checkpoint = "open settings";
        try held.root.openSettings(&ctx);
        _ = try Frame.text(held);
        held.root.settings_page.select(.keys);
        try @import("testing/app_events.zig").send(&ctx, "\r", held.root.widget(), held.root.settings_page.widget());
        checkpoint = "keys before";
        const before = try Frame.keys(held);
        checkpoint = "settle";
        try self.settleReader();
        checkpoint = "keys after";
        const after = try Frame.keys(held);
        try std.testing.expectEqualStrings(before, after);
        try std.testing.expectEqualStrings("Late inspection", self.panel.status.pages[self.panel.status.shown.?].label.slice());
        const next = try Frame.keys(held);
        try std.testing.expectEqualStrings(before, next);
    }
}

test "chat info saves typed edits without touching the draft and reports refusal on the field" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    try captureInfo(held, "Fix retry deadline");
    try held.keys("kept draft");
    try held.clickStatus();
    try held.keys("\x1b[B\r\x1b[B\r");
    try std.testing.expectEqual(ChatInfo.Edit{ .permission = .ask }, held.self.pending.edit().?);
    try std.testing.expectEqualStrings("kept draft", held.self.input.composition().bytes);
    try std.testing.expect(held.self.pending.command() == null);
    try held.keys("\x1b");
    try std.testing.expect(!held.self.panel.open);
    _ = held.self.pending.takeEdit();
    held.self.panel.save = .saved;
    try captureInfo(held, "Renamed");
    var ctx = held.context();
    held.self.app_info.present(held.self.infoProps(held.self.nowMs()));
    try held.self.app_info.widget().handleEvent(&ctx, .tick);
    try std.testing.expect(held.self.app_info.rows.saving == null);
    try held.clickStatus();
    held.self.chat.inspection.update(.launched);
    try held.keys("\r\r");
    try std.testing.expect((try rowWith(held, "couldn't save")) != null);
    try std.testing.expectEqualStrings("kept draft", held.self.input.composition().bytes);
    held.self.chat.inspection.update(.ended);
}

test "app settings starts the overview's run and keeps the original submission; Esc is the run's" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    var overview: ArchiveOverview = .{ .state = undefined };
    try overview.init();
    defer overview.deinit();
    held.self.lender = overview.lender();
    const self = &held.self;
    const original = self.input.submitText("original indeterminate model input");
    self.submission.core.intent = .{ .message = original };
    self.submission.core.progress.state = .unconfirmed;
    self.submission.core.key = @splat('K');
    self.submission.core.retry = @splat('K');
    for ([_]session_upgrade.After{ .open, .blocked }) |after| {
        overview.state.upgrade = .{ .after = after };
        self.submission.core.retry = @splat('K');
        _ = try overview_view.step(&overview.state, .{ .start_upgrade = .{ .switching = false, .busy = .{} } });
        try std.testing.expect(overview.state.upgrade.run.? == .checking);
        try std.testing.expectEqualStrings("", self.input.composition().bytes);
        try std.testing.expect(self.pending.command() == null);
        try std.testing.expectEqual(session_upgrade.Phase.quiescing, self.upgradePhase());
        try held.settle();
        try std.testing.expect(self.submission.core.retry == null);
        const said = self.lender.line(self.lender.context, self.chatReference(), false);
        try std.testing.expect(said.notice == null);
        _ = try overview_view.step(&overview.state, .{ .start_upgrade = .{ .switching = false, .busy = .{} } });
        try std.testing.expect(overview.state.upgrade.run.? == .checking);
        try held.keys("keep\x1b");
        try std.testing.expectEqual(@as(usize, 1), overview.cancels);
        overview.cancels = 0;
        try std.testing.expectEqualStrings("keep", self.input.composition().bytes);
        try std.testing.expect(self.presence == .here);
        try held.keys("\x15");
        _ = try overview_view.step(&overview.state, .{ .upgrade = .{ .ended = .{ .how = .cancelled, .outcome = .unchanged } } });
    }
    try std.testing.expectEqualStrings("original indeterminate model input", try self.input.message(original));
    try std.testing.expectEqualStrings(&@as([36]u8, @splat('K')), &self.submission.facts().view.?.key);
    try std.testing.expectEqual(Submission.State.unconfirmed, self.submission.facts().view.?.state);
    try std.testing.expectEqual(@as(usize, 0), overview.host_inputs);
}

test "a run quiesces the conversation's Client work, and its end holds Host requests until the conversation reads again" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    try std.testing.expect(self.atRest() and !self.upgradeHeld());
    armActivityRead(held);
    try startReader(held, RowWorkers.ok);
    try std.testing.expect(held.upgrade.start());
    try std.testing.expectEqual(.waiting, (try self.update(.allow_margin)).phase);
    try std.testing.expect(self.atRest());
    held.upgrade.stand(.{ .ended = .{ .how = .cancelled, .outcome = .unchanged } });
    held.upgrade.reobserved();
    try std.testing.expectEqual(session_upgrade.Phase.reobserving, self.upgradePhase());
    try held.keys("not yet\r");
    try std.testing.expect(self.submission.facts().view == null);
    try std.testing.expectEqualStrings("not yet", self.input.composition().bytes);
    try say_text.expect(session_upgrade.refusal(.reobserving), self.notice.current(self.nowMs()).?);
    self.notice.update(.dismiss);
    try std.testing.expect(std.mem.indexOf(u8, try held.shown(), session_upgrade.rereading) != null);
    armActivityRead(held);
    try startReader(held, RowWorkers.ok);
    _ = try self.update(.allow_margin);
    try std.testing.expect(!self.upgradeHeld());
    try std.testing.expect(std.mem.indexOf(u8, try held.shown(), session_upgrade.rereading) == null);
}

test "app settings Upgrade admission includes pending typed chat edits and commands" {
    for ([_][3]bool{ .{ false, false, false }, .{ true, false, false }, .{ false, true, false }, .{ false, false, true } }) |facts| {
        const typed, const command, const running = facts;
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        try held.keys("kept draft");
        if (typed) try self.pending.queueEdit(.{ .permission = .ask });
        if (command) self.pending.queueCommand("/requests");
        self.chat.inspection.busy = running;
        try std.testing.expectEqual(!typed and !command and !running, self.busy().admits());
        try std.testing.expectEqual(typed, self.pending.edit() != null);
        try std.testing.expectEqual(command, self.pending.command() != null);
        try std.testing.expectEqual(running, self.chat.status().inspecting);
        try std.testing.expectEqualStrings("kept draft", self.input.composition().bytes);
        _ = self.pending.takeEdit();
        self.chat.inspection.update(.ended);
    }
}

test "a conversation is at rest for an Upgrade only with no work running or finished and not yet joined" {
    const Worker = struct {
        fn read(_: *anyopaque, task: *Task) !void {
            while (!task.cancellation.stopped.load(.acquire)) std.Thread.yield() catch {};
            return error.Cancelled;
        }
        fn idle(_: *anyopaque, _: *Task) !void {}
        fn completed(reader: *Task) bool {
            return reader.completed();
        }
    };
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    try std.testing.expect(self.atRest());
    try self.launchWith(&self.job, Worker.read);
    try std.testing.expect(!self.atRest());
    self.reader.cancel();
    _ = self.joinReader();
    try std.testing.expect(self.atRest());
    try self.launchWith(&self.job, Worker.idle);
    try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), &self.reader, Worker.completed);
    try std.testing.expect(!self.atRest());
    _ = self.joinReader();
    try std.testing.expect(self.atRest());
}

test "an Upgrade hold refuses commands without losing their drafts" {
    for ([_][]const u8{"/requests"}) |line| {
        errdefer std.debug.print("line={s}\n", .{line});
        const held = try HeldFrontend.create();
        defer held.destroy();
        var overview: ArchiveOverview = .{ .state = undefined };
        try overview.init();
        defer overview.deinit();
        held.self.lender = overview.lender();
        const self = &held.self;
        _ = try overview_view.step(&overview.state, .{ .start_upgrade = .{ .switching = false, .busy = .{} } });
        try std.testing.expect(overview.state.upgrading());
        try held.keys(line);
        try held.keys("\r");
        try std.testing.expect(self.pending.command() == null);
        try std.testing.expectEqualStrings(line, self.input.composition().bytes);
        try std.testing.expectEqual(.waiting, (try self.update(.allow_margin)).phase);
        try std.testing.expect(self.atRest());
    }
}

test "an Upgrade's hold shows no permission card and sends no decision, shown or prepared" {
    for (0..3) |hold| for ([_]bool{ false, true }) |shown| for ([_]bool{ false, true }) |ticked| {
        errdefer std.debug.print("hold={d} shown={} ticked={}\n", .{ hold, shown, ticked });
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        var file: ?std.Io.File = null;
        defer if (file) |open| open.close(std.testing.io);
        if (shown) {
            file = try held.adopt(3);
            try std.testing.expectEqual(@as(?u64, 0xa), self.app_consent.actionId());
        } else {
            self.app_consent.apply(.{ .prepared = 0xa });
            self.chat.live.work.first_action = 0xa;
        }
        held.upgrade = heldUpgrade(hold, .{ .reobserving, .blocked });
        if (ticked) try held.settle();
        if (ticked) try std.testing.expect(!self.app_consent.asking() and self.app_consent.ready() == null);
        try stepKeys(held, "\r");
        try std.testing.expect(self.submission.facts().view == null and self.submission.task.thread == null);
        try held.settle();
        try std.testing.expect(!self.app_consent.asking());
        try std.testing.expect(self.submission.facts().view == null and self.submission.task.thread == null);
    };
}

test "an Upgrade hold refuses a fresh Message without clearing its draft" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    held.upgrade = .{ .run = .checking };
    try held.keys("never send before safe reattachment\r");
    try std.testing.expect(held.self.submission.facts().view == null);
    try std.testing.expect(held.self.submission.task.thread == null);
    try std.testing.expectEqualStrings("never send before safe reattachment", held.self.input.composition().bytes);
}

const ArchiveOverview = struct {
    state: overview_view.State,
    storage: *overview_view.Storage = undefined,
    archives: usize = 0,
    last_origin: overview_view.RequestOrigin = undefined,
    pins: usize = 0,
    pin_requested: ?bool = null,
    stops: usize = 0,
    action_stops: usize = 0,
    stopped_action: u64 = 0,
    host_inputs: usize = 0,
    cancels: usize = 0,
    archived: ?overview_view.Reference = null,
    requested: bool = true,

    fn init(self: *ArchiveOverview) !void {
        self.storage = try .create(std.testing.allocator);
        self.state.init(self.storage, .{ .home = "/home" });
    }

    fn deinit(self: *ArchiveOverview) void {
        self.storage.destroy(std.testing.allocator);
    }

    fn step(raw: *anyopaque, event: overview_view.Conversed) !overview_view.IntentAdmission {
        const input = event.input;
        const self: *ArchiveOverview = @ptrCast(@alignCast(raw));
        switch (input) {
            .other, .configure, .chat_read, .cancel_upgrade, .upgrade_failed => {},
            .stop, .stop_action, .archive, .unarchive, .pin => self.host_inputs += 1,
        }
        const effects = try overview_view.step(&self.state, .{ .conversed = event });
        for (effects.slice()) |effect| switch (effect) {
            .archive => |request| {
                self.last_origin = request.origin;
                self.archives += 1;
                self.archived = request.target.reference;
                self.requested = request.target.archived;
            },
            .pin => |request| {
                try std.testing.expectEqualStrings("k7m2qx", &request.target.reference);
                self.last_origin = request.origin;
                self.pins += 1;
                self.pin_requested = request.target.pinned;
            },
            .stop => self.stops += 1,
            .stop_action => |request| {
                self.last_origin = request.origin;
                self.action_stops += 1;
                self.stopped_action = request.target.action;
            },
            .cancel_upgrade => self.cancels += 1,
            else => return error.TestUnexpectedEffect,
        };
        return effects.intent_admission;
    }

    fn line(raw: *anyopaque, reference: overview_view.Reference, can_stop: bool) Lender.Said {
        const self: *ArchiveOverview = @ptrCast(@alignCast(raw));
        return overview_view.conversation(&self.state, reference, can_stop);
    }

    fn connection(raw: *anyopaque, _: ?overview_view.Reference) client_core.Connection {
        const self: *ArchiveOverview = @ptrCast(@alignCast(raw));
        return .{ .upgrading = self.state.upgrade };
    }

    fn observed(raw: *anyopaque, observed_chat: overview_view.Observed) !void {
        const self: *ArchiveOverview = @ptrCast(@alignCast(raw));
        const effects = try overview_view.step(&self.state, .{ .observed = observed_chat });
        try std.testing.expectEqual(@as(usize, 0), effects.len);
    }

    fn lender(self: *ArchiveOverview) Lender {
        return .{ .context = self, .step = ArchiveOverview.step, .line = ArchiveOverview.line, .observed = ArchiveOverview.observed, .connection = ArchiveOverview.connection };
    }
};

test "one settled stop read updates the chat and its list row without a listing" {
    const fixture = try FeedFixture.createWithDrafts("k7m2qx", null);
    defer fixture.destroy();
    const held = fixture.held;
    const self = &held.self;
    var overview: ArchiveOverview = .{ .state = undefined };
    try overview.init();
    defer overview.deinit();
    try overview_view.testPolling(&overview.state, 1000, .{ .instance = @splat(0xab), .started_at = 1, .slots = 2, .slots_in_use = 0 });
    const ref = "k7m2qx".*;
    const stopping: protocol.WorkState = .{ .stopping = .{ .since = 1 } };
    const stopped: protocol.session_work.Work = .{ .state = .{ .stopped = .{ .since = 2, .cause = .stop } }, .turn = 7 };
    _ = try overview_view.step(&overview.state, .{ .list = .{ .page = .{
        .rows = &.{.{ .read_version = .{ .instance = @splat(0xab), .generation = 1 }, .reference = ref, .provider = @import("connection_name.zig").Name.parse("codex").?, .label = "Stop the slow job", .state = stopping, .state_change_at = 1, .subtree_state_change_at = 1, .descendant_count = 0, .descendant_needs_you_count = 0, .turn = 7 }},
        .answer = .{ .delta = .full, .since = .{ .instance = @splat(0xab), .generation = 1 } },
    } } });
    _ = try overview_view.step(&overview.state, .{ .conversation = ref });
    self.lender = overview.lender();
    self.chat.live.work.state = stopping;
    const job = self.freeze(self.activityRead());
    const text = "▪ Stopped\n";
    try fixture.file.writePositionalAll(std.testing.io, text, 0);
    job.result = .{
        .page = job.request.read.activity.scan.page,
        .work = .{ .read_version = .{ .instance = @splat(0xab), .generation = 2 }, .work = stopped },
        .row_count = 1,
        .new_rows = 1,
        .at_start = true,
        .at_end = true,
        .low = .{ .position = 1 },
        .high = .{ .position = 1 },
        .cursor = .{ .position = 1, .end = 1 },
    };
    job.result.rows[0] = .{ .key = .{ .position = 1 }, .offset = 0, .length = text.len, .tight = false };
    try self.launchWith(job, struct {
        fn complete(_: *anyopaque, _: *Task) !void {}
    }.complete);
    try self.settleReader();
    const chat = try held.shown();
    try std.testing.expect(std.mem.indexOf(u8, chat, "▪ Stopped") != null);
    try std.testing.expect(std.mem.indexOf(u8, chat, "Stopping") == null);
    try std.testing.expectEqualDeep(stopped.state, self.chat.live.work.state);
    const row = overview.state.find(ref).?;
    try std.testing.expectEqualDeep(stopped.state, overview.state.workOf(row).state);
    try std.testing.expectEqual(stopped.turn, overview.state.workOf(row).turn);
    try std.testing.expect(!ArchiveOverview.line(&overview, "k7m2qx".*, false).stoppable);
    try std.testing.expectEqual(@as(usize, 0), overview.state.summary.counts.working);
}

const UnusedArchiveCommand = struct {
    var calls: usize = 0;

    fn command(_: std.process.Init, _: client.ReadContext, _: []const u8, _: []const u8, _: []u8) !void {
        calls += 1;
        return error.TestUnexpectedCommand;
    }
};

test "Ctrl-X stops at once beside a typed slash archive, and Enter then archives" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    var overview: ArchiveOverview = .{ .state = undefined };
    try overview.init();
    defer overview.deinit();
    held.self.lender = overview.lender();
    held.self.line.read = .{ .revision = 1, .end = 1 };
    held.self.chat.live.work.state = .{ .working = .{ .since = 1 } };
    held.self.chat.live.work.actions.stop = true;
    try held.keys("/archive\x18");
    try std.testing.expectEqual(@as(usize, 1), overview.stops);
    try std.testing.expectEqual(@as(usize, 0), overview.archives);
    try std.testing.expectEqualStrings("/archive", held.self.input.composition().bytes);
    try held.keys("\r");
    try std.testing.expectEqual(@as(usize, 1), overview.archives);
    try std.testing.expectEqualStrings("", held.self.input.composition().bytes);
}

test "conversation slash archive archives a busy Session at once and consumes only its submitted command" {
    for ([_]bool{ false, true }) |completion| {
        const held = try HeldFrontend.withSkillsFor("k7m2qx");
        defer held.destroy();
        var overview: ArchiveOverview = .{ .state = undefined };
        try overview.init();
        defer overview.deinit();
        held.self.lender = overview.lender();
        held.self.line.read = .{ .revision = 1, .end = 1 };
        held.self.command = UnusedArchiveCommand.command;
        UnusedArchiveCommand.calls = 0;
        held.self.chat.live.work.state = .{ .working = .{ .since = 1 } };
        held.self.chat.live.work.actions.stop = true;
        const original = held.self.input.submitText("retained original");
        for (0..2) |attempt| {
            errdefer std.debug.print("slash archive completion={} attempt={d} draft={s} notice={s}\n", .{ completion, attempt, held.self.input.composition().bytes, if (held.self.notice.pending()) |said| said.words else "" });
            try held.keys(if (completion) "/arch" else "/archive");
            if (completion) try held.settle();
            try held.keys("\r");
            try std.testing.expectEqual(@as(usize, 1), overview.archives);
            try std.testing.expectEqualStrings("", held.self.input.composition().bytes);
            try std.testing.expect(held.self.pending.command() == null);
        }
        try std.testing.expectEqual(@as(usize, 0), UnusedArchiveCommand.calls);
        try std.testing.expectEqualStrings("k7m2qx", &overview.archived.?);
        try std.testing.expect(overview.requested);
        try std.testing.expectEqual(protocol.SessionArchiveState.active, held.self.line.archive_state);
        try std.testing.expectEqualStrings("retained original", try held.self.input.message(original));
        try std.testing.expect(held.self.submission.facts().view == null);
    }
}

test "conversation slash archive and restore share one pending or unknown ledger and recovery handle" {
    for ([_]bool{ false, true }) |restore| {
        const unknown = restore;
        const held = try HeldFrontend.createWithDrafts("k7m2qx", null);
        defer held.destroy();
        var overview: ArchiveOverview = .{ .state = undefined };
        try overview.init();
        defer overview.deinit();
        held.self.lender = overview.lender();
        held.self.line.read = .{ .revision = 1, .end = 1 };
        held.self.line.archive_state = if (restore) .archived else .active;
        held.self.command = UnusedArchiveCommand.command;
        UnusedArchiveCommand.calls = 0;
        try held.keys(if (restore) "/unarchive\r" else "/archive\r");
        try std.testing.expectEqual(@as(usize, 1), overview.archives);
        try std.testing.expectEqual(!restore, overview.requested);
        try std.testing.expectEqualStrings("k7m2qx", &overview.archived.?);
        try std.testing.expectEqualStrings("", held.self.input.composition().bytes);
        if (unknown) _ = try overview_view.step(&overview.state, .{ .mutation = .{ .origin = overview.last_origin, .outcome = .{ .unconfirmed = "saved-archive-handle" } } });
        held.self.line.archive_state = if (restore) .active else .archived;
        try held.keys(if (restore) "/archive\r" else "/unarchive\r");
        try std.testing.expectEqual(@as(usize, 1), overview.archives);
        try std.testing.expectEqual(@as(usize, 1), overview.state.request_count);
        try std.testing.expect(held.self.pending.command() == null);
        try std.testing.expect(!held.self.input.lent());
        try std.testing.expect(held.self.submission.facts().view == null);
        try std.testing.expectEqual(@as(usize, 0), UnusedArchiveCommand.calls);
        if (unknown) {
            var bytes: [1024]u8 = undefined;
            var out = std.Io.Writer.fixed(&bytes);
            try overview_view.writeDeparture(&overview.state, null, &out);
            try std.testing.expectEqualStrings("rui: Restore for k7m2qx is unconfirmed. Check with rui request inspect saved-archive-handle\n" ++
                "To resend, run rui request recover saved-archive-handle\n", out.buffered());
        }
    }
}

test "SUI-25 archive slash verbs follow observed chat state and preserve command custody" {
    {
        const held = try HeldFrontend.withEmptySkills();
        defer held.destroy();
        var overview: ArchiveOverview = .{ .state = undefined };
        try overview.init();
        defer overview.deinit();
        held.self.lender = overview.lender();
        held.self.chat.update(.created);
        try held.keys("/archive\r");
        try std.testing.expectEqual(@as(usize, 0), overview.archives);
        try std.testing.expectEqual(@as(usize, 0), overview.host_inputs);
        try std.testing.expectEqualStrings("Archive actions are available once the chat opens.", try barShows(held));
        try std.testing.expect(held.self.submission.facts().view == null);
    }

    const InputPath = enum { tab, click, enter };
    for (std.enums.values(InputPath)) |path| {
        const held = try HeldFrontend.withEmptySkills();
        defer held.destroy();
        var overview: ArchiveOverview = .{ .state = undefined };
        try overview.init();
        defer overview.deinit();
        held.self.lender = overview.lender();
        held.self.line.read = .{ .revision = 1, .end = 1 };
        held.self.line.archive_state = .active;
        const draft = if (path == .enter) "/archive" else "/arch";
        try held.keys(draft);
        _ = try held.draw();
        const pick = held.self.menu.drawnPick().?;
        try std.testing.expectEqualStrings("/archive", held.self.menu.shown.?.list.entries[pick.index].shown);
        held.self.line.archive_state = .archived;
        switch (path) {
            .tab => try held.keys("\t"),
            .click => {
                var ctx = held.context();
                try appSelectCommand(&held.self, &ctx, pick);
            },
            .enter => try held.keys("\r"),
        }
        try std.testing.expectEqual(@as(usize, 0), overview.archives);
        try std.testing.expectEqual(@as(usize, 0), overview.host_inputs);
        try std.testing.expectEqual(@as(usize, 0), overview.state.request_count);
        try std.testing.expectEqualStrings(if (path == .enter) "" else draft, held.self.input.composition().bytes);
        if (path == .enter) try std.testing.expectEqualStrings("This chat is already archived.", try barShows(held));
        try std.testing.expect(held.self.submission.core.intent == null);
    }
}

test "conversation slash archive errors propagate and consume only the submitted line" {
    const Failed = struct {
        fn step(_: *anyopaque, event: overview_view.Conversed) !overview_view.IntentAdmission {
            const input = event.input;
            if (input == .archive or input == .unarchive) return error.TestArchiveDispatchFailed;
            return .refused;
        }
    };
    for ([_][]const u8{"/archive\r"}) |command| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        held.self.lender.step = Failed.step;
        held.self.line.read = .{ .revision = 1, .end = 1 };
        held.self.line.archive_state = .active;
        const original = held.self.input.submitText("original");
        try std.testing.expectError(error.TestArchiveDispatchFailed, held.keys(command));
        try std.testing.expectEqualStrings("", held.self.input.composition().bytes);
        try std.testing.expectEqualStrings("original", try held.self.input.message(original));
        try std.testing.expect(held.self.pending.command() == null);
    }
}

test "upgrade holds refuse slash archive commands without consuming custody" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    var overview: ArchiveOverview = .{ .state = undefined };
    try overview.init();
    defer overview.deinit();
    held.self.lender = overview.lender();
    held.self.line.read = .{ .revision = 1, .end = 1 };
    held.self.chat.live.work.state = .{ .working = .{ .since = 1 } };
    const original = held.self.input.submitText("original request");
    held.self.submission.core.intent = .{ .message = original };
    held.self.submission.core.progress.state = .unconfirmed;
    held.self.submission.core.key = @splat('H');
    try held.keys("/archive");
    const before = held.self.input.composition();
    const revision = held.self.input.revision;
    overview.state.upgrade = heldUpgrade(0, .{ .blocked, .reobserving });
    try held.keys("\r");
    try std.testing.expectEqual(@as(usize, 0), overview.host_inputs);
    try std.testing.expectEqual(@as(usize, 0), overview.archives);
    try std.testing.expectEqual(@as(usize, 0), overview.stops);
    try std.testing.expectEqual(@as(usize, 0), overview.state.request_count);
    try std.testing.expectEqualStrings("/archive", held.self.input.composition().bytes);
    try std.testing.expectEqual(before.cursor, held.self.input.composition().cursor);
    try std.testing.expectEqual(revision, held.self.input.revision);
    try std.testing.expectEqualStrings("original request", try held.self.input.message(original));
    try std.testing.expectEqualStrings(&@as([36]u8, @splat('H')), &held.self.submission.facts().view.?.key);
    try std.testing.expect(held.self.pending.command() == null);
    try std.testing.expect(held.self.reader.thread == null and held.self.submission.task.thread == null);
}

test "upgrade reobservation retains a refused archive command from the completion list" {
    for ([_][]const u8{"/arch"}) |line| {
        const held = try HeldFrontend.withEmptySkills();
        defer held.destroy();
        var overview: ArchiveOverview = .{ .state = undefined };
        try overview.init();
        defer overview.deinit();
        held.self.lender = overview.lender();
        held.self.line.read = .{ .revision = 1, .end = 1 };
        held.self.line.archive_state = .active;
        try held.keys(line);
        try held.settle();
        overview.state.upgrade.after = .reobserving;
        try held.keys("\r");
        try std.testing.expectEqualStrings("/archive", held.self.input.composition().bytes);
        try std.testing.expectEqual(@as(usize, 0), overview.host_inputs);
        try std.testing.expectEqual(@as(usize, 0), overview.state.request_count);
    }
}

test "malformed UTF-8 rejects its line, and typing after it reaches the draft" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    try held.settle();
    for ([_][]const u8{ "\xc3(\r", "\xc3\r" }) |invalid| {
        errdefer std.debug.print("invalid={x}\n", .{invalid});
        try held.keys(invalid);
        try held.settle();
        const shown = try held.shown();
        try std.testing.expect(std.mem.indexOf(u8, shown, "Input rejected; nothing sent.") != null);
        try std.testing.expect(!held.self.input.lent());
        try held.keys("hi");
        try held.settle();
        try std.testing.expectEqualStrings("hi", held.self.input.composition().bytes);
        try std.testing.expect(std.mem.indexOf(u8, try held.shown(), "hi") != null);
        try held.keys("\x15");
        try held.settle();
    }
}

test "Shift-Enter sent as ESC CR adds a line to the Session draft and sends nothing" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    try held.settle();
    try held.keys("one\x1b\rtwo");
    try held.settle();
    try std.testing.expectEqualStrings("one\ntwo", held.self.input.composition().bytes);
    try std.testing.expect(!held.self.input.lent());
    try std.testing.expect(held.self.presence == .here);
}

test "a card taller than the screen stays scrollable without instruction lines" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    held.size = .{ .width = 100, .height = 30 };
    const file = try held.adopt(32);
    defer file.close(std.testing.io);
    for (0..40) |press| {
        errdefer std.debug.print("press={d}\n{s}\n", .{ press, held.shown() catch "" });
        const shown = try held.shown();
        var last: ?usize = null;
        var at: usize = 0;
        while (std.mem.indexOfPos(u8, shown, at, "row ")) |found| : (at = found + 4) last = try std.fmt.parseInt(usize, shown[found + 4 ..][0..3], 10);
        const hidden = 31 - last.?;
        try std.testing.expect(std.mem.indexOf(u8, shown, "more lines · shift+↓") == null);
        if (hidden == 0) {
            try std.testing.expect(std.mem.indexOf(u8, shown, "more lines") == null);
            try std.testing.expect(press > 0);
            break;
        }
        try std.testing.expect(std.mem.indexOf(u8, shown, " Allow once ") != null);
        try stepKeys(held, "\x1b[1;2B");
        try held.settle();
    } else return error.TestUnexpectedResult;
}

test "required read adapter contexts cannot omit provenance" {
    inline for (.{ Command, Requests, SkillRead }, .{ 1, 1, 0 }) |Callback, index| {
        const signature = @typeInfo(@typeInfo(Callback).pointer.child).@"fn";
        try std.testing.expect(signature.param_types[index].? == client.ReadContext);
    }
    const context = @typeInfo(client.ReadContext).@"struct";
    inline for (context.field_names, context.field_types, context.field_attrs) |name, Type, attrs| {
        if (comptime std.mem.eql(u8, name, "origin")) {
            try std.testing.expect(Type == *client.FailureOrigin);
            try std.testing.expect(attrs.default_value_ptr == null);
        }
    }
}

test "skills transport recovery retains the held page and retries the same prefix after reobservation" {
    const Discovery = struct {
        unavailable: bool = false,
        losses: usize = 0,
        fn held(raw: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return self.unavailable;
        }
        fn lost(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.losses += 1;
            self.unavailable = true;
        }
        fn start(_: *anyopaque, _: *vxfw.EventContext) !bool {
            return false;
        }
        fn notice(_: *anyopaque) ?vxfw.Widget {
            return null;
        }
        fn completed(task: *Task) bool {
            return task.completed();
        }
    };
    const Peer = struct {
        listener: *std.Io.net.Server,
        stopping: std.atomic.Value(bool) = .init(false),
        result: anyerror!void = {},
        fn run(self: *@This()) void {
            self.result = self.serve();
        }
        fn serve(self: *@This()) !void {
            const stream = try self.listener.accept(std.testing.io);
            defer stream.close(std.testing.io);
            if (self.stopping.load(.acquire)) return error.Cancelled;
            var bytes: [4096]u8 = undefined;
            var used: usize = 0;
            while (true) {
                const count = try std.posix.read(stream.socket.handle, bytes[used..]);
                if (count == 0) return error.UnexpectedEof;
                used += count;
                if (std.mem.indexOf(u8, bytes[0..used], "\r\n\r\n")) |end| {
                    const start = std.mem.indexOf(u8, bytes[0..end], "Content-Length: ").? + "Content-Length: ".len;
                    const finish = std.mem.indexOf(u8, bytes[start..end], "\r\n").? + start;
                    if (used == end + 4 + try std.fmt.parseInt(usize, bytes[start..finish], 10)) break;
                }
            }
            try std.testing.expectStringStartsWith(bytes[0..used], "POST /v1/skill-suggestions HTTP/1.1\r\n");
            try std.testing.expect(std.mem.indexOf(u8, bytes[0..used], "\"prefix\":\"re\"") != null);
            const body = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"skill_suggestions\",\"revision\":\"2\",\"total\":\"1\",\"entries\":[{\"name\":\"recap\",\"description\":\"Summarise\"}]}";
            var header: [256]u8 = undefined;
            var out = stream.writer(std.testing.io, &.{});
            try out.interface.writeAll(try std.fmt.bufPrint(&header, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\nX-Rui-Wire-Version: " ++ protocol.wire_version ++ "\r\n\r\n", .{body.len}));
            try out.interface.writeAll(body);
        }
    };
    var fixture: ChromeFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const self = fixture.self;
    defer if (self.dropSkills()) |err| std.debug.panic("skills cleanup failed: {}", .{err});
    const io = std.testing.io;
    var directory = try @import("socket_fixture.zig").Directory.init();
    defer directory.cleanup();
    const root = directory.root[0..directory.root_len];
    var lease = try @import("platform.zig").StoreLease.acquire(io, root);
    defer lease.release();
    try lease.prepareForServing(false);
    self.store = root;
    var discovery: Discovery = .{};
    self.app_hooks.host = .{ .context = &discovery, .held = Discovery.held, .lost = Discovery.lost, .startable = TestHost.never, .start = Discovery.start, .notice = Discovery.notice };
    const old = self.skills.next("old", false).?;
    try std.testing.expect(self.skills.end(old, .{ .answered = .{} }, "old") == .none);
    _ = self.input.replace(.{ .start = 0, .end = 0, .text = "please /re" });
    _ = try self.serviceSkills();
    const first = self.skill_job.ask.read;
    try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(10)), &self.skill_task, Discovery.completed);
    _ = try self.serviceSkills();
    try std.testing.expectError(error.FileNotFound, self.skill_task.result.outcome.?);
    try std.testing.expectEqual(client.FailureOrigin.host_transport, self.skill_task.result.failure_origin);
    try std.testing.expectEqual(@as(usize, 1), discovery.losses);
    try std.testing.expect(self.skill_task.thread == null and self.skills.failed == null and self.skills.pending == null);
    try std.testing.expectEqual(old.read, self.skills.held.?.read);
    _ = try self.serviceSkills();
    try std.testing.expectEqual(first, self.skill_job.ask.read);
    var endpoint = try host_endpoint.claim(io, try .init(std.fs.path.dirname(lease.paths.socket.slice()).?));
    defer endpoint.retire() catch @panic("unable to retire fixture endpoint");
    var listener = try endpoint.listen(.{});
    defer listener.deinit(io);
    var peer: Peer = .{ .listener = &listener };
    const thread = try std.Thread.spawn(.{}, Peer.run, .{&peer});
    var joined = false;
    defer if (!joined) {
        peer.stopping.store(true, .release);
        if ((std.Io.net.UnixAddress.init(lease.paths.socket.slice()) catch unreachable).connect(io)) |wake| wake.close(io) else |_| {}
        thread.join();
    };
    defer self.stop();
    discovery.unavailable = false;
    _ = try self.serviceSkills();
    try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(10)), &self.skill_task, Discovery.completed);
    _ = try self.serviceSkills();
    thread.join();
    joined = true;
    try peer.result;
    try std.testing.expect(self.skill_job.ask.read > first);
    try std.testing.expectEqual(client.FailureOrigin.local, self.skill_task.result.failure_origin);
    try std.testing.expectEqual(@as(usize, 1), discovery.losses);
    try std.testing.expectEqualStrings("recap", self.skills.held.?.page.entries[0].name);
    try std.testing.expectEqualStrings("please /re", self.input.composition().bytes);
    try std.testing.expect(self.skill_task.thread == null and self.presence == .here);
}

const faded_tag = "(faded) ";

fn fadedColumn(screen: *const vaxis.Screen, row: u16) ?usize {
    var col: u16 = 0;
    while (screen.readCell(col, row)) |cell| : (col += 1) {
        const text = cell.char.grapheme.len != 0 and !std.mem.eql(u8, cell.char.grapheme, " ");
        if (text and cell.style.dim and (cell.style.reverse or !std.meta.eql(cell.style.bg, vaxis.Color.default))) return col;
    }
    return null;
}

const ChromeFixture = struct {
    var overview_says: ?Say = null;

    environ: std.process.Environ.Map,
    screen: *Screen,
    tmp: std.testing.TmpDir,
    page: std.Io.File,
    interrupted: client.Cancellation = .{},
    self: *Self,
    root: Root,
    caps: Caps = undefined,
    widget: vxfw.Widget = undefined,
    arena: std.heap.ArenaAllocator,
    ctx: vxfw.EventContext = undefined,

    const Hooks = struct {
        fn leave(_: *anyopaque, _: *vxfw.EventContext, _: Outcome) !void {}
        fn upgrade(_: *anyopaque, _: *vxfw.EventContext) !void {}
        fn copy(_: *anyopaque, _: std.Io.File, _: u64, _: u64) !void {}
        fn open(_: *anyopaque, _: *vxfw.EventContext, _: *const [session_id.bytes]u8) !void {}
    };

    fn init(fixture: *ChromeFixture) !void {
        fixture.caps = .{ .depth = .none };
        fixture.environ = try std.testing.environ.createMap(std.testing.allocator);
        fixture.screen = try std.testing.allocator.create(Screen);
        try fixture.screen.init(std.testing.io, &fixture.environ, false);
        fixture.tmp = std.testing.tmpDir(.{});
        fixture.page = try fixture.tmp.dir.createFile(std.testing.io, "page", .{ .read = true });
        var init_: std.process.Init = undefined;
        init_.io = std.testing.io;
        init_.gpa = std.testing.allocator;
        init_.environ_map = &fixture.environ;
        fixture.self = try std.testing.allocator.create(Self);
        const page = fixture.page;
        var lender = quiet_overview;
        lender.line = struct {
            fn line(_: *anyopaque, _: overview_view.Reference, can_stop: bool) Lender.Said {
                return .{ .notice = ChromeFixture.overview_says, .stoppable = can_stop };
            }
        }.line;
        fixture.self.begin(init_, "unused", "k7m2qx", "unused", .{ .scratch = page, .action = page, .inspection = page, .details = page, .actions = .{ page, page }, .parts = page }, undefined, undefined, undefined, fixture.screen, &fixture.interrupted, lender);
        fixture.root = .{ .overview = empty_app_text.widget(), .list = empty_app_text.widget() };
        fixture.widget = fixture.self.attach(.{ .root = .of(&fixture.root), .context = fixture.self, .leave = Hooks.leave, .copy = Hooks.copy, .on_open = Hooks.open, .caps = &fixture.caps }).widget;
        fixture.self.chat.opening.on(.{ .landed = .opening });
        fixture.screen.feed.at_end = true;
        fixture.screen.feed.at_start = true;
        fixture.self.chat.pace.next_ns = std.math.maxInt(i96);
        fixture.arena = .init(std.testing.allocator);
        fixture.ctx = .{ .io = std.testing.io, .alloc = fixture.arena.allocator(), .cmds = .empty };
        var history: [100 * 20]u8 = undefined;
        var writer = std.Io.Writer.fixed(&history);
        for (0..100) |number| try writer.print("History line {d:0>3}\n", .{number});
        try seedFeed(fixture.screen, writer.buffered());
    }

    fn deinit(fixture: *ChromeFixture) void {
        fixture.arena.deinit();
        std.testing.allocator.destroy(fixture.self);
        fixture.page.close(std.testing.io);
        fixture.tmp.cleanup();
        fixture.screen.deinit();
        std.testing.allocator.destroy(fixture.screen);
        fixture.environ.deinit();
    }

    fn draw(fixture: *ChromeFixture) !vxfw.Surface {
        return fixture.widget.draw(.{ .arena = fixture.arena.allocator(), .cell_arena = fixture.arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 24 }, .cell_size = .{} });
    }

    fn press(fixture: *ChromeFixture, key: vaxis.Key) !void {
        testEnsureQueue(fixture.self);
        if (fixture.root.session == null) try fixture.root.openSession(&fixture.ctx, fixture.self.rootAttachment());
        fixture.ctx.consume_event = false;
        const phase = fixture.ctx.phase;
        defer fixture.ctx.phase = phase;
        fixture.ctx.phase = .capturing;
        try fixture.root.widget().captureEvent(&fixture.ctx, .{ .key_press = key });
        if (!fixture.ctx.consume_event) {
            fixture.ctx.phase = .at_target;
            try fixture.widget.handleEvent(&fixture.ctx, .{ .key_press = key });
        }
    }

    fn now() u64 {
        return @intCast(@max(std.Io.Clock.real.now(std.testing.io).toMilliseconds(), 0));
    }

    fn rows(fixture: *ChromeFixture) ![24][]const u8 {
        return fixture.rowsAtWidth(80);
    }

    fn rowsAtWidth(fixture: *ChromeFixture, width: u16) ![24][]const u8 {
        testEnsureQueue(fixture.self);
        const arena = fixture.arena.allocator();
        const surface = try fixture.widget.draw(.{ .arena = arena, .cell_arena = arena, .min = .{}, .max = .{ .width = width, .height = 24 }, .cell_size = .{} });
        var screen: vaxis.Screen = try .init(arena, .{ .rows = 24, .cols = width, .x_pixel = 0, .y_pixel = 0 });
        const window: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = width, .height = 24, .screen = &screen };
        try surface.render(window, fixture.self.app_input.composer.widget());
        var result: [24][]const u8 = undefined;
        for (&result, 0..) |*line, row| {
            var out: std.Io.Writer.Allocating = .init(arena);
            const faded = fadedColumn(&screen, @intCast(row));
            var col: u16 = 0;
            while (screen.readCell(col, @intCast(row))) |cell| : (col += 1) {
                if (faded == col) try out.writer.writeAll(faded_tag);
                if (cell.char.width == 0 and cell.char.grapheme.len == 0) continue;
                try out.writer.writeAll(if (cell.char.grapheme.len == 0) " " else cell.char.grapheme);
                if (cell.char.width == 2) col += 1;
            }
            line.* = std.mem.trim(u8, out.written(), " ");
        }
        return result;
    }

    fn find(shown: *const [24][]const u8, prefix: []const u8) ?usize {
        for (shown, 0..) |line, row| if (std.mem.startsWith(u8, line, prefix)) return row;
        return null;
    }

    fn findEnding(shown: *const [24][]const u8, suffix: []const u8) ?usize {
        for (shown, 0..) |line, row| if (std.mem.endsWith(u8, line, suffix)) return row;
        return null;
    }

    fn call(operation: u64, ordinal: u64, description: []const u8) View.Live.Entry {
        var value: View.Live.Entry = std.mem.zeroes(View.Live.Entry);
        value.operation = operation;
        value.ordinal = ordinal;
        value.presentation.code = .unresolved;
        value.presentation.sign = @import("tool_presentation.zig").signOf(.unresolved, .done);
        value.presentation.line = @import("tool_presentation.zig").Line.plain(description) catch unreachable;
        return value;
    }
};

test "SUI-33 App Session shell gutter and back control follow list visibility through resize" {
    var fixture: ChromeFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const self = fixture.self;
    self.line = .{ .read = .{ .revision = 1, .end = 1 }, .effort = .low, .context = session_line.Context.atLeft(100), .label = .{} };
    try self.line.label.?.set("demo");
    try self.line.model.set("gpt-5.5");
    _ = self.input.replace(.{ .start = 0, .end = 0, .text = "kept draft" });
    try seedFeed(fixture.screen, TerminalText.user_message_on ++ "Build the docs…\n" ++ TerminalText.user_message_off ++ "✓ Build the docs\n");
    const anchor = fixture.screen.anchor;
    try fixture.root.openSession(&fixture.ctx, fixture.self.rootAttachment());
    const arena = fixture.arena.allocator();
    for ([_]struct { width: u16, column_x: u16, text_x: u16, right_x: u16 }{
        .{ .width = 140, .column_x = 49, .text_x = 116, .right_x = 132 },
        .{ .width = 46, .column_x = 1, .text_x = 28, .right_x = 44 },
        .{ .width = 100, .column_x = 43, .text_x = 82, .right_x = 98 },
        .{ .width = 99, .column_x = 8, .text_x = 75, .right_x = 91 },
        .{ .width = 40, .column_x = 1, .text_x = 22, .right_x = 38 },
    }) |case| {
        const width = case.width;
        const frame = try fixture.root.widget().draw(.{ .arena = arena, .cell_arena = arena, .min = .{}, .max = .{ .width = width, .height = 26 }, .cell_size = .{} });
        var screen: vaxis.Screen = try .init(arena, .{ .cols = width, .rows = 26, .x_pixel = 0, .y_pixel = 0 });
        const window: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = width, .height = 26, .screen = &screen };
        try frame.render(window, self.app_input.composer.widget());
        const wide = width >= 100;
        const start: u16 = if (wide) 41 else 0;
        try std.testing.expectEqual(wide, fixture.root.listVisible());
        if (wide) try std.testing.expectEqualStrings("│", screen.readCell(40, 0).?.char.grapheme);
        var sent: u16 = 0;
        while (sent < 24 and !std.mem.eql(u8, screen.readCell(case.text_x, sent).?.char.grapheme, "B")) sent += 1;
        try std.testing.expect(sent < 24);
        for (start..case.text_x) |col| {
            try std.testing.expectEqualStrings(" ", screen.readCell(@intCast(col), sent).?.char.grapheme);
            try std.testing.expectEqualStrings(" ", screen.readCell(@intCast(col), sent + 1).?.char.grapheme);
        }
        for (start..case.column_x) |col| try std.testing.expectEqualStrings(" ", screen.readCell(@intCast(col), sent + 2).?.char.grapheme);
        try std.testing.expectEqualStrings("✓", screen.readCell(case.column_x, sent + 2).?.char.grapheme);
        const left = case.column_x;
        const right = case.right_x;
        try std.testing.expect(right + 1 < width);
        try std.testing.expectEqual(screen.readCell(start, sent).?.style.bg, screen.readCell(right + 1, sent).?.style.bg);
        var bottom: u16 = 0;
        while (bottom < 26 and !std.mem.eql(u8, screen.readCell(right, bottom).?.char.grapheme, "╯")) bottom += 1;
        try std.testing.expect(bottom < 26);
        try std.testing.expectEqualStrings("╰", screen.readCell(left, bottom).?.char.grapheme);
        try std.testing.expectEqualStrings(if (wide) "g" else "‹", screen.readCell(left + 3, bottom).?.char.grapheme);
        var facts: std.Io.Writer.Allocating = .init(arena);
        for (left + 1..right + 1) |footer_col| try facts.writer.writeAll(screen.readCell(@intCast(footer_col), bottom).?.char.grapheme);
        try std.testing.expect(std.mem.startsWith(u8, facts.written(), if (wide) "─ gpt-5.5 · low" else "─ ‹ gpt-5.5 · low"));
        try std.testing.expect(std.mem.endsWith(u8, facts.written(), "─╯"));
        try std.testing.expect(fixture.root.session.?.eql(fixture.widget));
        try std.testing.expectEqualStrings("kept draft", self.input.composition().bytes);
        try std.testing.expectEqualDeep(anchor, fixture.screen.anchor);
    }
    for ([_]vxfw.Size{ .{ .width = 0, .height = 0 }, .{ .width = 0, .height = 1 }, .{ .width = 1, .height = 1 }, .{ .width = 1, .height = 26 } }) |size| {
        const frame = try fixture.root.widget().draw(.{ .arena = arena, .cell_arena = arena, .min = .{}, .max = .{ .width = size.width, .height = size.height }, .cell_size = .{} });
        try std.testing.expectEqual(size, frame.size);
    }
}

test "App Session shows one tail row above the input: while the model thinks, calls still running stay off it" {
    var fixture: ChromeFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const self = fixture.self;
    const running = [_]View.Live.Entry{ ChromeFixture.call(7, 1, "Read src/overview_view.zig"), ChromeFixture.call(7, 2, "Run zig build test"), ChromeFixture.call(7, 3, "Read docs/using-rui.md") };
    for (running, 0..) |entry, index| self.chat.live.calls.entries[index] = entry;
    self.chat.live.calls.count = running.len;
    self.chat.live.calls.total = 5;
    self.chat.live.work.state = .{ .working = .{ .since = ChromeFixture.now() / 1000 - 12 } };
    self.chat.live.work.actions.stop = true;
    const shown = try fixture.rows();
    const first = ChromeFixture.find(&shown, "◝ Thinking").?;
    try std.testing.expect(std.mem.eql(u8, shown[first], "◝ Thinking · 12s") or std.mem.eql(u8, shown[first], "◝ Thinking · 13s"));
    for ([_][]const u8{ "Read src/overview_view.zig", "Run zig build test", "Read docs/using-rui.md", "more running" }) |gone| {
        for (shown) |line| try std.testing.expect(std.mem.indexOf(u8, line, gone) == null);
    }
    try std.testing.expect(std.mem.startsWith(u8, shown[first + 1], "╭") and std.mem.endsWith(u8, shown[first + 1], "╮"));
    var waiting: usize = 0;
    for (shown) |line| waiting += @intFromBool(std.mem.startsWith(u8, line, "◝ Thinking"));
    try std.testing.expectEqual(@as(usize, 1), waiting);
    self.chat.live.calls = .{};
    self.chat.live.work.state = .{ .idle = .{ .since = 0 } };
    self.chat.live.work.actions.stop = false;
    const idle = try fixture.rows();
    try std.testing.expect(ChromeFixture.find(&idle, "◝") == null and ChromeFixture.find(&idle, "+") == null);
}

test "App Session tail click opens its batch group and a click on the group closes it" {
    var fixture: ChromeFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const self = fixture.self;
    const calls = [_]View.Live.Entry{ ChromeFixture.call(9, 1, "Grep other"), ChromeFixture.call(7, 2, "Read a.zig"), ChromeFixture.call(7, 3, "Read b.zig") };
    for (calls, 0..) |entry, index| self.chat.live.calls.entries[index] = entry;
    self.chat.live.calls.count = calls.len;
    self.chat.live.calls.total = calls.len;
    const Rows = struct {
        fn has(shown: *const [24][]const u8, text: []const u8) bool {
            for (shown) |line| if (std.mem.indexOf(u8, line, text) != null) return true;
            return false;
        }
    };
    const closed = try fixture.rows();
    try std.testing.expect(Rows.has(&closed, "Read b.zig"));
    try std.testing.expect(!Rows.has(&closed, "Read a.zig"));
    const arena = fixture.arena.allocator();
    const Pointer = @import("testing/app_events.zig");
    const tail_frame = try fixture.widget.draw(.{ .arena = arena, .cell_arena = arena, .min = .{}, .max = .{ .width = 80, .height = 24 }, .cell_size = .{} });
    const tail = screenTextPoint(tail_frame, "Read b.zig", 0, 0) orelse return error.MissingTailRow;
    try Pointer.mouse(&fixture.ctx, tail_frame, .{ .col = tail.col, .row = tail.row, .button = .left, .type = .press, .mods = .{} });
    try std.testing.expectEqual(@as(?u64, 7), self.open_group.operation);
    const open = try fixture.rows();
    try std.testing.expect(Rows.has(&open, "Read a.zig"));
    try std.testing.expect(Rows.has(&open, "Read b.zig"));
    const group_frame = try fixture.widget.draw(.{ .arena = arena, .cell_arena = arena, .min = .{}, .max = .{ .width = 80, .height = 24 }, .cell_size = .{} });
    const member = screenTextPoint(group_frame, "Read a.zig", 0, 0) orelse return error.MissingGroupRow;
    try Pointer.mouse(&fixture.ctx, group_frame, .{ .col = member.col, .row = member.row, .button = .left, .type = .press, .mods = .{} });
    try std.testing.expectEqual(@as(?u64, null), self.open_group.operation);
    const reclosed = try fixture.rows();
    try std.testing.expect(!Rows.has(&reclosed, "Read a.zig"));
    try std.testing.expect(Rows.has(&reclosed, "Read b.zig"));
}

fn queuedPresentation() !void {
    var fixture: ChromeFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const self = fixture.self;
    self.chat.live.work.state = .{ .working = .{ .since = ChromeFixture.now() / 1000 } };
    self.chat.live.work.actions.stop = true;
    self.chat.queue.queued = .{ .count = 3, .oldest_position = 50, .newest_admission = 9, .newest_position = 70 };
    self.chat.queue.line = .{ .admission = 9, .line = .{} };
    try self.chat.queue.line.?.line.set("also update docs/using-rui.md");
    const three = try fixture.rows();
    const row = ChromeFixture.find(&three, "(faded)").?;
    try std.testing.expectEqualStrings("(faded) 3 · also update docs/using-rui.md", three[row]);
    try std.testing.expect(std.mem.startsWith(u8, three[row - 3], "◝ Thinking"));
    for ([_]usize{ row - 2, row - 1, row + 1 }) |blank| try std.testing.expectEqualStrings("", three[blank]);
    try std.testing.expect(std.mem.startsWith(u8, three[row + 2], "╭") and std.mem.endsWith(u8, three[row + 2], "╮"));
    for (three) |line| try std.testing.expect(std.ascii.findIgnoreCase(line, "queued") == null);
    self.chat.queue.queued.count = 1;
    self.chat.queue.queued.oldest_position = 70;
    try std.testing.expectEqualStrings("(faded) also update docs/using-rui.md", (try fixture.rows())[row]);
    self.chat.queue.line.?.admission = 8;
    try std.testing.expect(ChromeFixture.find(&(try fixture.rows()), "(faded)") == null);
}

fn optimisticInputRows() !void {
    for ([_]u16{ 46, 140 }) |width| {
        var fixture: ChromeFixture = undefined;
        try fixture.init();
        defer fixture.deinit();
        const self = fixture.self;
        const idle = try fixture.rowsAtWidth(width);
        const original = self.input.submitText("original model input");
        self.submission = .{ .io = std.testing.io, .store = self.store, .directory = self.directory, .input = &self.input, .environment = .empty, .core = .{ .destination = .{ .existing = self.session }, .intent = .{ .message = original }, .key = @splat('K'), .progress = .{ .state = .submitting } } };
        defer self.submission = .{ .io = std.testing.io, .store = self.store, .directory = self.directory, .input = &self.input, .environment = .empty, .core = .{ .destination = .{ .existing = self.session } } };
        const pending = try fixture.rowsAtWidth(width);
        try std.testing.expect(ChromeFixture.find(&pending, "(faded) original model input") != null);
        var messages: usize = 0;
        for (pending) |line| {
            messages += std.mem.count(u8, line, "original model input");
            try std.testing.expect(std.mem.indexOf(u8, line, "Sending") == null);
        }
        try std.testing.expectEqual(@as(usize, 1), messages);
        try std.testing.expect(std.mem.startsWith(u8, idle[21], "╭") and std.mem.endsWith(u8, idle[21], "╮"));
        for (idle[21..24], pending[21..24]) |before, during| try std.testing.expectEqualStrings(before, during);
        self.submission.core.progress.state = .unconfirmed;
        const unconfirmed = try fixture.rowsAtWidth(width);
        errdefer for (unconfirmed, 0..) |line, row| std.debug.print("optimistic width={d} row={d}: {s}\n", .{ width, row, line });
        const message_row = ChromeFixture.find(&unconfirmed, "(faded) original model input");
        const note_row = ChromeFixture.find(&unconfirmed, "Not confirmed · ctrl+r retries original");
        try std.testing.expect(message_row != null);
        try std.testing.expect(note_row != null);
        try std.testing.expect(note_row.? > message_row.?);
        for (idle[21..23], unconfirmed[21..23]) |before, after| try std.testing.expectEqualStrings(before, after);
        try std.testing.expectEqualStrings("original model input", try self.input.message(original));
        self.submission.core.progress.state = .rejected;
        const rejected = try fixture.rowsAtWidth(width);
        try std.testing.expect(ChromeFixture.find(&rejected, "(faded) original model input") != null);
        const rejected_note = ChromeFixture.find(&rejected, "Rejected · /discard");
        try std.testing.expect(rejected_note != null);
        for (idle[21..23], rejected[21..23]) |before, after| try std.testing.expectEqualStrings(before, after);
        _ = self.input.append("next draft");
        _ = try fixture.rowsAtWidth(width);
        try std.testing.expectEqualStrings("next draft", self.input.composition().bytes);
        try std.testing.expectEqualStrings("original model input", try self.input.message(original));
    }
}

test "App Session accepted message refresh keeps the next draft intact without projection" {
    var fixture: ChromeFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const self = fixture.self;
    const original = self.input.submitText("accepted original");
    try self.submission.acceptTestMessage(original, @splat('K'), .{});
    defer _ = self.submission.send(.dispose) catch unreachable;
    _ = self.input.append("next draft");
    self.screen.feed.at_end = false;
    self.chat.opening.on(.{ .landed = .opening });
    try fixture.press(.{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(self.chat.status().opening_owed);
    try std.testing.expectEqualStrings("next draft", self.input.composition().bytes);
    try std.testing.expectEqualStrings("accepted original", self.submission.message().?.text);
    try std.testing.expect(self.submission.core.intent == null and self.submission.task.thread == null);
    self.chat.opening.on(.{ .landed = .opening });
    try fixture.press(.{ .codepoint = 'r', .mods = .{ .ctrl = true } });
    try std.testing.expect(self.chat.status().opening_owed);
    try std.testing.expectEqualStrings("next draft", self.input.composition().bytes);
    try std.testing.expectEqualStrings("accepted original", self.submission.message().?.text);
    try std.testing.expect(self.submission.core.retry == null);
    const shown = try fixture.rows();
    try std.testing.expect(ChromeFixture.find(&shown, "(faded) accepted original") != null);
}

test "SUI-165 a refresh asks the Host about a held accepted Message and settles it on the answer" {
    var fixture: ChromeFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const self = fixture.self;
    for (std.enums.values(Submission.Verdict), 0..) |verdict, round| {
        const key: [36]u8 = @splat(@intCast('A' + round));
        const store = try protocol.Bounded(protocol.max_store_bytes).from("/canonical-store");
        try self.submission.acceptTestMessage(self.input.submitText("accepted original"), key, .{ .store = store });
        defer _ = self.submission.send(.dispose) catch unreachable;
        _ = self.input.append("next draft");
        self.chat.opening.on(.{ .landed = .opening });
        try std.testing.expect(self.freeze(self.activityRead()).request.read.activity.accepted == null);
        self.chat.update(.created);
        try std.testing.expectEqual(key, self.freeze(self.activityRead()).request.read.activity.accepted.?.key);
        try std.testing.expectEqualStrings("/canonical-store", self.job.request.read.activity.accepted.?.store.slice());
        self.notice.update(.withdraw);
        self.job.result.accepted = verdict;
        self.screen.feed.at_end = true;
        try self.applyReader(.complete);
        const released = verdict == .taken or verdict == .stopped;
        try std.testing.expectEqual(!released, self.submission.facts().message_settled);
        const said: []const u8 = switch (verdict) {
            .taken => "Message sent earlier in the conversation",
            .queued => "Message accepted and still queued",
            .unverified => "Message accepted; could not confirm it yet · enter asks again",
            .elsewhere => "Message accepted on another Store; reopen that Store to settle it",
            .stopped => "! Stopped before it ran · send it again to run it",
        };
        if (verdict == .stopped) {
            try say_text.expect(said, self.notice.current(self.nowMs()).?);
            self.notice.update(.dismiss);
        } else try say_text.expect(said, self.notice.pending().?);
        try std.testing.expectEqualStrings("next draft", self.input.composition().bytes);
        self.notice.update(.withdraw);
        self.job.result.accepted = verdict;
        self.screen.feed.at_end = true;
        try self.applyReader(.complete);
        try std.testing.expectEqual(released, self.notice.pending() == null and self.notice.current(self.nowMs()) == null);
        self.input.clear();
    }
}

fn optimisticEnteredFrame() !void {
    var fixture: ChromeFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const self = fixture.self;
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const directory = path[0..try fixture.tmp.dir.realPath(std.testing.io, &path)];
    self.directory = directory;
    self.submission.directory = directory;
    defer {
        _ = self.submission.send(.cancel) catch unreachable;
        _ = self.submission.join();
        self.submission.close();
    }
    for ("hi") |byte| try fixture.press(.{ .codepoint = byte, .text = &.{byte} });
    try fixture.press(.{ .codepoint = vaxis.Key.enter });
    const shown = try fixture.rows();
    try std.testing.expectEqualStrings("", self.input.composition().bytes);
    try std.testing.expect(ChromeFixture.find(&shown, "(faded) hi") != null);
    for (shown) |line| try std.testing.expect(std.mem.indexOf(u8, line, "Sending") == null);
    try std.testing.expectEqual(session_chrome.Tone.quiet, self.chrome.status.bar.tone);
}

test "App Session's status bar never says Sent: an accepted Message's row is its feedback, at the latest view and scrolled back" {
    var fixture: ChromeFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const self = fixture.self;
    try std.testing.expect(std.mem.startsWith(u8, (try fixture.rows())[23], "╰─ ‹"));
    try std.testing.expect(std.mem.indexOf(u8, (try fixture.rows())[23], "k7m2qx") == null);
    try std.testing.expect(std.mem.indexOf(u8, (try fixture.rows())[23], "alt+i info") == null);
    ChromeFixture.overview_says = Say.quiet("Port overview to vxfw finished");
    defer ChromeFixture.overview_says = null;
    try std.testing.expect(ChromeFixture.findEnding(&try fixture.rows(), "Port overview to vxfw finished ─╯") != null);
    ChromeFixture.overview_says = null;
    self.chat.live.work.state = .{ .working = .{ .since = ChromeFixture.now() / 1000 } };
    self.chat.live.work.actions.stop = true;
    self.chat.queue.queued = .{ .count = 1, .oldest_position = 70, .newest_admission = 9, .newest_position = 70 };
    self.chat.queue.line = .{ .admission = 9, .line = .{} };
    try self.chat.queue.line.?.line.set("also update docs/using-rui.md");
    const latest = try fixture.rows();
    try std.testing.expect(ChromeFixture.find(&latest, "(faded) also update docs/using-rui.md") != null);
    for (latest) |row| try std.testing.expect(std.mem.indexOf(u8, row, "Sent") == null);
    try fixture.press(.{ .codepoint = vaxis.Key.up, .mods = .{ .shift = true } });
    const browsing = try fixture.rows();
    try std.testing.expect(ChromeFixture.find(&browsing, "(faded)") == null);
    for (browsing) |row| try std.testing.expect(std.mem.indexOf(u8, row, "Sent") == null);
}

test "SessionFrontend Ctrl-X opening notice overrides progress until next key without moving rows" {
    for ([_]u16{ 46, 140 }) |width| {
        var fixture: ChromeFixture = undefined;
        try fixture.init();
        defer fixture.deinit();
        const self = fixture.self;
        self.chat.update(.created);
        const opening = try fixture.rowsAtWidth(width);
        try std.testing.expectEqual(@as(?usize, 23), ChromeFixture.findEnding(&opening, "Opening… ─╯"));
        try std.testing.expectEqualStrings("", self.chrome.status.bar.left.words);
        try fixture.press(.{ .codepoint = 'x', .mods = .{ .ctrl = true } });
        const stopped = try fixture.rowsAtWidth(width);
        try std.testing.expectEqual(@as(?usize, 23), ChromeFixture.findEnding(&stopped, "Session is opening. ─╯"));
        for (stopped) |line| try std.testing.expect(std.mem.indexOf(u8, line, "Opening…") == null);
        for (opening[0..23], stopped[0..23]) |before, during| try std.testing.expectEqualStrings(before, during);
        try std.testing.expect(self.chat.status().opening_owed);
        try std.testing.expect(!self.chrome.stoppable);
        try std.testing.expect(self.submission.core.intent == null and self.submission.task.thread == null);
        const retained = try fixture.rowsAtWidth(width);
        try std.testing.expectEqual(@as(?usize, 23), ChromeFixture.findEnding(&retained, "Session is opening. ─╯"));
        try say_text.expect("Session is opening.", self.notice.current(self.nowMs()).?);
        try fixture.press(.{ .codepoint = 'a', .text = "a" });
        const resumed = try fixture.rowsAtWidth(width);
        try std.testing.expectEqual(@as(?usize, 23), ChromeFixture.findEnding(&resumed, "Opening… ─╯"));
        for (resumed) |line| try std.testing.expect(std.mem.indexOf(u8, line, "Session is opening.") == null);
        for (opening[0..21], resumed[0..21]) |before, after| try std.testing.expectEqualStrings(before, after);
        const idle = std.mem.trimEnd(u8, opening[22], " ");
        const typing = std.mem.trimEnd(u8, resumed[22], " ");
        try std.testing.expect(std.mem.endsWith(u8, idle, "│") and std.mem.endsWith(u8, typing, "│"));
        try std.testing.expect(!std.mem.endsWith(u8, std.mem.trimEnd(u8, idle[0 .. idle.len - "│".len], " "), "a"));
        try std.testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, typing[0 .. typing.len - "│".len], " "), "a"));
        try std.testing.expectEqualStrings("a", self.input.composition().bytes);
        try std.testing.expect(self.notice.current(self.nowMs()) == null);
        try std.testing.expect(self.chat.status().opening_owed);
    }
}

test "App Session's facts row ends with the archive badge while the Session is archived or archiving" {
    var fixture: ChromeFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const self = fixture.self;
    const facts = struct {
        fn row(shown: *const [24][]const u8) []const u8 {
            for (shown) |line| if (std.mem.indexOf(u8, line, "‹ ") != null) return line;
            return "";
        }
    }.row;
    const active = facts(&try fixture.rows());
    try std.testing.expect(std.mem.indexOf(u8, active, "k7m2qx") == null);
    self.line.archive_state = .archived;
    const archived = facts(&try fixture.rows());
    try std.testing.expect(std.mem.indexOf(u8, archived, "‹ Archived") != null);
    try std.testing.expect(std.mem.indexOf(u8, archived, "/unarchive") == null);
}

test "App Session Footer never shows the chat name and clips its facts in terminal cells" {
    var fixture: ChromeFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const self = fixture.self;
    self.line = .{ .read = .{ .revision = 1, .end = 1 }, .effort = .low, .context = session_line.Context.atLeft(100), .label = .{} };
    try self.line.label.?.set("Port the overview to vxfw and keep its key table");
    try self.line.model.set("gpt-6-sol");
    const shown = try fixture.rows();
    try std.testing.expect(std.mem.startsWith(u8, shown[23], "╰─ ‹ gpt-6-sol · low"));
    try std.testing.expect(std.mem.indexOf(u8, shown[23], "Port the overview") == null);
    try std.testing.expectEqualStrings("Port the overview to vxfw and keep its key table", self.titleName());
    try std.testing.expect(session_line.cells(shown[23], .unicode) <= 80);
}

test "App Session retains Permission Decision state past a key and five seconds" {
    var fixture: ChromeFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const self = fixture.self;
    self.submission = .{ .io = std.testing.io, .store = self.store, .directory = self.directory, .input = &self.input, .environment = .empty, .core = .{ .destination = .{ .existing = self.session }, .intent = .{ .decision = .{ .action = 19, .choice = .allow_once } }, .key = @splat('K'), .progress = .{ .state = .submitting } } };
    defer self.submission = .{ .io = std.testing.io, .store = self.store, .directory = self.directory, .input = &self.input, .environment = .empty, .core = .{ .destination = .{ .existing = self.session } } };
    try std.testing.expect(ChromeFixture.findEnding(&try fixture.rows(), "Sending… ─╯") != null);
    self.submission.core.progress.state = .unconfirmed;
    self.notice.update(.{ .show = .{ .say = Say.quiet("Copied 3 lines"), .now_ms = ChromeFixture.now() - 6_000 } });
    try fixture.press(.{ .codepoint = 'a', .text = "a" });
    const unconfirmed = try fixture.rows();
    try std.testing.expect(ChromeFixture.find(&unconfirmed, "! Decision not confirmed") != null);
    try std.testing.expect(std.mem.endsWith(u8, unconfirmed[22], "ctrl+r retries original ─╯"));
    try std.testing.expectEqualStrings("ctrl+r retries original", self.chrome.status.key.label);
    var code: protocol.Bounded(protocol.max_code_bytes) = .{};
    try code.set("x\x1b");
    self.submission.core.progress.state = .rejected;
    try self.presentAdmission(.{ .rejected = .{ .kind = .decision, .code = code } });
    try std.testing.expect(ChromeFixture.find(&try fixture.rows(), "! Decision rejected: x\\x1b") != null);
}

test "SessionFrontend names the unserved provider when the Host refuses a chat Message" {
    var fixture: ChromeFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const self = fixture.self;
    const original = self.input.submitText("original model input");
    self.submission = .{ .io = std.testing.io, .store = self.store, .directory = self.directory, .input = &self.input, .environment = .empty, .core = .{ .destination = .{ .existing = self.session }, .intent = .{ .message = original }, .key = @splat('K'), .progress = .{ .state = .rejected } } };
    defer self.submission = .{ .io = std.testing.io, .store = self.store, .directory = self.directory, .input = &self.input, .environment = .empty, .core = .{ .destination = .{ .existing = self.session } } };
    self.line.provider = @import("connection_name.zig").Name.parse("openai");
    var code: protocol.Bounded(protocol.max_code_bytes) = .{};
    try code.set("model_capability_unavailable");
    try self.presentAdmission(.{ .rejected = .{ .kind = .message, .code = code } });
    const rejected = try fixture.rows();
    const note = ChromeFixture.find(&rejected, "! OpenAI isn't served by this Host.");
    try std.testing.expect(note != null);
    try std.testing.expect(ChromeFixture.find(&rejected, "! Input rejected") == null);
}

test "SessionFrontend attached rejection keeps its code until discard past a key and five seconds" {
    var fixture: ChromeFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const self = fixture.self;
    const original = self.input.submitText("original model input");
    self.submission = .{ .io = std.testing.io, .store = self.store, .directory = self.directory, .input = &self.input, .environment = .empty, .core = .{ .destination = .{ .existing = self.session }, .intent = .{ .message = original }, .key = @splat('K'), .progress = .{ .state = .rejected } } };
    defer self.submission = .{ .io = std.testing.io, .store = self.store, .directory = self.directory, .input = &self.input, .environment = .empty, .core = .{ .destination = .{ .existing = self.session } } };
    var code: protocol.Bounded(protocol.max_code_bytes) = .{};
    try code.set("message_too_long");
    try self.presentAdmission(.{ .rejected = .{ .kind = .message, .code = code } });
    try fixture.press(.{ .codepoint = 'a', .text = "a" });
    self.notice.update(.{ .show = .{ .say = Say.quiet("Copied 3 lines"), .now_ms = ChromeFixture.now() - 6_000 } });
    const rejected = try fixture.rows();
    const note = ChromeFixture.find(&rejected, "! Input rejected: message_too_long");
    try std.testing.expect(note != null);
    try std.testing.expect(note.? < 21);
    try std.testing.expect(std.mem.endsWith(u8, rejected[note.?], "/discard"));
    try std.testing.expectEqualStrings("", self.chrome.status.bar.left.words);
    try std.testing.expectEqualStrings("", self.chrome.status.key.label);
    self.submission.core.key = @splat('L');
    const changed_key = try fixture.rows();
    try std.testing.expect(ChromeFixture.find(&changed_key, "Rejected") != null);
    for (changed_key) |line| try std.testing.expect(std.mem.indexOf(u8, line, "message_too_long") == null);
    self.submission.core.key = @splat('K');
    self.submission.core.progress.state = .unconfirmed;
    const changed_state = try fixture.rows();
    try std.testing.expect(ChromeFixture.find(&changed_state, "Not confirmed") != null);
    for (changed_state) |line| try std.testing.expect(std.mem.indexOf(u8, line, "message_too_long") == null);
}

fn clickFooterWord(ctx: *vxfw.EventContext, frame: vxfw.Surface, word: []const u8, row: u16) !void {
    const at = screenTextPoint(frame, word, 0, 0) orelse return error.MissingRecoveryAction;
    try std.testing.expectEqual(@as(i16, @intCast(row)), at.row);
    for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| {
        try @import("testing/app_events.zig").mouse(ctx, frame, .{ .row = at.row, .col = at.col, .button = .left, .type = kind, .mods = .{} });
    }
}

test "SessionFrontend footer recovery acts on the Message whose note is outside the viewport" {
    for ([_]enum { browsing, short, queued }{ .browsing, .short, .queued }) |mode| for ([_]Submission.State{ .unconfirmed, .rejected, .not_started }) |state| {
        errdefer std.debug.print("{s} {s}\n", .{ @tagName(mode), @tagName(state) });
        const held = try HeldFrontend.createWithDrafts("k7m2qx", null);
        defer held.destroy();
        const self = &held.self;
        self.files.details = try held.tmp.dir.createFile(std.testing.io, "details", .{ .read = true });
        defer self.files.details.close(std.testing.io);
        self.submission.core.intent = .{ .message = self.input.submitText("original input") };
        self.submission.core.key = @splat('K');
        self.submission.core.progress.state = state;
        if (state == .not_started) try self.presentAdmission(.{ .failed = .{ .err = error.EnvironmentTooLarge } });
        switch (mode) {
            .browsing => {
                try seedFeed(held.screen, "earlier\n" ++ @as([48]u8, @splat(10)) ++ "earlier\n");
                held.screen.anchor.apply(.{ .pin = .{ .key = .{ .position = 1 } } });
            },
            .queued => {
                const key = self.submission.core.key;
                self.submission.core.queue.message = .{ .key = key, .before_newest = null, .phase = .represented, .watched = .{ .key = key, .admission = 7, .position = 10, .state = .queued, .end = 10 }, .preview = queued_line.local("original input", false) };
            },
            .short => {
                held.size = .{ .width = 20, .height = 5 };
                _ = self.input.typed("\x1b[200~a\nb\nc\nd\ne\nf\x1b[201~");
            },
        }
        const word = switch (state) {
            .unconfirmed => keymap.retry_hint,
            .rejected => "/discard",
            .not_started => "details",
            .submitting => unreachable,
        };
        var ctx = held.context();
        try clickFooterWord(&ctx, try held.draw(), word, held.size.height.? - 1);
        try std.testing.expect(!self.panel.shown());
        _ = try self.submission.advance();
        try std.testing.expectEqual(state == .unconfirmed, self.submission.facts().running);
        try std.testing.expectEqual(state == .rejected, !self.input.lent());
        try std.testing.expectEqual(state == .not_started, self.screen.view == .details);
    };
}

test "SessionFrontend footer recovery keeps an unconfirmed Decision ahead of local and overview notices" {
    for ([_]u16{ 46, 140 }) |width| for ([_]bool{ true, false }) |local| for ([_]bool{ true, false }) |overview| {
        var fixture: ChromeFixture = undefined;
        try fixture.init();
        defer fixture.deinit();
        const self = fixture.self;
        self.submission.core.intent = .{ .decision = .{ .action = 19, .choice = .allow_once } };
        self.submission.core.key = @splat('K');
        self.submission.core.progress.state = .unconfirmed;
        ChromeFixture.overview_says = if (overview) Say.quiet("Overview notice") else null;
        defer ChromeFixture.overview_says = null;
        self.notice.update(.{ .show = .{ .say = Say.quiet("Copied 3 lines"), .now_ms = ChromeFixture.now() - @as(u64, if (local) 0 else session_chrome.notice_ms) } });
        const rows = try fixture.rowsAtWidth(width);
        try std.testing.expectEqualStrings("! Decision not confirmed", rows[23]);
        try std.testing.expect(std.mem.endsWith(u8, rows[22], keymap.retry_hint ++ " original ─╯"));
        const arena = fixture.arena.allocator();
        const frame = try fixture.widget.draw(.{ .arena = arena, .cell_arena = arena, .min = .{}, .max = .{ .width = width, .height = 24 }, .cell_size = .{} });
        try clickFooterWord(&fixture.ctx, frame, keymap.retry_hint, 22);
        _ = try self.submission.advance();
        defer _ = self.submission.join();
        try std.testing.expect(self.submission.facts().running);
    };
}

test "SessionFrontend footer recovery keeps copy feedback and clickable Message details during approval" {
    for ([_]u16{ 46, 140 }) |width| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        held.size = .{ .width = width, .height = 30 };
        const self = &held.self;
        self.files.details = try held.tmp.dir.createFile(std.testing.io, "details", .{ .read = true });
        defer self.files.details.close(std.testing.io);
        self.submission.core.intent = .{ .message = self.input.submitText("original input") };
        self.submission.core.key = @splat('K');
        self.submission.core.progress.state = .unconfirmed;
        self.submission.core.last_error = error.RequestBindingMismatch;
        self.chat.live.work = .{ .state = .{ .approval = .{ .since = 1 } }, .first_action = 17 };
        self.notice.update(.{ .show = .{ .say = Say.quiet("Copied 3 lines"), .now_ms = self.nowMs() } });
        const frame = try held.draw();
        const shown = try held.rendered(frame);
        try std.testing.expect(std.mem.indexOf(u8, shown, "Copied 3 lines") != null);
        try std.testing.expect(std.mem.indexOf(u8, shown, keymap.retry_hint) == null);
        const at = FeedView.originIn(frame, self.chrome.details.widget(), 0, 0) orelse return error.MissingRecoveryAction;
        try held.clickAt(frame, .{ .row = @intCast(at.row), .col = @intCast(at.col) });
        try std.testing.expectEqual(Screen.ViewKind.details, self.screen.view);
        const page = self.screen.browsing.text();
        try std.testing.expect(std.mem.indexOf(u8, page, &self.submission.core.key) != null);
        try std.testing.expect(std.mem.indexOf(u8, page, "RequestBindingMismatch") != null);
        try std.testing.expect(std.mem.indexOf(u8, page, "waiting Action") != null);
        try std.testing.expect(std.mem.indexOf(u8, page, "ctrl+r") == null);
        self.chat.live.work = .idle;
        try self.showSubmissionFailure();
        try std.testing.expect(std.mem.indexOf(u8, self.screen.browsing.text(), "ctrl+r retries this exact original") != null);
    }
}

test "SessionFrontend footer recovery keeps the unconfirmed Decision and details during approval" {
    for ([_]u16{ 46, 140 }) |width| {
        var fixture: ChromeFixture = undefined;
        try fixture.init();
        defer fixture.deinit();
        const self = fixture.self;
        self.submission.core.intent = .{ .decision = .{ .action = 19, .choice = .deny } };
        self.submission.core.key = @splat('K');
        self.submission.core.progress.state = .unconfirmed;
        self.chat.live.work = .{ .state = .{ .approval = .{ .since = 1 } }, .first_action = 17 };
        ChromeFixture.overview_says = Say.quiet("Overview notice");
        defer ChromeFixture.overview_says = null;
        self.notice.update(.{ .show = .{ .say = Say.quiet("Copied 3 lines"), .now_ms = ChromeFixture.now() } });
        const rows = try fixture.rowsAtWidth(width);
        try std.testing.expect(ChromeFixture.find(&rows, "! Decision not confirmed") != null);
        try std.testing.expect(std.mem.indexOf(u8, rows[22], "details") != null);
        for (rows) |row| {
            try std.testing.expect(std.mem.indexOf(u8, row, keymap.retry_hint) == null);
            try std.testing.expect(std.mem.indexOf(u8, row, "Overview notice") == null);
            try std.testing.expect(std.mem.indexOf(u8, row, "Copied 3 lines") == null);
        }
        try std.testing.expect(self.chrome.status.bar.notice == null);
        const arena = fixture.arena.allocator();
        const frame = try fixture.widget.draw(.{ .arena = arena, .cell_arena = arena, .min = .{}, .max = .{ .width = width, .height = 24 }, .cell_size = .{} });
        try clickFooterWord(&fixture.ctx, frame, "details", 22);
        try std.testing.expectEqual(Screen.ViewKind.details, self.screen.view);
        try std.testing.expect(!self.submission.facts().running);
    }
}

test "SessionFrontend footer recovery never discards a replacement with an identical label" {
    for ([_]bool{ false, true }) |redraw| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        self.submission.core.intent = .{ .decision = .{ .action = 19, .choice = .deny } };
        self.submission.core.key = @splat('K');
        self.submission.core.progress.state = .rejected;
        const frame = try held.draw();
        const at = screenTextPoint(frame, "/discard", 0, 0) orelse return error.MissingRecoveryAction;
        var ctx = held.context();
        const mouse = @import("testing/app_events.zig").mouse;
        try mouse(&ctx, frame, .{ .row = at.row, .col = at.col, .button = .left, .type = .press, .mods = .{} });
        _ = try self.submission.send(.discard);
        self.submission.core.intent = .{ .decision = .{ .action = 20, .choice = .deny } };
        self.submission.core.key = @splat('L');
        self.submission.core.progress.state = .rejected;
        try mouse(&ctx, if (redraw) try held.draw() else frame, .{ .row = at.row, .col = at.col, .button = .left, .type = .release, .mods = .{} });
        try std.testing.expect(self.submission.facts().view != null);
        try clickFooterWord(&ctx, try held.draw(), "/discard", held.size.height.? - 2);
        try std.testing.expect(self.submission.facts().view == null);
    }
}

test "SessionFrontend footer recovery ignores details pressed before the repair action changed" {
    for ([_]bool{ false, true }) |redraw| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        self.files.details = try held.tmp.dir.createFile(std.testing.io, "details", .{ .read = true });
        defer self.files.details.close(std.testing.io);
        self.submission.core.intent = .{ .message = self.input.submitText("original input") };
        self.submission.core.key = @splat('K');
        self.submission.core.progress.state = .not_started;
        try self.presentAdmission(.{ .failed = .{ .err = error.EnvironmentTooLarge } });
        const frame = try held.draw();
        const at = FeedView.originIn(frame, self.chrome.details.widget(), 0, 0) orelse return error.MissingRecoveryAction;
        var ctx = held.context();
        const mouse = @import("testing/app_events.zig").mouse;
        try mouse(&ctx, frame, .{ .row = @intCast(at.row), .col = @intCast(at.col), .button = .left, .type = .press, .mods = .{} });
        self.failures.release();
        try mouse(&ctx, if (redraw) try held.draw() else frame, .{ .row = @intCast(at.row), .col = @intCast(at.col), .button = .left, .type = .release, .mods = .{} });
        try std.testing.expectEqual(Screen.ViewKind.feed, self.screen.view);
        try std.testing.expect(!self.panel.shown());
        try held.clickDetails();
        try std.testing.expectEqual(Screen.ViewKind.details, self.screen.view);
    }
}

test "SessionFrontend recovery chip does only what it drew when the held Decision changes before the click" {
    var fixture: ChromeFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const self = fixture.self;
    self.submission = .{ .io = std.testing.io, .store = self.store, .directory = self.directory, .input = &self.input, .environment = .empty, .core = .{ .destination = .{ .existing = self.session }, .intent = .{ .decision = .{ .action = 19, .choice = .allow_once } }, .key = @splat('K'), .progress = .{ .state = .unconfirmed } } };
    defer self.submission = .{ .io = std.testing.io, .store = self.store, .directory = self.directory, .input = &self.input, .environment = .empty, .core = .{ .destination = .{ .existing = self.session } } };
    const chip = self.chrome.status.key.widget();
    const press: vaxis.Mouse = .{ .col = 0, .row = 0, .button = .left, .mods = .{}, .type = .press };
    var release = press;
    release.type = .release;
    _ = try fixture.rows();
    try std.testing.expectEqualStrings("ctrl+r retries original", self.chrome.status.key.label);
    self.submission.core.progress.state = .rejected;
    try chip.handleEvent(&fixture.ctx, .{ .mouse = press });
    try chip.handleEvent(&fixture.ctx, .{ .mouse = release });
    try std.testing.expectEqual(19, self.submission.core.intent.?.decision.action);
    try std.testing.expectEqual(Submission.State.rejected, self.submission.facts().view.?.state);
    try std.testing.expect(self.submission.core.retry == null and self.submission.task.thread == null);
    _ = try fixture.rows();
    try std.testing.expectEqualStrings("/discard", self.chrome.status.key.label);
    try chip.handleEvent(&fixture.ctx, .{ .mouse = press });
    try chip.handleEvent(&fixture.ctx, .{ .mouse = release });
    try std.testing.expect(self.submission.facts().view == null);
}

test "SessionFrontend actionable repair details remain drawn beside a folder at both widths" {
    const Locate = struct {
        const Point = struct { row: i16, col: i16 };

        fn widget(surface: vxfw.Surface, target: vxfw.Widget) ?Point {
            if (surface.widget.eql(target) and surface.size.width != 0 and surface.size.height != 0)
                return .{ .row = 0, .col = 0 };
            for (surface.children) |child| {
                if (@This().widget(child.surface, target)) |point| return .{
                    .row = point.row + @as(i16, @intCast(child.origin.row)),
                    .col = point.col + @as(i16, @intCast(child.origin.col)),
                };
            }
            return null;
        }
    };
    for ([_]struct { u16, Submission.Kind }{ .{ 46, .message }, .{ 140, .decision } }) |case| {
        const width, const kind = case;
        const held = try HeldFrontend.create();
        defer held.destroy();
        held.size = .{ .width = width, .height = 30 };
        const self = &held.self;
        self.files.details = try held.tmp.dir.createFile(std.testing.io, "folder-repair-details", .{ .read = true });
        defer self.files.details.close(std.testing.io);
        self.line.read = .{ .revision = 1, .end = 0 };
        try self.line.model.set("gpt-5.5");
        self.line.effort = .high;
        self.line.folder = .{};
        try self.line.folder.?.set("/work/project");
        self.hint.update(.unavailable);
        var environ: std.process.Environ.Map = .init(std.testing.allocator);
        defer environ.deinit();
        const big: [200]u8 = @splat('x');
        try environ.put("BIG_TOKEN", &big);
        self.submission.environment = .{ .map = &environ };
        defer self.submission.environment = .empty;
        const original = if (kind == .message) self.input.submitText("original model input") else null;
        self.submission.core.intent = if (original) |ticket|
            .{ .message = ticket }
        else
            .{ .decision = .{ .action = 19, .choice = .allow_once } };
        self.submission.core.key = @splat('K');
        self.submission.core.progress.state = .not_started;
        try self.presentAdmission(.{ .failed = .{ .err = error.EnvironmentTooLarge } });
        try held.keys("kept draft\x1b[D");
        const cursor = self.input.composition().cursor;
        const shown = try held.shown();
        try std.testing.expect(std.mem.indexOf(u8, shown, "details") != null);
        if (kind == .message) {
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, shown, "original model input"));
            try std.testing.expect(std.mem.indexOf(u8, shown, "Environment too large") != null);
            try std.testing.expect(std.mem.indexOf(u8, shown, "ctrl+r") == null);
            try std.testing.expectEqualStrings("", self.chrome.status.bar.left.words);
        } else {
            try std.testing.expect(std.mem.indexOf(u8, shown, "Environment too large") != null);
        }
        const draw_ctx: vxfw.DrawContext = .{
            .arena = held.arena.allocator(),
            .cell_arena = held.arena.allocator(),
            .min = .{},
            .max = held.size,
            .cell_size = .{},
        };
        const frame = try held.root.widget().draw(draw_ctx);
        const at = Locate.widget(frame, self.chrome.details.widget());
        try std.testing.expect(at != null);
        var ctx = held.context();
        for ([_]vaxis.Mouse.Type{ .press, .release }) |mouse_type| {
            try @import("testing/app_events.zig").mouse(&ctx, frame, .{
                .row = at.?.row,
                .col = at.?.col,
                .button = .left,
                .type = mouse_type,
                .mods = .{},
            });
        }
        try std.testing.expectEqual(Screen.ViewKind.details, self.screen.view);
        const repair = try held.arena.allocator().dupe(u8, self.screen.browsing.text());
        try std.testing.expect(std.mem.indexOf(u8, repair, &self.submission.core.key) != null);
        if (kind == .message) {
            try std.testing.expect(std.mem.indexOf(u8, repair, "BIG_TOKEN") != null);
            try std.testing.expect(std.mem.indexOf(u8, repair, "Unset or shorten them in another shell") != null);
            try std.testing.expect(std.mem.indexOf(u8, repair, "rui request recover") != null);
            try std.testing.expect(std.mem.indexOf(u8, repair, "ctrl+r retries this exact original") == null);
            try std.testing.expectEqualStrings("original model input", try self.input.message(original.?));
        }
        try std.testing.expectEqualStrings("kept draft", self.input.composition().bytes);
        try std.testing.expectEqual(cursor, self.input.composition().cursor);
        _ = try held.root.widget().draw(draw_ctx);
        try held.keys("\x1b");
        try std.testing.expectEqual(Screen.ViewKind.feed, self.screen.view);
        try held.clickDetails();
        try std.testing.expectEqual(Screen.ViewKind.details, self.screen.view);
        try std.testing.expectEqualStrings(repair, self.screen.browsing.text());
        try std.testing.expectEqualStrings("kept draft", self.input.composition().bytes);
        try std.testing.expectEqual(cursor, self.input.composition().cursor);
    }
}

test "SessionFrontend keeps refused environment diagnosis attached and repair details separate from chat info" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    held.self.files.details = try held.tmp.dir.createFile(std.testing.io, "details", .{ .read = true });
    defer held.self.files.details.close(std.testing.io);
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    const big: [200]u8 = @splat('x');
    try environ.put("BIG_TOKEN", &big);
    held.self.submission.environment = .{ .map = &environ };
    defer held.self.submission.environment = .empty;
    const original = held.self.input.submitText("original model input");
    held.self.submission.core.intent = .{ .message = original };
    held.self.submission.core.progress.state = .not_started;
    held.self.submission.core.key = @splat('K');
    try held.self.presentAdmission(.{ .failed = .{ .err = error.EnvironmentTooLarge } });
    const attached = try rowWith(held, "Environment too large");
    try std.testing.expect(attached != null);
    try std.testing.expectEqualStrings("   ! Environment too large; nothing sent · details", attached.?);
    try std.testing.expectEqualStrings("", held.self.chrome.status.bar.left.words);
    try std.testing.expect(std.mem.indexOf(u8, try held.shown(), "original model input") != null);
    try std.testing.expect(std.mem.indexOf(u8, try held.shown(), "details") != null);
    try std.testing.expect(std.mem.indexOf(u8, try held.shown(), "ctrl+r") == null);
    try held.self.showSubmissionFailure();
    for (0..4) |_| try held.keys("\x1b[6~");
    try held.settle();
    try std.testing.expect((try rowWith(held, "BIG_TOKEN")) != null);
    try std.testing.expectEqualStrings(" Unset or shorten them in another shell, then run rui request recover there.", (try rowWith(held, "rui request recover")).?);
    try std.testing.expect((try rowWith(held, "ctrl+r retries this exact original")) == null);
}

test "App Session shows a command's two-line result as a page, both lines whole" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    held.self.files.inspection = try held.tmp.dir.createFile(std.testing.io, "inspection", .{ .read = true });
    defer held.self.files.inspection.close(std.testing.io);
    try held.self.files.inspection.writePositionalAll(std.testing.io, "Rui: Saved defaults.\nrui: Host unavailable; the Session keeps its settings\n", 0);
    held.self.chat.inspection.update(.{ .chose = .command });
    held.self.job.request.read = readOf(&held.self, .inspection);
    try held.self.showInspection();
    try held.settle();
    try std.testing.expect((try rowWith(held, "Saved defaults.")) != null);
    try std.testing.expect((try rowWith(held, "Host unavailable; the Session keeps its settings")) != null);
}

test "App Session info opens while commands wait and refused originals keep their repair details" {
    var fixture: ChromeFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const self = fixture.self;
    self.pending.queueCommand("/requests");
    for (0..2) |_| try self.chrome.info.on_click(self.chrome.info.userdata, &fixture.ctx);
    try std.testing.expect(self.panel.open);
    try std.testing.expectEqualStrings("/requests", self.pending.command().?);
    try fixture.press(.{ .codepoint = vaxis.Key.escape });
    _ = self.input.append("/effort low");
    try fixture.press(.{ .codepoint = vaxis.Key.enter });
    try std.testing.expectEqualStrings("/requests", self.pending.command().?);
    try std.testing.expectEqualStrings("/effort low", self.input.composition().bytes);
    try std.testing.expect(ChromeFixture.findEnding(&try fixture.rows(), "! Command still running. ─╯") != null);
    const original = self.input.submitText("original model input");
    self.submission = .{ .io = std.testing.io, .store = self.store, .directory = self.directory, .input = &self.input, .environment = .empty, .core = .{ .destination = .{ .existing = self.session }, .intent = .{ .message = original }, .key = @splat('K'), .progress = .{ .state = .rejected } } };
    defer self.submission = .{ .io = std.testing.io, .store = self.store, .directory = self.directory, .input = &self.input, .environment = .empty, .core = .{ .destination = .{ .existing = self.session } } };
    _ = try fixture.rows();
    try self.chrome.status.key.on_click(self.chrome.status.key.userdata, &fixture.ctx);
    try std.testing.expectEqualStrings("/requests", self.pending.command().?);
    try std.testing.expectEqual(Submission.State.rejected, self.submission.facts().view.?.state);
    _ = self.pending.takeCommand();
    self.submission.core.progress.state = .not_started;
    self.holdFailure(.{ .too_large = null });
    self.files.details = try fixture.tmp.dir.createFile(std.testing.io, "repair-details", .{ .read = true });
    defer self.files.details.close(std.testing.io);
    _ = try fixture.rows();
    try self.chrome.status.key.on_click(self.chrome.status.key.userdata, &fixture.ctx);
    try std.testing.expect(self.pending.command() == null);
    try std.testing.expectEqual(Screen.ViewKind.details, self.screen.view);
    try std.testing.expectEqual(Submission.State.not_started, self.submission.facts().view.?.state);
}

test "App Session question mark encodings append ordinary text to empty and nonempty drafts" {
    var fixture: ChromeFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const self = fixture.self;
    const key: vaxis.Key = .{ .codepoint = '/', .text = "?", .mods = .{ .shift = true } };
    for ([_]bool{ false, true }) |has_draft| {
        _ = self.input.clear();
        if (has_draft) try fixture.press(.{ .codepoint = 'a', .text = "a" });
        try fixture.press(key);
        _ = try fixture.draw();
        try std.testing.expect(self.app_input.panel == null);
        try std.testing.expectEqualStrings(if (has_draft) "a?" else "?", self.input.composition().bytes);
        try fixture.press(key);
        _ = try fixture.draw();
        try std.testing.expect(self.app_input.panel == null);
        try std.testing.expectEqualStrings(if (has_draft) "a??" else "??", self.input.composition().bytes);
    }
}

test "App Session copy notices are compact state phrases" {
    var fixture: ChromeFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const self = fixture.self;
    for ([_]struct { result: reads.Copied, words: []const u8 }{
        .{ .result = .no_answer, .words = "No answer to copy" },
        .{ .result = .no_code, .words = "No code block" },
        .{ .result = .saved, .words = "Saved to ./rui-k7m2qx-answer.md" },
        .{ .result = .{ .clipboard = .{ .start = 0, .length = 0 } }, .words = "Sent to clipboard" },
    }) |case| {
        self.job.result.copied = case.result;
        try self.showCopy(.other);
        try say_text.expect(case.words, self.notice.pending() orelse self.notice.current(self.nowMs()).?);
    }
}

test "App Session shows a drag-copy notice on the board at once" {
    var fixture: ChromeFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const self = fixture.self;
    const handler = self.app_content.handler.?;
    try handler.on_notice(handler.userdata, &fixture.ctx, "Copied 3 lines");
    _ = try fixture.draw();
    try say_text.expect("Copied 3 lines", self.chrome.status.bar.notice.?);
}

test "App Session keeps its real draft browsing anchor and focused composer across the split threshold" {
    var fixture: ChromeFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.root.openSession(&fixture.ctx, fixture.self.rootAttachment());
    const draw: vxfw.DrawContext = .{ .arena = fixture.arena.allocator(), .cell_arena = fixture.arena.allocator(), .min = .{}, .max = .{ .width = 140, .height = 26 }, .cell_size = .{} };
    _ = try fixture.root.widget().draw(draw);
    try fixture.press(.{ .codepoint = vaxis.Key.up, .mods = .{ .shift = true } });
    for ("kept") |byte| try fixture.press(.{ .codepoint = byte, .text = &.{byte} });
    _ = try fixture.root.widget().draw(draw);
    const view_before = fixture.screen.view;
    try std.testing.expectEqual(Screen.ViewKind.feed, view_before);
    const top = fixture.screen.anchor.anchor;
    try std.testing.expect(top == .at);
    const focused = fixture.self.app_input.composer.widget();
    const commands = fixture.ctx.cmds.items.len;
    try std.testing.expect(fixture.ctx.cmds.items[commands - 1].request_focus.eql(focused));
    for ([_]u16{ 140, 46, 99, 100, 46, 140 }) |width| {
        const surface = try fixture.root.widget().draw(draw.withConstraints(.{}, .{ .width = width, .height = 26 }));
        try std.testing.expect(fixture.root.session.?.eql(fixture.widget));
        try std.testing.expectEqualStrings("kept", fixture.self.input.composition().bytes);
        try std.testing.expectEqual(view_before, fixture.screen.view);
        try std.testing.expectEqualDeep(top, fixture.screen.anchor.anchor);
        try std.testing.expectEqual(commands, fixture.ctx.cmds.items.len);
        var screen: vaxis.Screen = try .init(fixture.arena.allocator(), .{ .cols = width, .rows = 26, .x_pixel = 0, .y_pixel = 0 });
        const window: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = width, .height = 26, .screen = &screen };
        try surface.render(window, focused);
        try std.testing.expect(screen.cursor_vis);
        const column_x: u16 = switch (width) {
            140 => 49,
            46 => 1,
            99 => 8,
            100 => 43,
            else => unreachable,
        };
        try std.testing.expectEqual(column_x + 2 + "kept".len, screen.cursor.col);
    }
}

test "App Session footer takes list visibility from Root across desktop and phone resizes" {
    var fixture: ChromeFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.root.openSession(&fixture.ctx, fixture.self.rootAttachment());
    const height = 30;
    for ([_]struct { width: u16, list: bool, right: u16 }{
        .{ .width = 140, .list = true, .right = 132 },
        .{ .width = 46, .list = false, .right = 44 },
        .{ .width = Root.split_at, .list = true, .right = 98 },
        .{ .width = Root.split_at - 1, .list = false, .right = 91 },
        .{ .width = 140, .list = true, .right = 132 },
    }) |case| {
        const arena = fixture.arena.allocator();
        const surface = try fixture.root.widget().draw(.{ .arena = arena, .cell_arena = arena, .min = .{}, .max = .{ .width = case.width, .height = height }, .cell_size = .{} });
        try std.testing.expectEqual(case.list, fixture.root.listVisible());
        var screen: vaxis.Screen = try .init(arena, .{ .rows = height, .cols = case.width, .x_pixel = 0, .y_pixel = 0 });
        const window: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = case.width, .height = height, .screen = &screen };
        try surface.render(window, fixture.self.app_input.composer.widget());
        const chat_col: u16 = if (case.list) Root.list_width + 1 else 0;
        var row: std.Io.Writer.Allocating = .init(arena);
        for (chat_col..case.width) |col| try row.writer.writeAll(screen.readCell(@intCast(col), height - 1).?.char.grapheme);
        try std.testing.expectEqual(@as(usize, if (case.list) 0 else 1), std.mem.count(u8, row.written(), "‹"));
        try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, row.written(), "k7m2qx"));
        try std.testing.expectEqualStrings("│", screen.readCell(case.right, height - 2).?.char.grapheme);
        try std.testing.expect(std.mem.trim(u8, row.written(), " ").len != 0);
    }
}

test "SessionFrontend failed historical fills retain the edge while scans approval and directed retries progress" {
    const Worker = struct {
        fn fail(_: *anyopaque, task: *Task) !void {
            var failure: protocol_reply.ReadFailure = .{ .status = 503, .diagnostic = .{ .type = .{}, .code = .{} } };
            try failure.diagnostic.type.set("busy");
            try failure.diagnostic.code.set("feed_busy");
            return task.requests().failRead(failure);
        }
        fn complete(frontend: *Self) bool {
            return frontend.reader.completed();
        }
    };
    for ([_]feed_reads.Read{ .fill_above, .fill_below }) |read| {
        const fixture = try FeedFixture.create();
        defer fixture.destroy();
        const held = fixture.held;
        const self = &held.self;
        const down = read == .fill_below;
        try fixture.longPage(.opening, 100);
        _ = try held.draw();
        if (down) {
            try self.scroll(false, 1);
            held.screen.feed.at_end = false;
        } else try self.scroll(false, 200);
        _ = try held.draw();
        self.chat.pace.next_ns = std.math.maxInt(i96);
        try std.testing.expectEqual(read, FeedPolicy.nextRead(self.feedState(), .allow_margin).?);
        const cycle = self.chat.pace.cycle;
        const text = try std.testing.allocator.dupe(u8, held.screen.feed.document.text());
        defer std.testing.allocator.free(text);
        try self.launchWith(self.freeze(self.scheduledRead(read, FeedPolicy.request(read, self.feedState()))), Worker.fail);
        try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(2)), self, Worker.complete);
        var ctx = held.context();
        try self.readerWake(&ctx);
        try std.testing.expect(ctx.redraw);
        try std.testing.expectEqual(ReadPhase.fill, self.job.request.read.purpose().phase());
        try std.testing.expectEqualDeep(cycle, self.chat.pace.cycle);
        try std.testing.expectEqualStrings(text, held.screen.feed.document.text());
        try say_text.expect("! Messages unavailable; scroll to retry. HTTP 503; type: busy; code: feed_busy", self.notice.current(self.nowMs()).?);
        try std.testing.expect(self.chat.fills.blocked != null);
        for (0..3) |_| {
            _ = try held.draw();
            try std.testing.expect(FeedPolicy.nextRead(self.feedState(), .allow_margin) == null);
        }
        try fixture.page(.scan, &.{}, false, !down);
        self.chat.pace.next_ns = std.math.maxInt(i96);
        try std.testing.expect(FeedPolicy.nextRead(self.feedState(), .allow_margin) == null);
        self.chat.pace.next_ns = 0;
        try std.testing.expectEqual(feed_reads.Read.scan, FeedPolicy.nextRead(self.feedState(), .allow_margin).?);
        self.chat.live.work.first_action = 1;
        try std.testing.expectEqual(feed_reads.Read.scan, FeedPolicy.nextRead(self.feedState(), .allow_margin).?);
        self.chat.pace.next_ns = std.math.maxInt(i96);
        try std.testing.expectEqual(feed_reads.Read.permission, FeedPolicy.nextRead(self.feedState(), .allow_margin).?);
        self.chat.live.work.first_action = null;
        try self.scroll(!down, 1);
        try std.testing.expect(FeedPolicy.nextRead(self.feedState(), .allow_margin) == null);
        try self.scroll(down, 1);
        try std.testing.expectEqual(read, FeedPolicy.nextRead(self.feedState(), .allow_margin).?);
        self.chat.fills = self.chat.fills.failed(read, FeedPolicy.request(read, self.feedState()).?);
        try self.jumpToEnd();
        try std.testing.expect(self.chat.fills.blocked == null);
    }
}

const ChatLink = struct {
    count: usize = 0,
    last: @FieldType(overview_view.ConversationInput, "chat_read") = undefined,
    reads: bool = true,
    owed: ?host_link.Ticket = null,

    fn connection(raw: *anyopaque, _: ?overview_view.Reference) client_core.Connection {
        const link: *ChatLink = @ptrCast(@alignCast(raw));
        return .{ .instance = @splat(1), .pacing = if (link.owed != null) .owed else if (link.reads) .linked else .own };
    }

    fn started(raw: *anyopaque, reader: *chat_core.State, _: ?overview_view.Reference, purpose: chat_core.Purpose) chat_core.Read {
        const link: *ChatLink = @ptrCast(@alignCast(raw));
        const answers = chat_core.Read.answersOwed(reader, purpose);
        defer if (answers) {
            link.owed = null;
        };
        return chat_core.Read.start(reader, purpose, @splat(1), if (answers) link.owed else null);
    }

    fn step(raw: *anyopaque, event: overview_view.Conversed) !overview_view.IntentAdmission {
        const input = event.input;
        const link: *ChatLink = @ptrCast(@alignCast(raw));
        if (input == .chat_read) {
            link.count += 1;
            link.last = input.chat_read;
        }
        return .refused;
    }

    fn lender(link: *ChatLink) Lender {
        var lent = quiet_overview;
        lent.context = link;
        lent.step = ChatLink.step;
        lent.connection = ChatLink.connection;
        lent.read_started = ChatLink.started;
        return lent;
    }
};

test "Thinking ticks without a Host change only while its line is on screen" {
    const Clock = struct {
        var ms: i96 = 0;
        fn now(_: ?*anyopaque, _: std.Io.Clock) std.Io.Timestamp {
            return .fromNanoseconds(ms * std.time.ns_per_ms);
        }
    };
    var vtable = std.testing.io.vtable.*;
    vtable.now = Clock.now;
    const Case = enum { working, idle, settings, leaving, covered, narrow, scrolled, tools, retry_and_tools };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("{s}\n", .{@tagName(case)});
        Clock.ms = 8_000;
        const held = try HeldFrontend.withEmptySkills();
        defer held.destroy();
        var link: ChatLink = .{};
        const self = &held.self;
        self.lender = link.lender();
        self.init.io.vtable = &vtable;
        self.freeze(self.activityRead()).result.work.work.state = .{ .working = .{ .since = 1 } };
        try self.applyReader(.complete);
        var ctx = held.context();
        ctx.io.vtable = &vtable;
        const before = try held.shownThroughRoot();
        try std.testing.expect(!held.root.listVisible());
        try std.testing.expect(std.mem.indexOf(u8, before, "Thinking · 7s") != null);
        switch (case) {
            .working => {},
            .idle => {
                self.freeze(self.activityRead()).result.work.work.state = .{ .idle = .{ .since = 1 } };
                try self.applyReader(.complete);
            },
            .settings => try held.root.openSettings(&ctx),
            .leaving => self.presence = .{ .leaving = .returned },
            .covered => hiddenFrame(self),
            .narrow => held.size.width = 8,
            .tools, .retry_and_tools => {
                self.tool_rows.add(.{ .action = 7, .words = try .from("Watch"), .line = .{}, .since = 1 });
                try self.toolsEvent(.open);
                const scan = self.freeze(self.activityRead());
                scan.result.tools = self.tool_rows;
                scan.result.work.work.state = if (case == .tools)
                    .{ .idle = .{ .since = 1 } }
                else
                    .{ .retrying = .{ .since = 1, .due_at_ms = 9_325, .attempt = 1, .cause = .{} } };
                try self.applyReader(.complete);
                self.chat.pace.next_ns = std.math.maxInt(i96);
                const tools = try held.shownThroughRoot();
                try std.testing.expect(std.mem.indexOf(u8, tools, "Watch") != null);
                try std.testing.expect(std.mem.indexOf(u8, tools, "7s") != null);
            },
            .scrolled => {
                const history: [50][8]u8 = @splat("context\n".*);
                try seedFeed(held.screen, std.mem.asBytes(&history));
                _ = try held.draw();
                try self.scroll(false, 30);
            },
        }
        if (case == .idle or case == .narrow or case == .scrolled) {
            const changed = try held.shownThroughRoot();
            try std.testing.expect(std.mem.indexOf(u8, changed, "7s") == null);
        }
        if (case == .retry_and_tools) {
            for ([_]struct { i96, []const u8 }{ .{ 8_325, "retry 1 in 1s" }, .{ 9_000, "8s" }, .{ 9_325, "Queued · 0s" } }) |change| {
                Clock.ms = change[0];
                ctx.redraw = false;
                try held.deliver(&ctx, .tick);
                try std.testing.expect(ctx.redraw);
                try std.testing.expect(std.mem.indexOf(u8, try held.shownThroughRoot(), change[1]) != null);
            }
            continue;
        }
        const visible = case == .working or case == .tools;
        const line_shown = visible or case == .narrow;
        for ([_]i96{ 8_999, 9_000, 9_016 }) |ms| {
            Clock.ms = ms;
            ctx.redraw = false;
            try std.testing.expect(FeedPolicy.nextRead(self.feedState(), .allow_margin) == null);
            try held.deliver(&ctx, .tick);
            errdefer std.debug.print("at {d}ms redraw={}\n", .{ ms, ctx.redraw });
            try std.testing.expectEqual(line_shown and ms == 9_000, ctx.redraw);
        }
        if (visible) {
            try std.testing.expect(std.mem.indexOf(u8, try held.shownThroughRoot(), if (case == .tools) "8s" else "Thinking · 8s") != null);
            Clock.ms = 10_000;
            try held.deliver(&ctx, .tick);
            try std.testing.expect(ctx.redraw);
            try std.testing.expect(std.mem.indexOf(u8, try held.shownThroughRoot(), if (case == .tools) "9s" else "Thinking · 9s") != null);
        }
    }
}

const WakeFixture = struct {
    const now: client_core.Clock = .{ .wall_ms = 5000, .awake_ns = 10 };
    const reference = "k7m2qx".*;

    viewer: ArchiveOverview = .{ .state = undefined },
    feed: FeedFixture = undefined,

    fn init(self: *@This()) !void {
        try self.viewer.init();
        errdefer self.viewer.deinit();
        const viewer = &self.viewer.state;
        try overview_view.testPolling(viewer, now.wall_ms, .{ .instance = @splat(1), .started_at = 1, .slots = 2, .slots_in_use = 0 });
        _ = try overview_view.step(viewer, .{ .conversation = reference });
        const owed = viewer.takeChatRead().?;
        _ = try overview_view.step(viewer, .{ .conversed = .{ .reference = reference, .work = .idle, .input = .{ .chat_read = .{ .ticket = owed.ticket, .read = true } } } });
        self.feed = try FeedFixture.createWithDrafts(&reference, null);
        self.feed.held.pacing = viewer.chatConnection(reference).pacing;
    }

    fn deinit(self: *@This()) void {
        self.feed.destroy();
        self.viewer.deinit();
    }

    fn due(self: *@This()) bool {
        return client_core.Schedule.plan(&self.viewer.state, now, self.feed.held.self.wakeFacts()).wait_ns == 0;
    }
};

test "SessionFrontend the viewer wakes for an unloaded viewport but not a held selection or blocked edge" {
    var fixture: WakeFixture = .{};
    try fixture.init();
    defer fixture.deinit();
    const held = fixture.feed.held;
    const self = &held.self;
    try fixture.feed.longPage(.opening, 100);
    _ = try held.draw();
    try std.testing.expect(!fixture.due());
    try self.scroll(false, 200);
    _ = try held.draw();
    try std.testing.expectEqual(feed_reads.Read.fill_above, FeedPolicy.nextRead(self.feedState(), .defer_margin).?);
    try std.testing.expect(fixture.due());
    var ctx = held.context();
    for ([_]vaxis.Mouse{
        .{ .col = 0, .row = 1, .button = .left, .mods = .{}, .type = .press },
        .{ .col = 4, .row = 2, .button = .left, .mods = .{}, .type = .release },
    }) |mouse| {
        try self.app_content.widget().handleEvent(&ctx, .{ .mouse = mouse });
        try std.testing.expectEqual(mouse.type != .release, self.app_content.selectionHeld());
        try std.testing.expectEqual(mouse.type == .release, fixture.due());
    }
    const fill = (try self.nextRead(.defer_margin)).?.feed;
    try self.launchWith(self.freeze(self.scheduledRead(fill.read, fill.page)), RowWorkers.fail);
    try self.settleReader();
    try std.testing.expect(FeedPolicy.nextRead(self.feedState(), .defer_margin) == null);
    try std.testing.expect(!fixture.due());
}

test "SessionFrontend the viewer wakes for late image support on an idle feed" {
    try expectRefreshWake(.images);
}

test "SessionFrontend the viewer wakes for a new text width on an idle feed" {
    try expectRefreshWake(.width);
}

fn expectRefreshWake(reason: feed_reads.RowRefresh.Reason) !void {
    var fixture: WakeFixture = .{};
    try fixture.init();
    defer fixture.deinit();
    const held = fixture.feed.held;
    const self = &held.self;
    const key: feed_window.Key = .{ .position = 1 };
    const window = &held.screen.feed;
    try window.append(&.{.{ .key = key, .text = .{ .bytes = "[Image 1]\n", .method = held.caps.width }, .images = .{ .mode = .labelled } }});
    _ = try held.draw();
    try std.testing.expect(!fixture.due());
    switch (reason) {
        .images => held.caps.images = true,
        .width => held.caps.width = .unicode,
    }
    try std.testing.expect(fixture.due());
    _ = try held.draw();
    const refresh = self.rowRefresh().?;
    try std.testing.expectEqual(reason, refresh.reason);
    try std.testing.expectEqual(key, refresh.key);
    const point: feed_window.Point = .{ .key = key, .offset = 0 };
    self.app_content.selection = .{ .press = .{ .row = 0, .col = 0 }, .pointer = .{ .row = 0, .col = 1 }, .size = held.size.size(), .anchor = .{ .start = point, .end = point }, .head = .{ .start = point, .end = point }, .phase = .dragging };
    try std.testing.expect(!fixture.due());
    self.app_content.selection = null;
    for (0..2) |_| try std.testing.expect(fixture.due());
    const selected = (try self.nextRead(.defer_margin)).?.refresh;
    try std.testing.expectEqual(refresh, selected);
    try self.launchWith(self.freeze(.{ .images = selected }), RowWorkers.fail);
    try self.settleReader();
    try std.testing.expect(self.rowRefresh() == null);
    try std.testing.expect(!fixture.due());
}

test "SessionFrontend the viewer wakes once to cancel a reader and again when it finishes" {
    const Worker = struct {
        fn wait(raw: *anyopaque, task: *Task) !void {
            const gate: *std.Io.Event = @ptrCast(@alignCast(raw));
            gate.waitUncancelable(task.io);
            try task.requests().check();
        }
    };
    var fixture: WakeFixture = .{};
    try fixture.init();
    defer fixture.deinit();
    const held = fixture.feed.held;
    const self = &held.self;
    var gate: std.Io.Event = .unset;
    defer gate.set(std.testing.io);
    const job = self.freeze(self.activityRead());
    try self.startTask(job.request.read.purpose(), &gate, Worker.wait);
    try std.testing.expect(!fixture.due());
    self.pending.queueCommand("/requests");
    try std.testing.expect(fixture.due());
    _ = try self.update(.defer_margin);
    try std.testing.expect(CancelledRead.stopped(&self.reader));
    for (0..2) |_| try std.testing.expect(!fixture.due());
    gate.set(std.testing.io);
    try awaitReader(held);
    try std.testing.expect(fixture.due());
    try self.settleReader();
    try std.testing.expect(fixture.due());
    try std.testing.expectEqualStrings("/requests", self.pending.command().?);
}

test "running tools leave time for permissions and viewport history between refreshes" {
    for ([_]bool{ false, true }) |linked| {
        const fixture = try FeedFixture.create();
        defer fixture.destroy();
        const self = &fixture.held.self;
        var link: ChatLink = .{};
        if (linked) self.lender = link.lender();
        try fixture.longPage(.opening, 100);
        _ = try fixture.held.draw();
        try self.scroll(false, 200);

        _ = self.freeze(self.activityRead());
        self.tool_rows.add(.{ .action = 7, .words = try .from("Watch"), .line = .{}, .since = 1 });
        try self.toolsEvent(.open);
        try self.applyReader(.complete);
        try std.testing.expectEqual(feed_reads.Read.scan, FeedPolicy.nextRead(self.feedStateAt(0), .defer_margin).?);

        const scan = self.freeze(self.activityRead());
        try std.testing.expect(scan.request.read.activity.scan.read_tools);
        scan.result.tools = self.tool_rows;
        scan.result.work.work.first_action = 1;
        try self.applyReader(.complete);
        try std.testing.expectEqual(feed_reads.Read.permission, FeedPolicy.nextRead(self.feedStateAt(0), .defer_margin).?);

        const permission = self.freeze(self.scheduledRead(.permission, null));
        permission.result.tools = self.tool_rows;
        try self.applyReader(.complete);
        const due = self.chat.pace.next_ns;
        try std.testing.expectEqual(feed_reads.Read.fill_above, FeedPolicy.nextRead(self.feedStateAt(0), .defer_margin).?);
        try std.testing.expectEqual(feed_reads.Read.scan, FeedPolicy.nextRead(self.feedStateAt(due), .defer_margin).?);
        if (linked) {
            link.owed = .{ .slot = .target0, .epoch = 2 };
            try std.testing.expectEqual(feed_reads.Read.scan, FeedPolicy.nextRead(self.feedStateAt(0), .defer_margin).?);
            link.owed = null;
            self.freeze(self.activityRead()).result.tools = .{};
            try self.applyReader(.complete);
            try std.testing.expect(!self.tools.shown());
            try std.testing.expectEqual(feed_reads.Read.fill_above, FeedPolicy.nextRead(self.feedStateAt(self.chat.pace.next_ns), .defer_margin).?);
        }
    }
}

test "a scan answers the read host_link owes only if it started after host_link asked and is no catch-up page, a departing chat drops it, and the next scan waits for host_link while it reads" {
    const fixture = try FeedFixture.create();
    defer fixture.destroy();
    const self = &fixture.held.self;
    var link: ChatLink = .{};
    self.lender = link.lender();
    try fixture.page(.opening, &.{}, true, true);
    try fixture.page(.scan, &.{}, true, true);
    try std.testing.expectEqual(@as(usize, 0), link.count);
    try std.testing.expect((FeedPolicy.nextRead(self.feedState(), .allow_margin) orelse .permission) != .scan);
    const ticket: host_link.Ticket = .{ .slot = .target0, .epoch = 2 };
    try self.launchWith(self.freeze(self.activityRead()), struct {
        fn complete(_: *anyopaque, _: *Task) !void {}
    }.complete);
    link.owed = ticket;
    try self.settleReader();
    try std.testing.expectEqual(@as(usize, 0), link.count);
    try std.testing.expectEqual(feed_reads.Read.scan, FeedPolicy.nextRead(self.feedState(), .allow_margin).?);
    try fixture.page(.scan, &.{}, true, true);
    try std.testing.expectEqual(@as(usize, 1), link.count);
    try std.testing.expectEqualDeep(ticket, link.last.ticket);
    try std.testing.expect(link.last.read);
    try fixture.page(.scan, &.{}, true, true);
    try std.testing.expectEqual(@as(usize, 1), link.count);
    try std.testing.expectEqual(@as(i96, std.math.maxInt(i96)), self.feedState().scan_due_ns);
    self.chat.pace.cycle.catchup = .{ .end = 40, .novelty_after = null };
    try std.testing.expectEqual(self.chat.pace.next_ns, self.feedState().scan_due_ns);
    try std.testing.expect(self.chat.pace.next_ns < std.math.maxInt(i96));
    link.owed = .{ .slot = .target0, .epoch = 3 };
    try std.testing.expectEqual(self.chat.pace.next_ns, self.feedState().scan_due_ns);
    try self.launchWith(self.freeze(self.activityRead()), struct {
        fn complete(_: *anyopaque, _: *Task) !void {}
    }.complete);
    try self.settleReader();
    try std.testing.expectEqual(@as(usize, 1), link.count);
    try std.testing.expect(link.owed != null);
    self.chat.pace.cycle.catchup = null;
    try std.testing.expectEqual(@as(i96, 0), self.feedState().scan_due_ns);
    try self.launchWith(self.freeze(self.activityRead()), struct {
        fn complete(_: *anyopaque, _: *Task) !void {}
    }.complete);
    try std.testing.expect(link.owed == null);
    _ = self.settle({});
    try std.testing.expectEqual(@as(usize, 1), link.count);
    try std.testing.expect(self.read.finish(&self.chat, .{ .end = .complete }, self.watch(.complete)) == .absent);
    link.reads = false;
    try std.testing.expect(self.feedState().scan_due_ns < std.math.maxInt(i96));
}

const FeedFixture = struct {
    held: *HeldFrontend,
    file: std.Io.File,
    opening_verdict: ?Submission.Verdict = null,
    const Row = struct { key: u64, text: []const u8, admission: bool = false, joins_group: bool = false, steps: feed_window.Steps = .ordinary, target: ?View.Collapsed = null, message_key: ?[36]u8 = null, excluded_key: ?[36]u8 = null, queue_terminal: bool = false };

    fn create() !FeedFixture {
        return createWithDrafts("unused", null);
    }
    fn createWithDrafts(id: []const u8, drafts: ?*session_drafts.Drafts) !FeedFixture {
        const held = try HeldFrontend.createWithDrafts(id, drafts);
        errdefer held.destroy();
        const file = try held.tmp.dir.createFile(std.testing.io, "feed-page", .{ .read = true });
        held.self.files = .{ .scratch = file, .inspection = file, .action = file, .details = file, .actions = .{ file, file }, .parts = file };
        return .{ .held = held, .file = file };
    }
    fn destroy(self: FeedFixture) void {
        self.held.destroy();
        self.file.close(std.testing.io);
    }
    fn page(self: FeedFixture, read: feed_reads.Read, rows: []const Row, start: bool, end: bool) !void {
        try self.pageWithQueue(read, rows, start, end, null);
    }
    fn pageWithQueue(self: FeedFixture, read: feed_reads.Read, rows: []const Row, start: bool, end: bool, snapshot: ?struct { queued: protocol.Queued, shown: queued_line.Shown }) !void {
        const frontend = &self.held.self;
        testEnsureQueue(frontend);
        if (read == .opening) frontend.chat.opening.on(.created);
        const asked = FeedPolicy.request(read, frontend.feedState());
        const job = frontend.freeze(frontend.scheduledRead(read, asked));
        if (job.request.read.activityOrIdle().accepted != null) job.result.accepted = self.opening_verdict;
        job.result.page = asked;
        frontend.job.result.row_count = 0;
        if (snapshot) |value| {
            frontend.job.result.queued = value.queued;
            frontend.job.result.queued_line = value.shown;
        }
        frontend.job.result.at_start = start;
        frontend.job.result.at_end = end;
        frontend.job.result.low = if (rows.len == 0) null else .{ .position = rows[0].key };
        frontend.job.result.high = if (rows.len == 0) frontend.screen.feed.high else high: {
            const last = rows[rows.len - 1];
            const position = if (last.steps == .collapsed) last.steps.collapsed.last.position else last.key;
            break :high .{ .position = position, .ordinal = if (end) std.math.maxInt(u64) else 0 };
        };
        if (read == .opening or read == .scan) frontend.job.result.queue_cutoff = if (frontend.job.result.high) |high| high.position else 0;
        if (frontend.job.result.high) |high| frontend.job.result.cursor = .{ .position = high.position, .ordinal = if (high.ordinal == std.math.maxInt(u64)) null else high.ordinal };
        var offset: u64 = 0;
        for (rows) |row| {
            if (row.admission) if (row.message_key) |key| if (job.request.local_message_key != null and std.mem.eql(u8, &job.request.local_message_key.?, &key)) {
                const queued = if (snapshot) |value| value.queued else frontend.chat.queue.queued;
                frontend.job.result.watched_admission = .{
                    .key = key,
                    .admission = if (queued.newest_position == row.key) queued.newest_admission else 0,
                    .position = row.key,
                    .state = .queued,
                    .end = frontend.job.result.queue_cutoff orelse row.key,
                };
            };
            if (row.text.len == 0) continue;
            const i = frontend.job.result.row_count;
            frontend.job.result.row_count += 1;
            try self.file.writePositionalAll(std.testing.io, row.text, offset);
            frontend.job.result.rows[i] = .{ .key = .{ .position = row.key }, .offset = offset, .length = row.text.len, .tight = row.steps != .ordinary, .joins_group = row.joins_group or row.steps != .ordinary, .steps = row.steps, .message_key = row.message_key, .excluded_key = row.excluded_key, .queue_terminal = row.queue_terminal };
            if (row.target) |target| {
                frontend.job.result.rows[i].collapsed_targets[0] = target;
                frontend.job.result.rows[i].collapsed_count = 1;
            }
            if (row.text.len != 0 and FeedPolicy.isNew(frontend.job.result.page.?, .{ .position = row.key })) frontend.job.result.new_rows += 1;
            offset += row.text.len;
        }
        try frontend.launchWith(job, struct {
            fn complete(_: *anyopaque, _: *Task) !void {}
        }.complete);
        try frontend.settleReader();
    }
    const previous: vxfw.Text = .{ .text = "Previous list" };
    fn beginScroll(self: FeedFixture) !void {
        const held = self.held;
        held.size.width = 84;
        held.size.height = 49;
        held.root.overview = previous.widget();
        held.root.committed = .list;
        try held.root.beginSwitch(std.testing.allocator, &held.screen.vx, null);
        errdefer held.root.endSwitch();
        var visits: @import("chat_open.zig").Visits = .{};
        const visit = visits.accept(held.self.session[0..session_id.bytes].*);
        held.root.visit(.{ .select = visit });
        held.root.visit(.{ .bound = visits.bind(visit, held.self.session).? });
    }
    fn appendPieces(self: FeedFixture, alloc: std.mem.Allocator, segments: std.Io.File, drawn: reads.Env.Drawn) !void {
        const pieces = &self.held.self.pieces;
        const rows = try alloc.alloc(reads.RenderedRow, pieces.of(drawn).?);
        var offset: u64 = 0;
        for (rows, 0..) |*row, i| {
            row.* = try pieces.copy(std.testing.io, segments, @intCast(i), self.file, offset);
            offset += row.length;
        }
        try self.held.screen.feed.append(try self.held.self.stagedEntries(alloc, rows));
    }
    fn longPage(self: FeedFixture, read: feed_reads.Read, first: u64) !void {
        var rows: [16]Row = undefined;
        var words: [16][160]u8 = undefined;
        for (&rows, 0..) |*row, i| {
            var out = std.Io.Writer.fixed(&words[i]);
            for (0..8) |line| try out.print("entry {d} line {d}\n", .{ first + i, line });
            row.* = .{ .key = first + i, .text = out.buffered() };
        }
        try self.page(read, &rows, false, read != .fill_above);
    }
};

fn firstRows(text: []const u8, count: usize) []const u8 {
    var end: usize = 0;
    for (0..count) |_| end = 1 + (std.mem.indexOfScalarPos(u8, text, end, '\n') orelse return text);
    return text[0..end];
}

test "feed selection joins forced cuts and copies each displayed body byte once" {
    const io = std.testing.io;
    const fixture = try FeedFixture.create();
    defer fixture.destroy();
    const segments = try fixture.held.tmp.dir.createFile(io, "segments", .{ .read = true });
    defer segments.close(io);
    const drawn: reads.Env.Drawn = .{ .key = .{ .position = 7 }, .fold = .closed, .colour = true, .width_method = .unicode, .tiles = false };
    const left: [feed_window.row_capacity]u8 = @splat('a');
    const right: [feed_window.row_capacity]u8 = @splat('b');
    const tool = tool_fold.heading_marker ++ "Run\n" ++ tool_fold.output_marker ++ "  Output\n" ++ tool_fold.output_marker;
    const sent = TerminalText.user_message_on ++ "Sent\n";
    const window = &fixture.held.screen.feed;
    try window.tools.set(drawn.key, .{ .open = true });
    for ([_]bool{ true, false }) |is_tool| for ([_][]const u8{ "\n", "" }) |separator| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        var writer = reads.Env.Pieces.Writer.begin(io, segments, &fixture.held.self.pieces, drawn);
        try writer.feed(if (is_tool) tool else sent);
        try writer.feed(&left);
        try writer.feed(separator);
        try writer.feed("\x1b[1m\u{200b}\x1b[0m");
        try writer.feed(&right);
        try writer.feed("\n");
        try writer.finish(.{ .key = drawn.key, .offset = 0, .length = writer.length, .tight = true });
        try fixture.appendPieces(alloc, segments, drawn);
        defer window.trim(window.count, 0);
        const layout: viewport.Layout = .{ .width = 96, .method = .unicode };
        const copy = try window.extractSelection(alloc, .{ .body = .{ .text = .{ .from = 0, .to = window.document.length } } }, layout, .{}, .clipboard);
        const expected = try std.mem.concat(alloc, u8, &.{ if (is_tool) "Run\n  Output\n" else "Sent\n", &left, separator, "\\u{200b}", &right });
        try std.testing.expectEqual(expected.len, copy.text.bytes.len);
        try std.testing.expectEqualStrings(expected, copy.text.bytes);
    };
}

test "feed selection from a closing mark into the next item has one line break at a piece cut" {
    const io = std.testing.io;
    const fixture = try FeedFixture.create();
    defer fixture.destroy();
    const held = fixture.held;
    const segments = try held.tmp.dir.createFile(io, "segments", .{ .read = true });
    defer segments.close(io);
    const drawn: reads.Env.Drawn = .{ .key = .{ .position = 7 }, .fold = .{ .open = .{ .output = true } }, .colour = true, .width_method = .unicode, .tiles = false };
    const window = &held.screen.feed;
    try window.tools.set(drawn.key, .{ .open = true, .parts = .{ .output = true } });
    const line: [@import("feed_pieces.zig").piece_bytes]u8 = @splat('x');
    var writer = reads.Env.Pieces.Writer.begin(io, segments, &held.self.pieces, drawn);
    try writer.feed(tool_fold.heading_marker ++ "Run\n" ++ tool_fold.output_marker ++ "  Output\n" ++ tool_fold.output_marker);
    try writer.feed(&line);
    try writer.feed("\n");
    const output = line[0 .. line.len - View.Mark.body.len - 2];
    var body: View.UserBody(*reads.Env.Pieces.Writer) = undefined;
    try body.init(&writer, output.len, true);
    try body.feed(output);
    _ = try body.finishMessage(.{ .position = drawn.key.position, .ordinal = 0, .content = .{ .text = .{ .length = output.len, .digest = @splat(0) } }, .part = .output });
    try writer.feed("\n");
    try writer.finish(.{ .key = drawn.key, .offset = 0, .length = writer.length, .tight = true });
    const alloc = held.arena.allocator();
    try fixture.appendPieces(alloc, segments, drawn);
    try window.append(&.{.{ .key = .{ .position = 8 }, .text = .{ .bytes = "next\n" }, .tight = true }});

    const view = &held.self.app_content;
    const frame = try view.widget().draw(.{ .arena = alloc, .cell_arena = alloc, .min = .{}, .max = held.size, .cell_size = .{} });
    const start = screenTextPoint(frame, "show less", 0, 0) orelse return error.TestUnexpectedResult;
    const end = screenTextPoint(frame, "next", 0, 0) orelse return error.TestUnexpectedResult;
    var ctx = held.context();
    for ([_]vaxis.Mouse.Type{ .press, .drag, .release }) |kind| {
        const at: ScreenPoint = if (kind == .press) start else .{ .col = end.col + 4, .row = end.row };
        try view.screenMouse(&ctx, .{ .row = at.row, .col = at.col, .button = .left, .type = kind, .mods = .{} });
    }
    try std.testing.expectEqualStrings("show less\nnext", lastClipboard(&ctx).?);
    try std.testing.expectEqual(start.row + 1, end.row);
}

test "SessionFrontend a delayed scan from another visit or Host cannot advance the cursor or clear the current queue" {
    const Change = enum { visit, host, reply };
    for (std.enums.values(Change)) |change| {
        const fixture = try FeedFixture.create();
        defer fixture.destroy();
        const self = &fixture.held.self;
        fixture.held.instance = @splat(1);
        self.chat.update(.{ .bound = .{ .resident = 1 } });
        try fixture.pageWithQueue(.opening, &.{.{ .key = 10, .text = "resident\n" }}, true, true, .{
            .queued = .{ .count = 1, .oldest_position = 10, .newest_admission = 7, .newest_position = 10 },
            .shown = .{ .admission = 7, .line = try .from("waiting") },
        });
        const before = self.chat.view(self.submission.facts(), true);
        const job = self.freeze(self.activityRead());
        job.result.page = job.request.read.activity.scan.page;
        job.result.cursor = .{ .position = 99 };
        job.result.queue_cutoff = 99;
        try self.launchWith(job, RowWorkers.ok);
        try awaitReader(fixture.held);
        self.reader.result.activity_instance = if (change == .reply) @splat(2) else fixture.held.instance;
        switch (change) {
            .visit => self.chat.update(.{ .bound = .{ .resident = 2 } }),
            .host => fixture.held.instance = @splat(2),
            .reply => {},
        }
        try self.settleReader();
        try self.settleReader();
        try std.testing.expectEqualDeep(before, self.chat.view(self.submission.facts(), true));
        try std.testing.expectEqual(7, self.queuedRow().?.newest);
        try std.testing.expectEqual(.scan, (try self.nextRead(.defer_margin)).?.feed.read);
    }
}

test "SessionFrontend a feed read started before a send is retried without advancing or losing a reveal" {
    for ([_]bool{ false, true }) |reveal| {
        const fixture = try FeedFixture.create();
        defer fixture.destroy();
        const self = &fixture.held.self;
        try fixture.page(.opening, &.{.{ .key = 1, .text = "earlier\n" }}, true, true);
        const before = self.chat.pace.at();
        const page = FeedPolicy.request(if (reveal) .fill_below else .scan, self.feedState());
        const job = self.freeze(if (reveal) .{ .reveal = .{ .key = .{ .position = 9 } } } else self.scheduledRead(.scan, page));
        job.result.page = page;
        if (reveal) {
            self.chat.asks.reveal = .{ .reading = .{ .request = self.pageAsked(), .key = job.request.read.reveal.key } };
        }
        job.result.cursor = .{ .position = 99 };
        const stale_stop = "◌ not sent\nwaiting\n";
        try fixture.file.writePositionalAll(std.testing.io, stale_stop, 0);
        job.result.row_count = 1;
        job.result.low = .{ .position = 9 };
        job.result.high = .{ .position = 9, .ordinal = std.math.maxInt(u64) };
        job.result.at_end = true;
        job.result.rows[0] = .{ .key = .{ .position = 9 }, .offset = 0, .length = stale_stop.len, .tight = false };
        try self.launchWith(job, struct {
            fn complete(_: *anyopaque, _: *Task) !void {}
        }.complete);
        const key: [36]u8 = @splat('K');
        const ticket = self.input.submitText("waiting");
        try self.submission.acceptTestMessage(ticket, key, .{});
        defer _ = self.submission.send(.dispose) catch unreachable;
        try self.settleReader();
        try std.testing.expectEqualDeep(before, self.chat.pace.at());
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, try fixture.held.shown(), "waiting"));
        if (reveal) {
            try std.testing.expect(self.chat.asks.reveal == .queued);
            try std.testing.expectEqualDeep(@as(feed_window.Key, .{ .position = 9 }), self.chat.asks.reveal.queued);
        }
        try fixture.page(.scan, &.{.{ .key = 9, .text = "◌ not sent\nwaiting\n", .excluded_key = key, .queue_terminal = true }}, false, true);
        const stopped = try fixture.held.shown();
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, stopped, "waiting"));
        try std.testing.expect(std.mem.indexOf(u8, stopped, "Stopped before it ran") != null);
    }
}

test "SessionFrontend an approval on the current Turn keeps an unbound Message queued on refresh" {
    const key: [36]u8 = @splat('K');
    var fixture = try FeedFixture.create();
    defer fixture.destroy();
    const self = &fixture.held.self;
    try self.submission.acceptTestMessage(self.input.submitText("waiting original"), key, .{ .store = try .from("origin") });
    defer _ = self.submission.send(.dispose) catch unreachable;
    const before = try fixture.held.shown();
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, before, "waiting original"));
    var observed: protocol_reply.CommandObservation = .{ .key = try .from(&key), .status = .accepted, .kind = .message, .state = .waiting_for_permission };
    fixture.opening_verdict = Submission.verdict(observed);
    try fixture.pageWithQueue(.opening, &.{.{ .key = 10, .text = "", .admission = true, .message_key = key }}, true, true, .{
        .queued = .{ .count = 1, .oldest_position = 10, .newest_admission = 7, .newest_position = 10 },
        .shown = .{ .admission = 7, .line = try .from("waiting original") },
    });
    self.chat.live.work.state = .{ .approval = .{ .since = 1 } };
    const queued = try fixture.held.shown();
    try std.testing.expect(std.mem.indexOf(u8, queued, "Needs approval") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, queued, "waiting original"));
    try std.testing.expect(std.mem.indexOf(u8, queued, "(faded) waiting original") != null);
    observed.binding = .{ .turn = 2, .operation = 3, .attempt = 1 };
    fixture.opening_verdict = Submission.verdict(observed);
    try fixture.page(.opening, &.{.{ .key = 12, .text = "later\n" }}, false, true);
    try std.testing.expect(std.mem.indexOf(u8, try fixture.held.shown(), "waiting original") == null);
}

test "SessionFrontend a watched send appears once while a snapshot empties before its terminal row attaches" {
    const Worker = struct {
        fn wait(raw: *anyopaque, task: *Task) !void {
            const ready: *std.Io.Event = @ptrCast(@alignCast(raw));
            ready.waitUncancelable(task.io);
        }

        fn finish(ready: *std.Io.Event, frontend: *Self) !void {
            ready.set(std.testing.io);
            try std.testing.expect(frontend.joinAdmission() == .accepted);
        }
    };
    const key: [36]u8 = @splat('K');
    for ([_]bool{ false, true }) |receipt_first| for ([_]bool{ false, true }) |stopped| {
        const fixture = try FeedFixture.create();
        defer fixture.destroy();
        const self = &fixture.held.self;
        try fixture.page(.opening, &.{.{ .key = 1, .text = "earlier\n" }}, true, true);
        const ticket = self.input.submitText("waiting original");
        try self.submission.prepareTestMessage(ticket, key, .{});
        var ready: std.Io.Event = .unset;
        try self.submission.task.start(std.testing.io, &ready, Worker.wait);
        errdefer {
            ready.set(std.testing.io);
            _ = self.submission.join();
        }
        if (receipt_first) try Worker.finish(&ready, self);
        try std.testing.expectEqualStrings("waiting original", try self.input.message(ticket));
        var line: queued_line.Line = .{};
        try line.set("waiting original");
        try fixture.pageWithQueue(.scan, &.{.{ .key = 10, .text = "", .admission = true, .message_key = key }}, false, false, .{
            .queued = .{ .count = 1, .oldest_position = 10, .newest_admission = 7, .newest_position = 10 },
            .shown = .{ .admission = 7, .line = line },
        });
        if (!receipt_first) {
            try std.testing.expectEqualStrings("waiting original", try self.input.message(ticket));
            try Worker.finish(&ready, self);
        }
        try std.testing.expectError(error.NoSubmission, self.input.message(ticket));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, try fixture.held.shown(), "waiting original"));
        try fixture.page(.scan, &.{}, false, false);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, try fixture.held.shown(), "waiting original"));
        if (stopped) {
            try fixture.page(.scan, &.{.{ .key = 11, .text = "◌ not sent\nwaiting original\n", .excluded_key = key, .queue_terminal = true }}, false, true);
        } else {
            try fixture.page(.scan, &.{.{ .key = 11, .text = "waiting original\n", .message_key = key, .queue_terminal = true }}, false, true);
        }
        const terminal = try fixture.held.shown();
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, terminal, "waiting original"));
        if (stopped) try std.testing.expect(std.mem.indexOf(u8, terminal, "Stopped before it ran") != null);
        try std.testing.expect((try self.submission.send(.dispose)).release == null);
    };
}

test "SessionFrontend an unconfirmed send's note shows once, under its row while the feed holds it" {
    const key: [36]u8 = @splat('K');
    for ([_]bool{ false, true }) |evicted| {
        const fixture = try FeedFixture.create();
        defer fixture.destroy();
        const self = &fixture.held.self;
        try fixture.page(.opening, &.{.{ .key = 1, .text = "earlier\n" }}, true, true);
        const ticket = self.input.submitText("waiting original");
        self.submission.core.intent = .{ .message = ticket };
        self.submission.core.progress.state = .unconfirmed;
        self.submission.core.key = key;
        self.submission.core.queue.message = .{ .key = key, .before_newest = null, .watched = .{ .key = key, .admission = 7, .position = 10, .state = .queued, .end = 10 } };
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, try fixture.held.shown(), "Not confirmed"));
        try fixture.page(.scan, &.{.{ .key = 10, .text = "waiting original\n", .message_key = key }}, false, true);
        try std.testing.expect(self.submission.facts().queuedNotePhase() != null);
        if (evicted) self.screen.feed.trim(0, self.screen.feed.count);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, try fixture.held.shown(), "Not confirmed"));
    }
}

test "SessionFrontend Opening settles a represented preview after a detached terminal scan" {
    const key: [36]u8 = @splat('K');
    for ([_]Submission.Verdict{ .taken, .stopped }) |verdict| for ([_]bool{ false, true }) |inside| {
        var fixture = try FeedFixture.create();
        defer fixture.destroy();
        const self = &fixture.held.self;
        try self.submission.acceptTestMessage(self.input.submitText("waiting original"), key, .{ .store = try .from("origin") });
        defer _ = self.submission.send(.dispose) catch unreachable;
        try fixture.pageWithQueue(.opening, &.{.{ .key = 10, .text = "", .admission = true, .message_key = key }}, false, false, .{
            .queued = .{ .count = 1, .oldest_position = 10, .newest_admission = 7, .newest_position = 10 },
            .shown = .{ .admission = 7, .line = try .from("waiting original") },
        });
        try std.testing.expect(!self.input.lent());
        try fixture.page(.fill_below, &.{.{ .key = 11, .text = "earlier\n" }}, false, false);
        const terminal: FeedFixture.Row = if (verdict == .stopped)
            .{ .key = 12, .text = "◌ not sent\nwaiting original\n", .excluded_key = key, .queue_terminal = true }
        else
            .{ .key = 12, .text = "waiting original\n", .message_key = key, .queue_terminal = true };
        try fixture.page(.scan, &.{terminal}, false, true);
        try std.testing.expect(self.screen.feed.indexOf(.{ .position = 12 }) == null);
        fixture.opening_verdict = verdict;
        try fixture.page(.opening, &.{.{ .key = 11, .text = "earlier\n" }}, false, false);
        try std.testing.expect(self.submission.facts().queueView(null, true).local);
        const later: FeedFixture.Row = .{ .key = 13, .text = "later\n" };
        try fixture.page(.opening, if (inside) &.{ terminal, later } else &.{later}, false, true);
        const shown = try fixture.held.shown();
        try std.testing.expectEqual(@as(usize, @intFromBool(inside)), std.mem.count(u8, shown, "waiting original"));
        try std.testing.expectEqual(verdict == .stopped, std.mem.indexOf(u8, shown, "Stopped before it ran") != null);
        try std.testing.expect(self.submission.facts().queue.openingProbe() == null);
    };
}

test "SUI-166 an attached terminal row hides the queued row it ends" {
    const fixture = try FeedFixture.create();
    defer fixture.destroy();
    const self = &fixture.held.self;
    try fixture.page(.opening, &.{.{ .key = 24, .text = "earlier\n" }}, true, false);
    self.chat.queue.queued = .{ .count = 20, .oldest_position = 5, .newest_admission = 21, .newest_position = 24 };
    self.chat.queue.line = .{ .admission = 21, .line = .{} };
    try self.chat.queue.line.?.line.set("queued-19");
    try std.testing.expect(self.queuedRow() != null);
    try fixture.page(.fill_below, &.{.{ .key = 45, .text = "queued-19\n", .queue_terminal = true }}, false, true);
    try std.testing.expect(self.queuedRow() == null);
    try std.testing.expect(std.mem.indexOf(u8, try fixture.held.shown(), "queued-19") != null);
}

test "SUI-166 a replay page whose aggregate is refused still hands off the keyed pending Message" {
    const fixture = try FeedFixture.create();
    defer fixture.destroy();
    const self = &fixture.held.self;
    const ticket = self.input.submitText("local input");
    try self.submission.acceptTestMessage(ticket, @splat('K'), .{});
    defer _ = self.submission.send(.dispose) catch unreachable;
    try fixture.page(.opening, &.{.{ .key = 1, .text = "earlier\n" }}, true, true);
    self.chat.queue.update(.{ .landed = .{ .cutoff = 100, .queued = .{}, .line = null } });
    self.chat.queue.queued = .{ .count = 2, .oldest_position = 3, .newest_admission = 7, .newest_position = 50 };
    self.chat.queue.line = .{ .admission = 7, .line = .{} };
    try self.chat.queue.line.?.line.set("local input");
    try fixture.page(.scan, &.{.{ .key = 3, .text = "", .admission = true, .message_key = @splat('K') }}, false, false);
    try std.testing.expect(self.chat.queue.through == 100);
    try std.testing.expectEqual(queue_lifecycle.Phase.represented, self.submission.core.queue.message.?.phase);
}

fn queuedAndTakenAcrossWork() !void {
    for ([_]u16{ 46, 140 }) |width| {
        const fixture = try FeedFixture.create();
        defer fixture.destroy();
        const self = &fixture.held.self;
        fixture.held.size.width = width;
        try fixture.page(.opening, &.{.{ .key = 9, .text = "first request\n" }}, true, true);
        self.chat.live.work.state = .{ .working = .{ .since = 1 } };
        const working = try fixture.held.shown();
        try std.testing.expect(std.mem.indexOf(u8, working, "first request") != null);
        try std.testing.expect(std.mem.indexOf(u8, working, "Thinking") != null);
        const ticket = self.input.submitText("waiting one");
        try self.submission.acceptTestMessage(ticket, @splat('K'), .{ .admission = 1 });
        defer _ = self.submission.send(.dispose) catch unreachable;
        var first_line: queued_line.Line = .{};
        try first_line.set("waiting one");
        try fixture.pageWithQueue(.scan, &.{.{ .key = 10, .text = "", .admission = true, .message_key = @splat('K') }}, true, true, .{
            .queued = .{ .count = 1, .oldest_position = 10, .newest_admission = 1, .newest_position = 10 },
            .shown = .{ .admission = 1, .line = first_line },
        });
        try std.testing.expect(!self.submission.facts().message_settled);
        self.chat.live.work.state = .{ .working = .{ .since = 1 } };
        const queued = try fixture.held.shown();
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, queued, "waiting one"));
        try std.testing.expect(std.mem.indexOf(u8, queued, "(faded) waiting one") != null);
        self.chat.live.work.state = .{ .working = .{ .since = 1, .compaction = true } };
        const compacting = try fixture.held.shown();
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, compacting, "waiting one"));
        try std.testing.expect(std.mem.indexOf(u8, compacting, "(faded) waiting one") != null);
        try std.testing.expect(std.mem.indexOf(u8, compacting, "Compacting") != null);
        try fixture.pageWithQueue(.scan, &.{.{ .key = 11, .text = "× Tool call · rejected\n" }}, true, true, .{
            .queued = .{ .count = 1, .oldest_position = 10, .newest_admission = 1, .newest_position = 10 },
            .shown = .{ .admission = 1, .line = first_line },
        });
        self.chat.live.work.state = .{ .working = .{ .since = 1 } };
        const rejected = try fixture.held.shown();
        try std.testing.expect(std.mem.indexOf(u8, rejected, "Tool call · rejected") != null);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, rejected, "waiting one"));
        try std.testing.expect(std.mem.indexOf(u8, rejected, "(faded) waiting one") != null);
        try fixture.page(.scan, &.{.{ .key = 12, .text = "waiting one\n", .message_key = @splat('K') }}, true, true);
        self.chat.live.work.state = .{ .working = .{ .since = 1 } };
        self.chat.queue.queued = .{ .count = 1, .oldest_position = 13, .newest_admission = 2, .newest_position = 13 };
        self.chat.queue.line = .{ .admission = 2, .line = .{} };
        try self.chat.queue.line.?.line.set("waiting two");
        const taken = try fixture.held.shown();
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, taken, "waiting one"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, taken, "waiting two"));
        try std.testing.expect(std.mem.indexOf(u8, taken, "(faded) waiting one") == null);
        try std.testing.expect(std.mem.indexOf(u8, taken, "(faded) waiting two") != null);
    }

    const assertFrame = struct {
        fn check(held: *HeldFrontend, draft: []const u8, queued: bool) !void {
            const shown = try held.shown();
            try std.testing.expectEqualStrings(draft, held.self.input.composition().bytes);
            if (draft.len != 0) try std.testing.expect(std.mem.indexOf(u8, shown, draft) != null);
            try std.testing.expect(std.mem.indexOf(u8, shown, "Tool call · rejected") != null);
            try std.testing.expect(std.mem.indexOf(u8, shown, "Thinking") != null);
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, shown, "MIDTURN-HI"));
            try std.testing.expect((std.mem.indexOf(u8, shown, "(faded) MIDTURN-HI") != null) == queued);
        }
    }.check;
    for ([_]u16{ 46, 140 }) |width| for ([_]bool{ true, false }) |rejection_first| {
        const fixture = try FeedFixture.create();
        defer fixture.destroy();
        const held = fixture.held;
        const self = &held.self;
        held.size.width = width;
        held.size.height = if (width == 46) 30 else 40;
        try fixture.page(.opening, &.{.{ .key = 9, .text = "FIRST-QUESTION\n" }}, true, true);
        self.chat.live.work.state = .{ .working = .{ .since = 1 } };
        if (rejection_first) {
            try fixture.page(.scan, &.{.{ .key = 10, .text = "× Tool call · rejected\n" }}, true, true);
            self.chat.live.work.state = .{ .working = .{ .since = 1 } };
            const rejected = try held.shown();
            try std.testing.expect(std.mem.indexOf(u8, rejected, "Tool call · rejected") != null);
            try std.testing.expect(std.mem.indexOf(u8, rejected, "Thinking") != null);
            try std.testing.expect(std.mem.indexOf(u8, rejected, "MIDTURN-HI") == null);
        }
        self.chat.queue.queued = .{ .count = 1, .oldest_position = 11, .newest_admission = 1, .newest_position = 11 };
        self.chat.queue.line = .{ .admission = 1, .line = .{} };
        try self.chat.queue.line.?.line.set("MIDTURN-HI");
        if (rejection_first) {
            try assertFrame(held, "", true);
        } else {
            const queued = try held.shown();
            try std.testing.expect(std.mem.indexOf(u8, queued, "Thinking") != null);
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, queued, "MIDTURN-HI"));
            try std.testing.expect(std.mem.indexOf(u8, queued, "(faded) MIDTURN-HI") != null);
        }
        if (!rejection_first) {
            try fixture.page(.scan, &.{
                .{ .key = 12, .text = "× Tool call · rejected\n" },
                .{ .key = 13, .text = "MIDTURN-HI\n" },
            }, true, true);
            self.chat.queue.queued = .{};
            self.chat.queue.line = null;
            self.chat.live.work.state = .{ .working = .{ .since = 1 } };
            try assertFrame(held, "", false);
        }
        const edits = [_]struct { keys: []const u8, draft: []const u8 }{
            .{ .keys = "x", .draft = "x" },
            .{ .keys = "\x7f", .draft = "" },
            .{ .keys = "y", .draft = "y" },
            .{ .keys = "\x7f", .draft = "" },
        };
        for (edits) |edit| {
            try held.keys(edit.keys);
            try assertFrame(held, edit.draft, rejection_first);
        }
        if (rejection_first) {
            try fixture.page(.scan, &.{
                .{ .key = 12, .text = "AFTER-REJECTION\n" },
                .{ .key = 13, .text = "MIDTURN-HI\n" },
            }, true, true);
            self.chat.queue.queued = .{};
            self.chat.queue.line = null;
            self.chat.live.work.state = .{ .working = .{ .since = 1 } };
            try assertFrame(held, "", false);
            const taken = try held.shown();
            try std.testing.expect(std.mem.indexOf(u8, taken, "AFTER-REJECTION") != null);
        }
    };
}

fn localQueueHandoff() !void {
    for ([_]u16{ 46, 140 }) |width| {
        const fixture = try FeedFixture.create();
        defer fixture.destroy();
        const held = fixture.held;
        const self = &held.self;
        held.size.width = width;
        const ticket = self.input.submitText("queued original");
        self.submission.core.intent = .{ .message = ticket };
        self.submission.core.key = @splat('K');
        self.submission.core.progress.state = .submitting;
        defer {
            self.submission.core.intent = null;
            self.input.release(ticket) catch unreachable;
        }
        try fixture.page(.opening, &.{.{ .key = 1, .text = "first\n" }}, true, true);
        self.chat.live.work.state = .{ .working = .{ .since = 1 } };
        self.chat.queue.queued = .{ .count = 1, .oldest_position = 1, .newest_admission = 8, .newest_position = 1 };
        self.chat.queue.line = .{ .admission = 8, .line = .{} };
        try self.chat.queue.line.?.line.set("unrelated queued");
        _ = self.submission.send(.{ .observe = .{ .begin = .{ .key = @splat('K'), .before = self.chat.queue.facts() } } }) catch unreachable;
        const local = try held.shown();
        try std.testing.expect(std.mem.indexOf(u8, local, "(faded) unrelated queued") != null);
        try std.testing.expect(std.mem.indexOf(u8, local, "(faded) 2 ·") == null);
        try std.testing.expect(std.mem.indexOf(u8, local, "(faded) queued original") != null);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, local, "queued original"));
        self.chat.queue.queued = .{ .count = 2, .oldest_position = 1, .newest_admission = 9, .newest_position = 2 };
        self.chat.queue.line = .{ .admission = 9, .line = .{} };
        try self.chat.queue.line.?.line.set("queued original");
        const ambiguous = try held.shown();
        try std.testing.expect(std.mem.indexOf(u8, ambiguous, "(faded) 2 · in Host queue") != null);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, ambiguous, "queued original"));
        try fixture.page(.scan, &.{.{ .key = 2, .text = "", .admission = true, .message_key = @splat('K') }}, true, true);
        const partial = try held.shown();
        try std.testing.expect(std.mem.indexOf(u8, partial, "(faded) queued original") != null);
        try std.testing.expect(self.submission.facts().queueView(null, true).held);
        self.chat.queue.queued = .{ .count = 1, .oldest_position = 2, .newest_admission = 9, .newest_position = 2 };
        self.chat.queue.line = .{ .admission = 9, .line = .{} };
        try self.chat.queue.line.?.line.set("queued original");
        const pending = try held.shown();
        try std.testing.expect(std.mem.indexOf(u8, pending, "(faded) queued original") != null);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, pending, "queued original"));
        self.chat.queue.queued = .{};
        try fixture.page(.opening, &.{.{ .key = 3, .text = "queued original\n", .message_key = @splat('K') }}, true, true);
        const applied = try held.shown();
        try std.testing.expect(std.mem.indexOf(u8, applied, "(faded) queued original") == null);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, applied, "queued original"));
    }
}

fn localAppliedFill() !void {
    const fixture = try FeedFixture.create();
    defer fixture.destroy();
    const self = &fixture.held.self;
    const ticket = self.input.submitText("local input");
    try self.submission.acceptTestMessage(ticket, @splat('K'), .{});
    defer _ = self.submission.send(.dispose) catch unreachable;
    try fixture.page(.opening, &.{}, true, true);
    self.chat.queue.queued = .{ .count = 2, .oldest_position = 1, .newest_admission = 7, .newest_position = 2 };
    self.chat.queue.line = .{ .admission = 7, .line = .{} };
    try self.chat.queue.line.?.line.set("local input");
    self.screen.feed.at_end = false;
    try fixture.page(.fill_below, &.{.{ .key = 3, .text = "local input\n", .message_key = @splat('K') }}, false, true);
    const shown = try fixture.held.shown();
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, shown, "local input"));
    try std.testing.expect(std.mem.indexOf(u8, shown, "(faded) local input") == null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "(faded) in Host queue") != null);
}

fn constrainedQueueRecovery() !void {
    for ([_]Submission.State{ .unconfirmed, .rejected }) |state| {
        var fixture: ChromeFixture = undefined;
        try fixture.init();
        defer fixture.deinit();
        const self = fixture.self;
        const ticket = self.input.submitText("original");
        self.submission.core.intent = .{ .message = ticket };
        self.submission.core.key = @splat('K');
        self.submission.core.progress.state = state;
        defer {
            self.submission.core.intent = null;
            self.input.release(ticket) catch unreachable;
        }
        testEnsureQueue(self);
        const entered = self.input.typed("\x1b[200~a\nb\nc\nd\ne\nf\x1b[201~");
        try std.testing.expect(entered == .editor and entered.editor != .refused);
        try std.testing.expectEqualStrings("a\nb\nc\nd\ne\nf", self.input.composition().bytes);
        const arena = fixture.arena.allocator();
        const surface = try fixture.widget.draw(.{ .arena = arena, .cell_arena = arena, .min = .{}, .max = .{ .width = 20, .height = 8 }, .cell_size = .{} });
        const action = if (state == .rejected) "/discard" else "ctrl+r retries";
        if (!self.chrome.noteVisible()) try std.testing.expectEqualStrings(action, self.chrome.status.key.label);
        var screen: vaxis.Screen = try .init(arena, .{ .rows = 8, .cols = 20, .x_pixel = 0, .y_pixel = 0 });
        const window: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 20, .height = 8, .screen = &screen };
        try surface.render(window, self.app_input.composer.widget());
        var found = false;
        for (0..8) |row| {
            var output: std.Io.Writer.Allocating = .init(arena);
            for (0..20) |column| {
                const cell = screen.readCell(@intCast(column), @intCast(row)) orelse continue;
                try output.writer.writeAll(cell.char.grapheme);
            }
            if (std.mem.indexOf(u8, output.written(), action) != null) found = true;
        }
        try std.testing.expect(found);
        try std.testing.expectEqualStrings("a\nb\nc\nd\ne\nf", self.input.composition().bytes);
    }
}

fn scrollbackQueueRecovery() !void {
    var fixture: ChromeFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const self = fixture.self;
    _ = try fixture.rows();
    try fixture.press(.{ .codepoint = vaxis.Key.up, .mods = .{ .shift = true } });
    try std.testing.expect(!self.screen.anchor.following());
    const ticket = self.input.submitText("original");
    self.submission.core.intent = .{ .message = ticket };
    self.submission.core.key = @splat('K');
    self.submission.core.progress.state = .unconfirmed;
    defer {
        self.submission.core.intent = null;
        self.input.release(ticket) catch unreachable;
    }
    const shown = try fixture.rows();
    try std.testing.expect(ChromeFixture.findEnding(&shown, "ctrl+r retries ─╯") != null);
    self.screen.feed.at_end = false;
    for ([_]Submission.State{ .unconfirmed, .rejected }) |state| {
        self.submission.core.progress.state = state;
        const historical = try fixture.rows();
        const action = if (state == .rejected) "/discard ─╯" else "ctrl+r retries ─╯";
        try std.testing.expect(ChromeFixture.findEnding(&historical, action) != null);
    }
}

fn localQueueImage() !void {
    const fixture = try FeedFixture.create();
    defer fixture.destroy();
    const self = &fixture.held.self;
    const image = try Input.Image.validate(@embedFile("codecs/fixtures/image-input/pixel.png"));
    try self.input.addImage(image);
    const ticket = self.input.submitText("caption");
    self.submission.core.intent = .{ .message = ticket };
    self.submission.core.key = @splat('K');
    self.submission.core.progress.state = .submitting;
    defer {
        self.submission.core.intent = null;
        self.input.release(ticket) catch unreachable;
    }
    try fixture.page(.opening, &.{}, true, true);
    const shown = try fixture.held.shown();
    try std.testing.expect(std.mem.indexOf(u8, shown, "(faded) [Image 1] caption") != null);
    _ = self.input.append("next draft");
    try std.testing.expectEqualStrings("next draft", self.input.composition().bytes);
    try std.testing.expectEqual(1, (try self.input.messageImages(ticket)).len);
}

fn newerQueueHandoff() !void {
    const fixture = try FeedFixture.create();
    defer fixture.destroy();
    const self = &fixture.held.self;
    const original = self.input.submitText("local original");
    try self.submission.acceptTestMessage(original, @splat('K'), .{});
    defer _ = self.submission.send(.dispose) catch unreachable;
    try fixture.page(.opening, &.{}, true, true);
    const before = try fixture.held.shown();
    try std.testing.expect(std.mem.indexOf(u8, before, "(faded) local original") != null);
    var other: queued_line.Line = .{};
    try other.set("newer input");
    try fixture.pageWithQueue(.scan, &.{
        .{ .key = 2, .text = "", .admission = true, .message_key = @splat('K') },
        .{ .key = 4, .text = "", .admission = true, .message_key = @splat('J') },
    }, true, true, .{
        .queued = .{ .count = 2, .oldest_position = 2, .newest_admission = 8, .newest_position = 4 },
        .shown = .{ .admission = 8, .line = other },
    });
    try std.testing.expect(!self.submission.facts().message_settled);
    const after = try fixture.held.shown();
    try std.testing.expect(std.mem.indexOf(u8, after, "(faded) newer input") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, after, "local original"));
    _ = self.input.append("next draft");
    try std.testing.expectEqualStrings("next draft", self.input.composition().bytes);
}

fn stoppedQueueHandoff() !void {
    const fixture = try FeedFixture.create();
    defer fixture.destroy();
    const self = &fixture.held.self;
    const ticket = self.input.submitText("stopped original");
    try self.submission.acceptTestMessage(ticket, @splat('K'), .{});
    defer _ = self.submission.send(.dispose) catch unreachable;
    try fixture.page(.opening, &.{}, true, true);
    try fixture.page(.scan, &.{.{ .key = 2, .text = "◌ not sent\nother\n", .excluded_key = @splat('J') }}, true, true);
    try std.testing.expect(self.submission.facts().message_settled);
    try fixture.page(.scan, &.{.{ .key = 3, .text = "◌ not sent\nstopped original\n", .excluded_key = @splat('K') }}, true, true);
    try std.testing.expect(!self.submission.facts().message_settled);
    try say_text.expect("! Stopped before it ran · send it again to run it", self.notice.current(self.nowMs()).?);
    const shown = try fixture.held.shown();
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, shown, "stopped original"));
    self.notice.update(.dismiss);
    try fixture.page(.opening, &.{.{ .key = 3, .text = "◌ not sent\nstopped original\n", .excluded_key = @splat('K') }}, true, true);
    try std.testing.expect(self.notice.current(self.nowMs()) == null);
}

fn queuedAdmissionRecovery() !void {
    const fixture = try FeedFixture.create();
    defer fixture.destroy();
    const self = &fixture.held.self;
    const ticket = self.input.submitText("uncertain queued input");
    self.submission.core.intent = .{ .message = ticket };
    self.submission.core.key = @splat('K');
    self.submission.core.progress.state = .unconfirmed;
    self.submission.core.progress.update(.published);
    defer {
        self.submission.core.intent = null;
        self.input.release(ticket) catch unreachable;
    }
    var line: queued_line.Line = .{};
    try line.set("uncertain queued input");
    try fixture.pageWithQueue(.opening, &.{.{ .key = 10, .text = "", .admission = true, .message_key = @splat('K') }}, true, true, .{
        .queued = .{ .count = 1, .oldest_position = 10, .newest_admission = 1, .newest_position = 10 },
        .shown = .{ .admission = 1, .line = line },
    });
    self.chat.live.work.state = .{ .working = .{ .since = 1 } };
    const shown = try fixture.held.shown();
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, shown, "uncertain queued input"));
    try std.testing.expect(std.mem.indexOf(u8, shown, "(faded) uncertain queued input") != null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "Not confirmed") != null);
    try std.testing.expectEqualStrings("uncertain queued input", self.submission.message().?.text);
}

fn keyedAcceptedHandoff() !void {
    const fixture = try FeedFixture.create();
    defer fixture.destroy();
    const self = &fixture.held.self;
    const original = self.input.submitText("accepted keyed original");
    try self.submission.acceptTestMessage(original, @splat('K'), .{});
    defer _ = self.submission.send(.dispose) catch unreachable;
    _ = self.input.append("next draft");
    try fixture.page(.opening, &.{.{ .key = 10, .text = "other message\n", .message_key = @splat('J') }}, true, true);
    try std.testing.expect(self.submission.facts().message_settled);
    try std.testing.expectEqualStrings("accepted keyed original", self.submission.message().?.text);
    try fixture.page(.opening, &.{.{ .key = 11, .text = "accepted keyed original\n", .message_key = @splat('K') }}, true, true);
    try std.testing.expect(!self.submission.facts().message_settled);
    try std.testing.expect(!self.input.lent());
    try std.testing.expectEqualStrings("next draft", self.input.composition().bytes);
    const shown = try fixture.held.shown();
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, shown, "accepted keyed original"));
}

test "SessionFrontend a wrapped Message action appears once even when its last admission still says queued" {
    const fixture = try FeedFixture.create();
    defer fixture.destroy();
    const held = fixture.held;
    const self = &held.self;
    const key: [36]u8 = @splat('K');
    self.submission.core.intent = .{ .message = self.input.submitText("keyed original") };
    self.submission.core.key = key;
    self.submission.core.progress.state = .unconfirmed;
    self.submission.core.queue.message = .{ .key = key, .before_newest = null, .watched = .{ .key = key, .admission = 7, .position = 10, .state = .queued, .end = 10 } };
    try fixture.page(.opening, &.{
        .{ .key = 10, .text = "keyed original\n", .message_key = key },
        .{ .key = 11, .text = "later reply\n" ++ @as([10]u8, @splat(10)) },
    }, true, true);
    held.screen.anchor.apply(.{ .pin = .{ .key = .{ .position = 10 } } });
    self.notice.update(.{ .show = .{ .say = Say.quiet("Copied"), .now_ms = self.nowMs() } });
    for ([_]u16{ 7, 6, 5, 6, 7 }) |height| {
        held.size = .{ .width = 23, .height = height };
        const shown = try held.shown();
        errdefer std.debug.print("{s}\n", .{shown});
        try std.testing.expect(std.mem.indexOf(u8, shown, "keyed original") != null);
        try std.testing.expect(std.mem.indexOf(u8, shown, "Not confirmed") != null);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, shown, keymap.retry_hint));
        try std.testing.expectEqual(height == 5, std.mem.indexOf(u8, firstRows(shown, height - 1), keymap.retry_hint) == null);
    }
}

fn uncertainAppliedHandoff() !void {
    const fixture = try FeedFixture.create();
    defer fixture.destroy();
    const held = fixture.held;
    const self = &held.self;
    const key: [36]u8 = @splat('K');
    const original = self.input.submitText("keyed original");
    self.submission.core.intent = .{ .message = original };
    self.submission.core.key = key;
    self.submission.core.progress.state = .unconfirmed;
    self.submission.core.progress.update(.published);
    defer {
        self.submission.core.intent = null;
        self.input.release(original) catch unreachable;
    }
    try fixture.page(.opening, &.{
        .{ .key = 9, .text = "earlier history\n" ++ @as([32]u8, @splat(10)) ++ "earlier reply\n" },
        .{ .key = 10, .text = "keyed original\n", .message_key = key },
    }, true, true);
    try std.testing.expect(!self.submission.facts().queueView(null, true).held);
    try std.testing.expect(self.submission.facts().view != null);
    const shown = try held.shown();
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, shown, "keyed original"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, shown, "Not confirmed · ctrl+r retries original"));
    try held.keys("\x1b[5~");
    const away = try held.draw();
    try std.testing.expect(std.mem.indexOf(u8, try held.rendered(away), "keyed original") == null);
    var ctx = held.context();
    try clickFooterWord(&ctx, away, keymap.retry_hint, held.size.height.? - 1);
    try std.testing.expect(!self.panel.shown());
    self.submission.directory = try std.fmt.allocPrint(held.arena.allocator(), "{s}/feed-page", .{self.directory});
    _ = try self.submission.advance();
    try std.testing.expect(self.submission.join() == .failed);
    try std.testing.expectEqual(key, self.submission.facts().view.?.key);
    try held.keys("\x1b[6~");
    const returned = try held.shown();
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, returned, "Not confirmed · ctrl+r retries original"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, returned, keymap.retry_hint));
    self.screen.feed.trim(self.screen.feed.count, 0);
    self.screen.feed.at_end = true;
    const evicted = try held.shown();
    try std.testing.expect(std.mem.indexOf(u8, evicted, "keyed original") == null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, evicted, keymap.retry_hint));
    try std.testing.expectEqualStrings("keyed original", try self.input.message(original));
}

const folded_messages = [_][]const u8{ "A\nA\nA\nA\n", "B\nB\nB\nB\n", "C\nC\nC\nC\n", "D\nD\n", "E\nE\nE\nE\n", "F\nF\nF\n", "" };

test "SessionFrontend Page Up reaches the earlier answer with seven grouped ranges and pages their members on demand" {
    const fixture = try FeedFixture.create();
    defer fixture.destroy();
    const held = fixture.held;
    try fixture.beginScroll();
    defer held.root.endSwitch();
    var rows: [13]FeedFixture.Row = undefined;
    var position: u64 = 2;
    for ([_]u64{ 85, 130, 154, 16, 9, 10, 102 }, folded_messages, 0..) |count, text, i| {
        const range: feed_window.StepRange = .{ .first = .{ .position = position, .ordinal = 0 }, .last = .{ .position = position + count - 1, .ordinal = 0 }, .count = count, .first_at = 1, .last_at = 1 };
        rows[2 * i] = .{ .key = position, .text = "\n", .steps = .{ .collapsed = range } };
        position += count;
        if (text.len != 0) {
            rows[2 * i + 1] = .{ .key = position, .text = text };
            position += 1;
        }
    }
    try fixture.page(.opening, &rows, false, true);
    const window = &held.screen.feed;
    try std.testing.expectEqual(13, window.count);
    try std.testing.expectEqual(513, window.high.?.position);
    try std.testing.expect(std.mem.indexOf(u8, try held.shownThroughRoot(), "102 steps") != null);
    try fixture.page(.fill_above, &.{.{ .key = 1, .text = "Earlier answer\n" }}, true, false);
    try held.keys("\x1b[5~");
    try std.testing.expect(std.mem.indexOf(u8, try held.shownThroughRoot(), "Earlier answer") != null);
    try held.keys("\x1b[6~");
    const range = rows[12].steps.collapsed;
    const key = feed_window.Key.from(range.first);
    const frontend = &held.self;
    frontend.toggleGroup(key);
    try std.testing.expectEqual(range, frontend.chat.asks.queued.ready.target.group);
    frontend.dropOpenRequest();
    try fixture.file.writePositionalAll(std.testing.io, "Read files\n", 0);
    frontend.job.result.row_count = 16;
    for (frontend.job.result.rows[0..16], 0..) |*row, i| {
        row.* = .{ .key = .{ .position = key.position + i }, .offset = 0, .length = "Read files\n".len, .tight = true, .joins_group = true, .steps = .{ .member = range } };
    }
    try frontend.showMembers(range);
    try std.testing.expectEqual(range, window.moreMembers(false).?);
    try fixture.page(.fill_below, &.{.{ .key = key.position + 16, .text = "Next detail\n", .steps = .{ .member = range } }}, false, false);
    try std.testing.expectEqual(range, window.stepsAt(.{ .position = key.position + 16 }).member);
    frontend.toggleGroup(key);
    try std.testing.expectEqual(range, window.stepsAt(key).collapsed);
    try std.testing.expectEqual(513, window.high.?.position);
}

test "SessionFrontend feed width changes never fetch hidden detail for closed ranges" {
    const fixture = try FeedFixture.create();
    defer fixture.destroy();
    const held = fixture.held;
    const range: feed_window.StepRange = .{ .first = .{ .position = 1, .ordinal = 0 }, .last = .{ .position = 1025, .ordinal = 0 }, .count = 1025, .first_at = 10, .last_at = 15 };
    try fixture.page(.opening, &.{.{ .key = 1, .text = "\n", .steps = .{ .collapsed = range } }}, true, true);
    const window = &held.screen.feed;
    try std.testing.expectEqual(1, window.count);
    for ([_]viewport.Method{ .unicode, .wcwidth }) |method| try std.testing.expect(window.nextRowRefresh(method, true) == null);
    try fixture.page(.scan, &.{.{ .key = 1026, .text = "New answer\n" }}, false, true);
    const changed: viewport.Method = if (held.screen.vx.caps.unicode == .unicode) .wcwidth else .unicode;
    try std.testing.expectEqual(1026, window.nextRowRefresh(changed, true).?.key.position);
}

test "SessionFrontend feed updates the open tail during a detached scan without moving the viewport" {
    const fixture = try FeedFixture.create();
    defer fixture.destroy();
    const held = fixture.held;
    try fixture.beginScroll();
    defer held.root.endSwitch();
    const window = &held.screen.feed;
    const range: feed_window.StepRange = .{ .first = .{ .position = 1, .ordinal = 0 }, .last = .{ .position = 501, .ordinal = 0 }, .first_at = 10, .last_at = 900, .count = 501 };
    try fixture.page(.opening, &.{.{ .key = 1, .text = "\n", .steps = .{ .collapsed = range } }}, true, true);
    const first = feed_window.Key.from(range.first);
    try std.testing.expectEqual(2, window.showMembers(range, &.{
        .{ .key = first, .text = .{ .bytes = "Read files\n" }, .joins_group = true, .steps = .{ .member = range } },
        .{ .key = .{ .position = 2 }, .text = .{ .bytes = "List files\n" }, .joins_group = true, .steps = .{ .member = range } },
    }).?);
    held.screen.anchor.apply(.{ .pin = .{ .key = first } });
    const pin = held.screen.anchor.anchor;
    const added: feed_window.StepRange = .{ .first = .{ .position = 502, .ordinal = 0 }, .last = .{ .position = 506, .ordinal = 0 }, .first_at = 910, .last_at = 1000, .count = 5 };
    try fixture.page(.scan, &.{
        .{ .key = 502, .text = "\n", .steps = .{ .collapsed = added } },
        .{ .key = 507, .text = "Latest answer\n" },
    }, false, true);
    try std.testing.expectEqual(506, window.stepsAt(first).member.count);
    try std.testing.expectEqual(1000, window.moreMembers(false).?.last_at);
    try fixture.page(.scan, &.{.{ .key = 508, .text = "Unrelated call\n", .steps = .single }}, false, true);
    try std.testing.expectEqual(506, window.moreMembers(false).?.count);
    try std.testing.expectEqual(2, window.count);
    try std.testing.expectEqual(2, window.high.?.position);
    try std.testing.expectEqual(pin, held.screen.anchor.anchor);
}

test "SessionFrontend Page Up reaches both sides of folded runs under entry and byte pressure" {
    const wide = @as([940]u8, @splat('x')) ++ "\n";
    for ([_]struct { last: usize, tool: []const u8, one_run: bool = false }{
        .{ .last = 101, .tool = "tool\n" },
        .{ .last = 102, .tool = "tool\n" },
        .{ .last = feed_window.entry_capacity + 160, .tool = "tool\n", .one_run = true },
        .{ .last = feed_window.byte_capacity / wide.len + 160, .tool = wide, .one_run = true },
    }) |case| {
        const fixture = try FeedFixture.create();
        defer fixture.destroy();
        const held = fixture.held;
        try fixture.beginScroll();
        defer held.root.endSwitch();
        var rows: [feed_window.entry_capacity + 162]FeedFixture.Row = undefined;
        rows[0] = .{ .key = 1, .text = "Earlier answer\n" };
        var n: usize = 1;
        for ([_]usize{ 85, 130, 154, 16, 9, 10, case.last }, folded_messages) |count, text| {
            if (case.one_run and text.len != 0) continue;
            for (0..count) |_| {
                rows[n] = .{ .key = n + 1, .text = case.tool, .joins_group = true };
                n += 1;
            }
            if (text.len != 0) {
                rows[n] = .{ .key = n + 1, .text = text };
                n += 1;
            }
        }
        if (case.one_run) {
            rows[n] = .{ .key = n + 1, .text = "Latest answer\n" };
            n += 1;
        }
        try fixture.page(.opening, rows[n - 16 .. n], false, true);
        try scrollToAnswer(fixture, rows[0..n], .above);
        if (case.one_run) {
            try scrollToAnswer(fixture, rows[0..n], .below);
            try scrollToAnswer(fixture, rows[0..n], .above);
        }
    }
}

fn scrollToAnswer(fixture: FeedFixture, rows: []const FeedFixture.Row, side: feed_window.Feed.Side) !void {
    const held = fixture.held;
    const answer = if (side == .above) "Earlier answer" else "Latest answer";
    var presses: usize = 0;
    for (0..320) |_| {
        const shown = try held.shownThroughRoot();
        if (std.mem.indexOf(u8, shown, answer) != null) return;
        const low: usize = @intCast(held.screen.feed.low.?.position - 1);
        const high: usize = @intCast(held.screen.feed.high.?.position);
        const read = idleRead(&held.self);
        if (read == .fill_above and low != 0) {
            try fixture.page(.fill_above, rows[low -| 16..low], low <= 16, false);
        } else if (read == .fill_below and high < rows.len) {
            try fixture.page(.fill_below, rows[high..@min(high + 16, rows.len)], false, high + 16 >= rows.len);
        } else {
            if (presses == 5) return error.UnreachableAnswer;
            try held.keys(if (side == .above) "\x1b[5~" else "\x1b[6~");
            presses += 1;
        }
    }
    return error.NoProgress;
}

test "SessionFrontend feed keeps following when full rows leave no room inside the margins" {
    const fixture = try FeedFixture.create();
    defer fixture.destroy();
    const held = fixture.held;
    const window = &held.screen.feed;
    const dense = try std.testing.allocator.alloc(u8, 3 * 30_000);
    defer std.testing.allocator.free(dense);
    for (dense, 0..) |*byte, index| byte.* = if (index % 100 == 99) '\n' else "abc"[index / 30_000];
    try fixture.page(.opening, &.{ .{ .key = 10, .text = dense[0..30_000] }, .{ .key = 11, .text = "between\n" }, .{ .key = 12, .text = dense[30_000..60_000] } }, true, true);
    try std.testing.expectEqual(@as(usize, 3), window.count);
    held.size.height = 1000;
    _ = try held.shown();
    try fixture.page(.scan, &.{.{ .key = 13, .text = dense[60_000..] }}, false, true);
    try std.testing.expect(held.screen.anchor.following() and window.at_end and !window.at_start);
    try std.testing.expectEqual(@as(u64, 11), window.entries[0].key.position);
    try std.testing.expectEqual(@as(u64, 13), window.entries[window.count - 1].key.position);
    try std.testing.expectEqual(@as(?feed_reads.Read, .fill_above), idleRead(&held.self));
    try fixture.page(.fill_above, &.{.{ .key = 10, .text = dense[0..30_000] }}, true, false);
    try std.testing.expectEqual(@as(u64, 11), window.entries[0].key.position);
    try std.testing.expectEqual(@as(?feed_reads.Read, null), idleRead(&held.self));
    try held.self.scroll(false, 1);
    try std.testing.expectEqual(@as(?feed_reads.Read, .fill_above), idleRead(&held.self));
}

fn idleRead(self: *Self) ?feed_reads.Read {
    var state = self.feedState();
    state.now_ns = 0;
    state.scan_due_ns = 1;
    return FeedPolicy.nextRead(state, .allow_margin);
}

fn freshQueueScroll() !void {
    for ([_]u16{ 46, 140 }) |width| {
        const fixture = try FeedFixture.create();
        defer fixture.destroy();
        const held = fixture.held;
        held.size = .{ .width = width, .height = 30 };
        try fixture.page(.opening, &.{
            .{ .key = 1, .text = "fresh start\n" },
            .{ .key = 2, .text = "renderer answer fresh start\n" },
        }, true, true);
        for (0..3) |_| {
            try held.keys("\x1b[5~");
            const shown = try held.shown();
            try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, shown, "fresh start"));
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, shown, "renderer answer fresh start"));
            try std.testing.expect(std.mem.indexOf(u8, shown, "fresh start").? < std.mem.indexOf(u8, shown, "renderer answer").?);
            try std.testing.expect(std.mem.indexOf(u8, shown, "Start of conversation") == null);
            try std.testing.expect(std.mem.indexOf(u8, shown, "Earlier messages unavailable") == null);
        }
    }
    const empty = try FeedFixture.create();
    defer empty.destroy();
    try empty.page(.opening, &.{}, true, true);
    const opened = try empty.held.shown();
    for ([_][]const u8{ "\x1b[1;2A", "\x1b[5~" }) |key| {
        try empty.held.keys(key);
        try empty.held.keys("x");
        const typed = try empty.held.shown();
        try std.testing.expectEqualStrings("x", empty.held.self.input.composition().bytes);
        try std.testing.expect(std.mem.indexOf(u8, typed, "↓") == null);
        try std.testing.expect(std.mem.indexOf(u8, typed, "Start of conversation") == null);
        try empty.held.keys("\x15");
        try std.testing.expectEqualStrings(opened, try empty.held.shown());
    }
}

test "SessionFrontend feed opens full bottom aligned and page round trip is an identical frame" {
    const fixture = try FeedFixture.create();
    defer fixture.destroy();
    try fixture.longPage(.opening, 100);
    const held = fixture.held;
    const initial = try held.shown();
    errdefer std.debug.print("initial feed frame:\n{s}\nfinal feed frame:\n{s}\n", .{ initial, held.shown() catch "unavailable" });
    try std.testing.expectEqual(@as(u32, 0), held.screen.anchor.visible(held.screen.feed.layoutEntries(held.screen.textLayout()), held.screen.height, held.screen.feed.edges()).pad);
    try std.testing.expect(std.mem.indexOf(u8, firstRows(initial, 2), "entry ") != null);
    try std.testing.expect(std.mem.indexOf(u8, initial, "entry 115 line 7") != null);
    for (0..3) |_| try held.keys("\x1b[5~");
    try std.testing.expect(!held.screen.anchor.following());
    for (0..3) |_| try held.keys("\x1b[6~");
    try std.testing.expect(held.screen.anchor.following());
    try std.testing.expectEqualStrings(initial, try held.shown());

    try held.keys("keep");
    const live = try held.shown();
    const feed_height = held.screen.height;
    for ([_]struct { up: []const u8, back: []const u8 }{
        .{ .up = "\x1b[5~", .back = "\x1b" },
    }) |keys| {
        try held.keys(keys.up);
        const scrolled = try held.shown();
        try std.testing.expect(!held.screen.anchor.following());
        try std.testing.expectEqualStrings("keep", held.self.input.composition().bytes);
        try std.testing.expect(std.mem.indexOf(u8, scrolled, "↓") != null);
        try std.testing.expect(std.mem.indexOf(u8, scrolled, "Browsing") == null);
        try std.testing.expectEqualStrings("", held.self.chrome.status.bar.left.words);
        try std.testing.expect(held.self.chrome.status.bar.notice == null);
        try std.testing.expect(std.mem.indexOf(u8, scrolled, "entry 115 line 7") == null);
        try std.testing.expectEqual(feed_height, held.screen.height);
        var before = std.mem.splitScalar(u8, firstRows(live, feed_height), '\n');
        var before_row: usize = 0;
        var matched: usize = 0;
        while (before.next()) |line| : (before_row += 1) {
            if (std.mem.indexOf(u8, line, "entry ") == null) continue;
            var after = std.mem.splitScalar(u8, firstRows(scrolled, feed_height), '\n');
            var after_row: usize = 0;
            while (after.next()) |candidate| : (after_row += 1) {
                if (!std.mem.eql(u8, line, candidate)) continue;
                try std.testing.expectEqual(before_row + feed_height / 2, after_row);
                matched += 1;
            }
        }
        try std.testing.expect(matched > 0);
        try held.keys("\x1b[F");
        const end_key = try held.shown();
        try std.testing.expect(!held.screen.anchor.following());
        try std.testing.expectEqualStrings(firstRows(scrolled, feed_height), firstRows(end_key, feed_height));
        try std.testing.expectEqualStrings("keep", held.self.input.composition().bytes);
        try held.keys(keys.back);
        try std.testing.expect(held.screen.anchor.following());
        try std.testing.expectEqualStrings(live, try held.shown());
    }
}

fn heldScrollArrivals() !void {
    const fixture = try FeedFixture.create();
    defer fixture.destroy();
    const held = fixture.held;
    try fixture.longPage(.opening, 100);
    _ = try held.draw();
    try held.self.scroll(false, 1000);
    try std.testing.expect(held.screen.anchor.banked_rows < 0);
    const before_key = held.screen.anchor.anchor.at.key;
    try fixture.longPage(.fill_above, 84);
    try std.testing.expect(held.screen.anchor.anchor == .at);
    try std.testing.expect(held.screen.anchor.anchor.at.key.order(before_key) == .lt);
    const held_anchor = held.screen.anchor.anchor;
    const held_frame = try held.shown();
    try fixture.longPage(.fill_above, 68);
    try std.testing.expectEqualDeep(held_anchor, held.screen.anchor.anchor);
    try std.testing.expectEqualStrings(held_frame, try held.shown());
    const before = try held.shown();
    const anchor = held.screen.anchor.anchor;
    const feed_height = held.screen.height;
    try fixture.page(.scan, &.{ .{ .key = 116, .text = "new settled row\n" }, .{ .key = 117, .text = "another settled row\n" } }, false, true);
    try std.testing.expectEqualDeep(anchor, held.screen.anchor.anchor);
    try std.testing.expectEqual(@as(usize, 2), held.self.chat.unseen.rows());
    const after = try held.shown();
    try std.testing.expectEqual(feed_height, held.screen.height);
    try std.testing.expectEqualStrings(firstRows(before, feed_height), firstRows(after, feed_height));
    try std.testing.expect(std.mem.indexOf(u8, after, "↓ 2 new") != null);
    try std.testing.expect(std.mem.indexOf(u8, firstRows(after, feed_height), "new settled row") == null);
    try std.testing.expectEqualStrings("", held.self.input.composition().bytes);
}

test "a sparse tail refuses obsolete opening snapshots before queue or cursor adoption" {
    for ([_]bool{ false, true }) |scroll_away| {
        const fixture = try FeedFixture.create();
        defer fixture.destroy();
        const held = fixture.held;
        const self = &held.self;
        try fixture.longPage(.opening, 100);
        _ = try held.draw();
        held.screen.feed.trim(0, 4);
        try self.jumpToEnd();
        const job = self.freeze(self.activityRead());
        try std.testing.expectEqual(feed_reads.Read.opening, job.request.read.purpose().pageRead().?);
        job.result.page = job.request.read.activity.scan.page;
        job.result.low = .{ .position = 316 };
        job.result.high = .{ .position = 331 };
        job.result.at_end = true;
        job.result.cursor = .{ .position = 331 };
        job.result.queue_cutoff = 331;
        try self.launchWith(job, RowWorkers.ok);
        if (scroll_away) try self.scroll(false, 1);
        self.refreshAcceptedMessage();
        self.chat.queue.update(.{ .landed = .{ .cutoff = 350, .queued = .{ .count = 1, .oldest_position = 350, .newest_admission = 42, .newest_position = 350 }, .line = null } });
        const prior = self.chat.pace.cycle;
        try self.settleReader();
        try std.testing.expectEqual(350, self.chat.queue.through);
        try std.testing.expectEqual(42, self.chat.queue.facts().?.newest);
        try std.testing.expectEqualDeep(prior, self.chat.pace.cycle);
        try std.testing.expectEqual(.waiting, self.chat.opening.presentation());
        try std.testing.expectEqual(feed_reads.Read.opening, (try self.nextRead(.defer_margin)).?.feed.read);
        try std.testing.expect(std.mem.indexOf(u8, try held.shownThroughRoot(), "entry ") != null);
    }
}

test "a sparse tail failure on cold start remains unavailable until a successful retry" {
    for ([_]bool{ false, true }) |historical| {
        const fixture = try FeedFixture.create();
        defer fixture.destroy();
        const held = fixture.held;
        const self = &held.self;
        try fixture.page(.opening, &.{.{ .key = 316, .text = "" }}, false, true);
        self.chat.pace.next_ns = std.math.maxInt(i96);
        const next = (try self.nextRead(.defer_margin)).?.feed;
        try std.testing.expectEqual(feed_reads.Read.fill_above, next.read);
        try self.scroll(false, 1);
        try std.testing.expect(self.chat.opening.current(next.read, next.page.?));
        const job = self.freeze(self.scheduledRead(next.read, next.page));
        try self.launchWith(job, RowWorkers.fail);
        try self.settleReader();
        try std.testing.expectEqual(.unavailable, self.chat.opening.presentation());
        self.notice.update(.dismiss);
        const failed = try held.shownThroughRoot();
        try std.testing.expect(std.mem.indexOf(u8, failed, "Messages unavailable") != null);
        try std.testing.expect(std.mem.indexOf(u8, failed, "cotton") == null);
        if (historical) {
            self.revealActivity(.{ .position = 9, .ordinal = 2 });
            try std.testing.expect(try self.nextRead(.defer_margin) == null);
            try std.testing.expect(self.chat.asks.reveal == .queued);
            self.retryOpening();
        } else try self.scroll(false, 1);
        try std.testing.expectEqual(.waiting, self.chat.opening.presentation());
        try std.testing.expect(!self.chat.opening.current(next.read, next.page.?));
        try fixture.longPage(.fill_above, 300);
        try std.testing.expectEqual(.ready, self.chat.opening.presentation());
        try std.testing.expect(std.mem.indexOf(u8, try held.shownThroughRoot(), "entry 315 line 7") != null);
        if (historical) try std.testing.expectEqualDeep(feed_window.Key{ .position = 9, .ordinal = 2 }, (try self.nextRead(.defer_margin)).?.reveal);
    }
}

test "a sparse tail keeps the old viewport until the first visible page, failure, or cancellation" {
    const Ending = enum { visible, hidden, cancelled, superseded, failed, empty };
    for (std.enums.values(Ending)) |ending| {
        errdefer std.debug.print("ending={s}\n", .{@tagName(ending)});
        const fixture = try FeedFixture.create();
        defer fixture.destroy();
        const held = fixture.held;
        const self = &held.self;
        try fixture.longPage(.opening, 100);
        _ = try held.draw();
        try self.scroll(false, 80);
        held.screen.feed.trim(0, 4);
        const old = firstRows(try held.shownThroughRoot(), held.screen.height);
        try std.testing.expect(std.mem.indexOf(u8, old, "entry ") != null);
        try self.jumpToEnd();
        if (ending == .visible) {
            try fixture.longPage(.opening, 300);
            try std.testing.expect(std.mem.indexOf(u8, try held.shownThroughRoot(), "entry 315 line 7") != null);
            continue;
        }
        var rows: [16]FeedFixture.Row = undefined;
        for (&rows, 0..) |*row, i| row.* = .{ .key = 332 + i, .text = "" };
        try fixture.page(.opening, &rows, false, true);
        for ([_]u64{ 332, 316 }) |edge| {
            try std.testing.expect(self.chat.status().opening_owed);
            try std.testing.expectEqualStrings(old, firstRows(try held.shownThroughRoot(), held.screen.height));
            const next = (try self.nextRead(.defer_margin)).?.feed;
            try std.testing.expectEqual(feed_reads.Read.fill_above, next.read);
            try std.testing.expectEqual(edge, next.page.?.from.?.position);
            if (edge == 332) {
                for (&rows, 0..) |*row, i| row.* = .{ .key = 316 + i, .text = "" };
                try fixture.page(.fill_above, &rows, false, false);
            }
        }
        switch (ending) {
            .visible => unreachable,
            .hidden => {
                try self.jumpToEnd();
                try fixture.longPage(.fill_above, 300);
                try std.testing.expect(std.mem.indexOf(u8, try held.shownThroughRoot(), "entry 315 line 7") != null);
                try std.testing.expectEqual(347, held.screen.feed.high.?.position);
                try std.testing.expect(held.screen.feed.at_end);
                try std.testing.expectEqual(347, self.chat.queue.through);
            },
            .empty => {
                try fixture.page(.fill_above, &.{}, true, false);
                try std.testing.expect(held.screen.feed.at_start and held.screen.feed.at_end);
                try std.testing.expectEqual(0, held.screen.feed.count);
            },
            .cancelled, .superseded, .failed => {
                const next = (try self.nextRead(.allow_margin)).?.feed;
                const job = self.freeze(self.scheduledRead(next.read, next.page));
                job.result.page = next.page;
                if (ending == .cancelled) try self.scroll(false, 1);
                if (ending == .superseded) self.refreshAcceptedMessage();
                job.result.at_start = true;
                try self.launchWith(job, if (ending == .failed) RowWorkers.fail else RowWorkers.ok);
                try self.settleReader();
                try std.testing.expect(std.mem.indexOf(u8, try held.shownThroughRoot(), "entry ") != null);
                if (ending == .failed) try std.testing.expect(std.mem.indexOf(u8, try held.shownThroughRoot(), "Messages unavailable") != null);
            },
        }
        try std.testing.expectEqual(ending == .superseded, self.chat.status().opening_owed);
    }
}

test "SessionFrontend feed jump after high eviction keeps old rows until the opening lands" {
    const fixture = try FeedFixture.create();
    defer fixture.destroy();
    const held = fixture.held;
    try fixture.longPage(.opening, 100);
    _ = try held.draw();
    try held.self.scroll(false, 80);
    held.screen.feed.trim(0, 4);
    const old = try held.shown();
    const anchor = held.screen.anchor.anchor;
    try held.self.jumpToEnd();
    try std.testing.expect(held.self.chat.status().opening_owed);
    try std.testing.expectEqualDeep(anchor, held.screen.anchor.anchor);
    try std.testing.expectEqual(feed_reads.Read.opening, FeedPolicy.nextRead(held.self.feedState(), .allow_margin).?);
    const opening = try held.shown();
    try std.testing.expectEqualStrings(firstRows(old, held.screen.height), firstRows(opening, held.screen.height));
    try fixture.longPage(.opening, 300);
    try std.testing.expect(held.screen.anchor.following());
    try std.testing.expect(std.mem.indexOf(u8, try held.shown(), "entry 315 line 7") != null);
}

test "SessionFrontend keeps an opened message across an edge fill" {
    const fixture = try FeedFixture.create();
    defer fixture.destroy();
    const held = fixture.held;
    const target: View.Collapsed = .{ .position = 40, .ordinal = 0, .content = .{ .text = .{ .length = 2000, .digest = @splat(7) } } };
    const summary = "preview\n" ++ View.Mark.summary ++ "┄ 9 more lines" ++ View.Mark.reset ++ "\n";
    try fixture.page(.opening, &.{ .{ .key = 40, .text = summary, .target = target }, .{ .key = 50, .text = "settled\n" } }, true, true);
    _ = try held.draw();
    held.self.openCollapsed(target);
    try std.testing.expectEqualDeep(reads.Target{ .tool = .{ .key = .{ .position = 40 }, .open = true } }, held.self.chat.asks.queued.ready.target);
    try held.screen.feed.tools.set(.{ .position = 40 }, .{ .open = true });
    held.screen.feed.trim(1, 0);
    held.screen.anchor.anchor = .{ .at = .{ .key = .{ .position = 50 } } };
    try fixture.page(.fill_above, &.{.{ .key = 40, .text = summary, .target = target }}, true, false);
    held.screen.anchor.follow();
    _ = try held.draw();
    try std.testing.expect(held.screen.feed.tools.isOpen(.{ .position = 40 }));
}

test "SessionFrontend forward activity pages keep completed step summaries on screen" {
    const fixture = try FeedFixture.create();
    defer fixture.destroy();
    const held = fixture.held;
    const key: [36]u8 = @splat('K');
    const ticket = held.self.input.submitText("queued original");
    try held.self.submission.acceptTestMessage(ticket, key, .{});
    defer _ = held.self.submission.send(.dispose) catch unreachable;
    var line: queued_line.Line = .{};
    try line.set("queued original");
    try fixture.pageWithQueue(.opening, &.{
        .{ .key = 10, .text = "Before the tools\n" },
        .{ .key = 20, .text = "", .admission = true, .message_key = key },
        .{ .key = 30, .text = "First completed tool\n", .joins_group = true },
        .{ .key = 40, .text = "Second completed tool\n", .joins_group = true },
    }, true, true, .{ .queued = .{ .count = 1, .oldest_position = 20, .newest_admission = 7, .newest_position = 20 }, .shown = .{ .admission = 7, .line = line } });
    try std.testing.expect(std.mem.indexOf(u8, try held.shown(), "2 steps") != null);
    const first_edge = held.self.chat.pace.cycle.cursor;
    try std.testing.expectEqualDeep(first_edge, FeedPolicy.request(.scan, held.self.feedState()).?.from);
    try fixture.page(.scan, &.{.{ .key = 50, .text = "Third completed tool\n", .joins_group = true }}, false, false);
    try std.testing.expect(std.mem.indexOf(u8, try held.shown(), "3 steps") != null);
    try std.testing.expect(held.screen.feed.indexOf(.{ .position = 30 }) != null);
    try std.testing.expect(held.screen.feed.indexOf(.{ .position = 40 }) != null);
    const second_edge = held.self.chat.pace.cycle.cursor;
    try std.testing.expectEqualDeep(second_edge, FeedPolicy.request(.scan, held.self.feedState()).?.from);
    try std.testing.expect(second_edge.?.order(first_edge.?) == .gt);
    try fixture.page(.scan, &.{.{ .key = 60, .text = "Assistant answer\n" }}, false, true);
    try std.testing.expect(std.mem.indexOf(u8, try held.shown(), "3 steps") != null);
    try std.testing.expect(held.screen.feed.indexOf(.{ .position = 30 }) != null);
    try std.testing.expect(held.screen.feed.indexOf(.{ .position = 40 }) != null);
}

test "SessionFrontend feed resize inside a long answer preserves the same logical line on top" {
    const fixture = try FeedFixture.create();
    defer fixture.destroy();
    const held = fixture.held;
    var words: [8000]u8 = undefined;
    var out = std.Io.Writer.fixed(&words);
    for (0..50) |line| try out.print("logical {d:0>2} answer words that wrap on a narrow terminal but keep their identity\n", .{line});
    try fixture.page(.opening, &.{.{ .key = 10, .text = out.buffered() }}, true, true);
    held.screen.anchor.anchor = .{ .at = .{ .key = .{ .position = 10 }, .line = 12 } };
    try std.testing.expect(std.mem.indexOf(u8, firstRows(try held.shown(), 1), "logical 12") != null);
    const anchor = held.screen.anchor.anchor;
    held.size = .{ .width = 46, .height = 30 };
    try std.testing.expect(std.mem.indexOf(u8, firstRows(try held.shown(), 1), "logical 12") != null);
    try std.testing.expectEqualDeep(anchor, held.screen.anchor.anchor);
}

test "SUI-160 SessionFrontend selection holds edge fills from press through drag until release" {
    const fixture = try FeedFixture.create();
    defer fixture.destroy();
    const held = fixture.held;
    var words: [2048]u8 = undefined;
    var out = std.Io.Writer.fixed(&words);
    for (0..60) |line| try out.print("selection line {d:0>2}\n", .{line});
    try fixture.page(.opening, &.{.{ .key = 100, .text = out.buffered() }}, true, false);
    _ = try held.draw();
    held.self.chat.pace.next_ns = std.math.maxInt(i96);
    try std.testing.expectEqualDeep(feed_window.Feed.Need{ .margin = .below }, held.self.feedState().need);
    try std.testing.expectEqual(feed_reads.Read.fill_below, FeedPolicy.nextRead(held.self.feedState(), .allow_margin).?);
    var ctx = held.context();
    for ([_]vaxis.Mouse{
        .{ .col = 0, .row = 1, .button = .left, .mods = .{}, .type = .press },
        .{ .col = 4, .row = 2, .button = .left, .mods = .{}, .type = .drag },
        .{ .col = 4, .row = 2, .button = .left, .mods = .{}, .type = .release },
    }) |mouse| {
        try held.self.app_content.widget().handleEvent(&ctx, .{ .mouse = mouse });
        try std.testing.expectEqual(mouse.type == .drag, held.self.app_content.dragging());
        try std.testing.expectEqual(mouse.type != .release, held.self.app_content.selectionHeld());
        try std.testing.expectEqual(if (mouse.type == .release) @as(?feed_reads.Read, .fill_below) else null, FeedPolicy.nextRead(held.self.feedState(), .allow_margin));
    }
}

const FakeHost = struct {
    fn respond(listener: *std.Io.net.Server, route: []const u8, kind: []const u8, extra: []const u8, body: []const u8) !void {
        var fds = [_]std.posix.pollfd{.{ .fd = listener.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        if (try std.posix.poll(&fds, 2000) == 0) return error.TestUnexpectedResult;
        const peer = try listener.accept(std.testing.io);
        defer peer.close(std.testing.io);
        var request: [4096]u8 = undefined;
        var used: usize = 0;
        while (true) {
            const count = try std.posix.read(peer.socket.handle, request[used..]);
            if (count == 0) return error.UnexpectedEof;
            used += count;
            if (std.mem.indexOf(u8, request[0..used], "\r\n\r\n")) |end| {
                const start = std.mem.indexOf(u8, request[0..end], "Content-Length: ").? + "Content-Length: ".len;
                const finish = std.mem.indexOf(u8, request[start..end], "\r\n").? + start;
                if (used == end + 4 + try std.fmt.parseInt(usize, request[start..finish], 10)) break;
            }
        }
        var prefix: [96]u8 = undefined;
        try std.testing.expectStringStartsWith(request[0..used], try std.fmt.bufPrint(&prefix, "POST {s} HTTP/1.1\r\n", .{route}));
        var header: [512]u8 = undefined;
        var writer = peer.writer(std.testing.io, &.{});
        try writer.interface.writeAll(try std.fmt.bufPrint(&header, "HTTP/1.1 200 OK\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\nX-Rui-Wire-Version: " ++ protocol.wire_version ++ "\r\n{s}\r\n", .{ kind, body.len, extra }));
        try writer.interface.writeAll(body);
    }
    fn completed(frontend: *Self) !bool {
        return frontend.reader.completed();
    }
};

test "Session reader wake requests the next history page while draw is gated" {
    const io = std.testing.io;
    var wake: std.Io.Event = .unset;
    const Wake = struct {
        fn notify(raw: *anyopaque, worker_io: std.Io) void {
            const event: *std.Io.Event = @ptrCast(@alignCast(raw));
            event.set(worker_io);
        }
    };
    const fixture = try FeedFixture.createWithDrafts("k7m2qx", null);
    defer fixture.destroy();
    const held = fixture.held;
    const self = &held.self;

    const pieces = try held.tmp.dir.createFile(io, "pieces", .{ .read = true });
    defer pieces.close(io);
    self.files.pieces = pieces;
    var tmp = try @import("socket_fixture.zig").Directory.init();
    defer tmp.cleanup();
    self.store = tmp.root[0..tmp.root_len];
    var lease = try @import("platform.zig").StoreLease.acquire(io, self.store);
    defer lease.release();
    try lease.prepareForServing(false);
    var endpoint = try host_endpoint.claim(io, try .init(std.fs.path.dirname(lease.paths.socket.slice()).?));
    defer endpoint.retire() catch @panic("unable to retire fixture endpoint");
    var listener = try endpoint.listen(.{});
    defer listener.deinit(io);

    try fixture.longPage(.opening, 100);
    _ = try held.draw();
    try self.scroll(false, 200);
    self.chat.pace.next_ns = std.math.maxInt(i96);
    try std.testing.expectEqual(@as(?feed_reads.Read, .fill_above), FeedPolicy.nextRead(self.feedState(), .defer_margin));
    self.reader.on_complete = .{ .context = &wake, .notify = Wake.notify };
    var ctx = held.context();
    try held.deliver(&ctx, .tick);

    const page_items = @import("activity_read.zig").ActivityPage.items;
    for ([_]u64{ 99, 99 - page_items }, [_][]const u8{ "Earlier answer", "Oldest answer" }) |position, text| {
        const more = position == 99;
        var facts: protocol.ActivityFacts = .{ .end = 115, .direction = .backward, .more = more, .count = if (more) page_items else 1, .work = .{ .revision = 1 } };
        facts.work.work.state = .{ .idle = .{ .since = 1 } };
        try facts.work.workspace.set("/");
        facts.items[0] = .{ .position = position, .at = 1, .value = .{ .assistant = .{ .content = .{ .value = .{ .text = .{ .length = text.len, .digest = protocol.contentDigest(text) } } }, .final = true } } };
        for (facts.items[1..facts.count], 1..) |*item, index| {
            item.* = .{ .position = position - index, .at = 1, .value = .{ .session_changed = .{ .revision = position - index, .field = .label } } };
        }
        var page_buffer: [4096]u8 = undefined;
        var page = std.Io.Writer.fixed(&page_buffer);
        try activity_reply.writePage(&page, &facts);
        try FakeHost.respond(&listener, "/v1/activity-page", "application/json", "", page.buffered());
        var extra_buffer: [128]u8 = undefined;
        const extra = try std.fmt.bufPrint(&extra_buffer, "X-Rui-Content-Bytes: {d}\r\nX-Rui-Next-Offset: {d}\r\n", .{ text.len, text.len });
        try FakeHost.respond(&listener, "/v1/activity-content", "application/octet-stream", extra, text);
        try wake.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } });
        wake.reset();
        ctx = held.context();
        ctx.redraw = false;
        try self.readerWake(&ctx);
        try std.testing.expect(ctx.redraw);
        try std.testing.expectEqual(@as(usize, 0), ctx.cmds.items.len);
        try std.testing.expectEqual(position - (facts.count - 1), held.screen.feed.low.?.position);
        try std.testing.expectEqual(more, self.reader.thread != null);
        ctx.redraw = false;
        try self.readerWake(&ctx);
        try std.testing.expect(!ctx.redraw);
    }
    try std.testing.expect(held.screen.feed.at_start);
    try std.testing.expect(self.reader.thread == null);
}

test "row expansion requests the open message's Mermaid source on each new insertion" {
    const diagram = @import("diagram_feed.zig");
    const Renderer = struct {
        requests: []const diagram.Request = &.{},

        fn frame(raw: *anyopaque, _: *diagram.Diagrams, demand: *const diagram.Demand, _: ?diagram.Viewing, _: Caps) diagram.Diagrams.Submission {
            const renderer: *@This() = @ptrCast(@alignCast(raw));
            renderer.requests = demand.requests();
            return .{};
        }
        fn start(_: *anyopaque, _: diagram.Diagrams.Ticket, _: diagram.Request) void {
            unreachable;
        }
        fn cancel(_: *anyopaque, _: diagram.Diagrams.Ticket) void {
            unreachable;
        }
    };
    const fixture = try FeedFixture.create();
    defer fixture.destroy();
    const held = fixture.held;
    const self = &held.self;
    held.caps.images = true;
    var renderer: Renderer = .{};
    var previews: diagram.Diagrams = .{
        .context = &renderer,
        .frame = Renderer.frame,
        .start = Renderer.start,
        .cancel = Renderer.cancel,
        .profile = .{ .renderer = "test", .backend = "test", .options = "", .fonts = "", .metrics = "" },
    };
    self.app_hooks.diagrams = &previews;
    self.app_hooks.thumbnails = fakeThumbnails;
    const heading = tool_fold.heading_marker ++ "Received message\n";
    const code = "flowchart LR\nLoad --> Save\n";
    try fixture.page(.opening, &.{.{ .key = 1, .text = heading }}, true, true);
    _ = try drawPictured(held);
    try held.keys("\x1b[Z");
    for (std.enums.values(enum { superseded, open, close, reopen })) |step| {
        try held.keys("\r");
        const request = (try self.nextRead(.allow_margin)).?.open.target;
        const job = self.freeze(.{ .tool = request });
        const text: []const u8 = if (request.tool.open) heading ++ code else heading;
        try fixture.file.writePositionalAll(std.testing.io, text, 0);
        job.result.row_count = 1;
        job.result.rows[0] = .{ .key = request.tool.key, .offset = 0, .length = text.len, .tight = true };
        if (request.tool.open) job.env.diagrams.?.add(request.tool.key, 1, code);
        try startReader(held, RowWorkers.ok);
        if (step == .superseded) self.dropOpenRequest();
        try self.settleReader();
        _ = previews.beginRead();
        _ = try drawPictured(held);
        if (step == .open or step == .reopen) {
            try std.testing.expectEqual(1, renderer.requests.len);
            try std.testing.expectEqualStrings(code, renderer.requests[0].source);
        } else try std.testing.expectEqual(0, renderer.requests.len);
    }
}

test "row expansion holds the reading place only when a multi-piece replacement lands" {
    const history = "earlier\n" ++ @as([30]u8, @splat('\n'));
    const first = "expanded\n";
    const text = first ++ @as([feed_window.row_capacity - first.len - 1]u8, @splat('x')) ++ "\n";
    for (std.enums.values(enum { installed, absent, allocation, full })) |outcome| {
        const fixture = try FeedFixture.create();
        defer fixture.destroy();
        const held = fixture.held;
        const self = &held.self;
        const filler = @as([feed_window.row_capacity - 1]u8, @splat('x')) ++ "\n";
        const margin = @as([1200]u8, @splat('x')) ++ "\nrecent\n";
        try fixture.page(.opening, &.{
            .{ .key = 1, .text = if (outcome == .full) filler else history },
            .{ .key = 2, .text = if (outcome == .full) margin else "recent\n" },
            .{ .key = 3, .text = "collapsed\n" },
        }, true, true);
        _ = try held.draw();
        const key: feed_window.Key = .{ .position = if (outcome == .absent) 4 else 3 };
        try fixture.file.writePositionalAll(std.testing.io, text, 0);
        const job = self.freeze(.{ .tool = .{ .tool = .{ .key = key, .open = true } } });
        job.result.row_count = 1;
        job.result.rows[0] = .{ .key = key, .length = text.len, .offset = 0, .tight = false, .pieces = 2 };
        if (outcome == .allocation) held.screen.feed.tools.allocator = std.testing.failing_allocator;
        try self.showTool(key, true, .{});
        const shown = try held.shown();
        if (outcome == .installed) {
            try std.testing.expect(std.mem.indexOf(u8, shown, "recent") != null);
            try std.testing.expect(std.mem.indexOf(u8, shown, "expanded") != null);
        } else {
            try std.testing.expect(std.mem.indexOf(u8, shown, "collapsed") != null);
            try fixture.page(.scan, &.{.{ .key = 5, .text = "new arrival\n" }}, false, true);
            try std.testing.expect(std.mem.indexOf(u8, try held.shown(), "new arrival") != null);
        }
    }
}

test "SessionFrontend steps fold: a group toggle starts no read and a step toggle queues its tool read" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    const group: feed_window.Key = .{ .position = 20 };
    const step: feed_window.Key = .{ .position = 40 };

    self.foldOpen(.{ .group = group });
    try std.testing.expect(self.screen.feed.groupOpen(group));
    try std.testing.expect(self.chat.asks.queued == .none);

    self.foldOpen(.{ .group = group });
    try std.testing.expect(!self.screen.feed.groupOpen(group));
    try std.testing.expect(self.chat.asks.queued == .none);

    self.foldOpen(.{ .step = step });
    try std.testing.expect(self.chat.asks.queued == .ready);
    const opened = self.chat.asks.queued.ready.target.tool;
    try std.testing.expect(opened.open);
    try std.testing.expectEqual(step, opened.key);
}

test "SUI-126 SessionFrontend tool row Enter opens saved output in place, closes it, and reloads it open" {
    const io = std.testing.io;
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    var tmp = try @import("socket_fixture.zig").Directory.init();
    defer tmp.cleanup();
    const root = tmp.root[0..tmp.root_len];
    var lease = try @import("platform.zig").StoreLease.acquire(io, root);
    defer lease.release();
    try lease.prepareForServing(false);
    var endpoint = try host_endpoint.claim(io, try .init(std.fs.path.dirname(lease.paths.socket.slice()).?));
    defer endpoint.retire() catch @panic("unable to retire fixture endpoint");
    var listener = try endpoint.listen(.{});
    defer listener.deinit(io);
    const scratch = try held.tmp.dir.createFile(io, "tool-source", .{ .read = true });
    defer scratch.close(io);
    const inspection = try held.tmp.dir.createFile(io, "inspection", .{ .read = true });
    defer inspection.close(io);
    const pieces = try held.tmp.dir.createFile(io, "pieces", .{ .read = true });
    defer pieces.close(io);
    self.files = .{ .scratch = scratch, .action = inspection, .inspection = inspection, .details = inspection, .actions = .{ inspection, inspection }, .parts = inspection, .pieces = pieces };
    self.store = root;
    self.session = "k7m2qx";
    self.line.read = .{ .revision = 1, .end = 2 };
    self.chat.update(.created);
    defer {
        self.reader.cancel();
        self.reader.join() catch |err| switch (err) {
            error.Cancelled => {},
            else => @panic(@errorName(err)),
        };
    }
    const saved = "Bash failed. Exit code: 7.\nREADME.md\nbad \x1b[2J\n";
    const answer = "Listed.";
    const description = try protocol.ToolLine.plain("List project files");
    var facts: protocol.ActivityFacts = .{ .end = 2, .aggregates = .{ .as_of = 2 }, .direction = .backward, .work = .{ .revision = 1, .work = .{ .state = .{ .idle = .{ .since = 1 } } } } };
    try facts.work.workspace.set("/");
    const tool: protocol.ActivityItem = .{ .position = 1, .ordinal = 1, .at = 1, .value = .{ .tool_result = .{ .content = .{ .value = .{ .text = .{ .length = saved.len, .digest = protocol.contentDigest(saved) } } }, .presentation = .{ .line = description, .code = .failed, .sign = .failed, .publication_position = 1 }, .call = 1, .input = .unavailable } } };
    facts.items[0] = .{ .position = 2, .ordinal = 0, .at = 1, .value = .{ .assistant = .{ .content = .{ .value = .{ .text = .{ .length = answer.len, .digest = protocol.contentDigest(answer) } } }, .final = true } } };
    facts.items[1] = tool;
    facts.count = 2;
    var opening_buffer: [4096]u8 = undefined;
    var opening = std.Io.Writer.fixed(&opening_buffer);
    try activity_reply.writePage(&opening, &facts);
    facts.direction = .forward;
    facts.aggregates = null;
    facts.items[0] = tool;
    facts.count = 1;
    var row_buffer: [4096]u8 = undefined;
    var row = std.Io.Writer.fixed(&row_buffer);
    try activity_reply.writePage(&row, &facts);
    var extras: [2][128]u8 = undefined;
    const saved_extra = try std.fmt.bufPrint(&extras[0], "X-Rui-Content-Bytes: {d}\r\nX-Rui-Next-Offset: {d}\r\n", .{ saved.len, saved.len });
    const answer_extra = try std.fmt.bufPrint(&extras[1], "X-Rui-Content-Bytes: {d}\r\nX-Rui-Next-Offset: {d}\r\n", .{ answer.len, answer.len });
    const key: feed_window.Key = .{ .position = 1, .ordinal = 1 };
    const window = &held.screen.feed;
    const Step = struct {
        fn enter(frontend: *HeldFrontend, row_key: feed_window.Key) !void {
            if (frontend.self.app_hooks.root.input().mainField() != .feed) try frontend.keys("\x1b[Z");
            frontend.self.app_content.select(.{ .key = row_key });
            try frontend.keys("\r");
        }
        fn open(frontend: *Self, server: *std.Io.net.Server, page: []const u8, tool_extra: ?[]const u8, text_extra: []const u8) !void {
            _ = try frontend.update(.allow_margin);
            try FakeHost.respond(server, "/v1/activity-page", "application/json", "", page);
            if (tool_extra) |extra| try FakeHost.respond(server, "/v1/activity-content", "application/octet-stream", extra, saved);
            try FakeHost.respond(server, "/v1/activity-content", "application/octet-stream", text_extra, answer);
            try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(2)), frontend, FakeHost.completed);
            try frontend.settleReader();
            frontend.chat.pace.next_ns = std.math.maxInt(i96);
        }
        fn toggle(frontend: *Self, server: *std.Io.net.Server, page: []const u8, body: ?struct { extra: []const u8, bytes: []const u8 }) !void {
            _ = try frontend.update(.allow_margin);
            try std.testing.expectEqual(ReadPhase.tool, frontend.job.request.read.purpose().phase());
            try FakeHost.respond(server, "/v1/activity-page", "application/json", "", page);
            if (body) |reply| try FakeHost.respond(server, "/v1/activity-content", "application/octet-stream", reply.extra, reply.bytes);
            try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(2)), frontend, FakeHost.completed);
            try frontend.settleReader();
        }
    };
    try Step.open(self, &listener, opening.buffered(), null, answer_extra);
    const closed = try std.testing.allocator.dupe(u8, try held.shown());
    defer std.testing.allocator.free(closed);
    try std.testing.expect(std.mem.indexOf(u8, closed, "List project files") != null);
    try std.testing.expect(std.mem.indexOf(u8, closed, "README.md") == null);
    try std.testing.expect(std.mem.indexOf(u8, closed, "exit 7") == null);
    try std.testing.expect(std.mem.indexOf(u8, closed, "Exit code: 7") == null);
    var ctx = held.context();
    try appAction(self, &ctx, .{ .tool = key });
    try std.testing.expectEqualDeep(reads.Target{ .tool = .{ .key = key, .open = true } }, self.chat.asks.queued.ready.target);
    self.dropOpenRequest();
    try Step.enter(held, key);
    try std.testing.expectEqualDeep(reads.Target{ .tool = .{ .key = key, .open = true } }, self.chat.asks.queued.ready.target);
    try std.testing.expect(!window.tools.isOpen(key));
    const resident = try std.testing.allocator.dupe(u8, window.text(key).bytes);
    defer std.testing.allocator.free(resident);
    var corrupt = saved.*;
    corrupt[corrupt.len - 1] ^= 1;
    try Step.toggle(self, &listener, row.buffered(), .{ .extra = saved_extra, .bytes = &corrupt });
    try std.testing.expect(!window.tools.isOpen(key));
    try std.testing.expectEqualStrings(resident, window.text(key).bytes);
    try Step.enter(held, key);
    try Step.toggle(self, &listener, row.buffered(), .{ .extra = saved_extra, .bytes = saved });
    try std.testing.expect(window.tools.isOpen(key));
    try std.testing.expect(window.document.toolIsOpen(window.entries[window.indexOf(key).?].offset));
    const opened = try std.testing.allocator.dupe(u8, try held.shown());
    defer std.testing.allocator.free(opened);
    try std.testing.expect(std.mem.indexOf(u8, opened, "  Bash failed. Exit code: 7.") != null);
    try std.testing.expect(std.mem.indexOf(u8, opened, "  README.md") != null);
    try std.testing.expect(std.mem.indexOf(u8, opened, "  bad \\x1b[2J") != null);
    try std.testing.expect(std.mem.indexOf(u8, opened, "  README.md").? < std.mem.indexOf(u8, opened, answer).?);
    try std.testing.expect(held.screen.anchor.following());
    window.trim(window.count, 0);
    self.chat.update(.created);
    try Step.open(self, &listener, opening.buffered(), saved_extra, answer_extra);
    try std.testing.expectEqualStrings(opened, try held.shown());
    try Step.enter(held, key);
    try std.testing.expectEqualDeep(reads.Target{ .tool = .{ .key = key, .open = false } }, self.chat.asks.queued.ready.target);
    try Step.toggle(self, &listener, row.buffered(), null);
    try std.testing.expect(!window.tools.isOpen(key));
    try std.testing.expectEqualStrings(closed, try held.shown());
    try Step.enter(held, key);
    _ = try self.update(.allow_margin);
    try self.beginMessage(self.input.submitText("sent while the row was read"));
    _ = self.submission.send(.cancel) catch unreachable;
    _ = self.submission.join();
    self.submission.close();
    self.submission = .{ .io = io, .store = "unused", .directory = self.directory, .input = &self.input, .environment = .empty, .core = .{ .destination = .{ .existing = "unused" } } };
    self.input.init();
    try FakeHost.respond(&listener, "/v1/activity-page", "application/json", "", row.buffered());
    try FakeHost.respond(&listener, "/v1/activity-content", "application/octet-stream", saved_extra, saved);
    try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(2)), self, FakeHost.completed);
    try self.settleReader();
    try std.testing.expect(!window.tools.isOpen(key));
    try std.testing.expect(!window.document.toolIsOpen(window.entries[window.indexOf(key).?].offset));
    for (100..230) |position| try window.tools.set(.{ .position = position }, .{ .open = true });
    try Step.enter(held, key);
    try std.testing.expect(self.chat.asks.queued.ready.target.tool.open);
    try Step.toggle(self, &listener, row.buffered(), .{ .extra = saved_extra, .bytes = saved });
    try std.testing.expect(window.tools.isOpen(key));
}

test "SessionFrontend history physical feed geometry" {
    const fixture = try FeedFixture.create();
    defer fixture.destroy();
    const held = fixture.held;
    var buffer: [4096]u8 = undefined;
    var words = std.Io.Writer.fixed(&buffer);
    for (0..100) |line| try words.print("History line{d:0>3}\n", .{line});
    try words.writeAll("TD4 history end\n");
    try fixture.page(.opening, &.{.{ .key = 1, .text = words.buffered() }}, true, true);
    const initial = try held.shown();
    try std.testing.expectEqual(@as(u16, 21), held.screen.height);
    var initial_rows = std.mem.splitScalar(u8, initial, '\n');
    for (80..100) |line| {
        var expected: [32]u8 = undefined;
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected, " History line{d:0>3}", .{line}), std.mem.trimEnd(u8, initial_rows.next().?, " "));
    }
    try std.testing.expectEqualStrings(" TD4 history end", std.mem.trimEnd(u8, initial_rows.next().?, " "));
    try held.keys("\x1b[5~");
    var older_rows = std.mem.splitScalar(u8, try held.shown(), '\n');
    for (70..91) |line| {
        var expected: [32]u8 = undefined;
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected, " History line{d:0>3}", .{line}), std.mem.trimEnd(u8, older_rows.next().?, " "));
    }
}

test "SessionFrontend End returns a browsed feed to its end only when the editor hands the key on" {
    inline for (.{ "", "first line\nsecond line" }) |draft| {
        const fixture = try FeedFixture.create();
        defer fixture.destroy();
        const held = fixture.held;
        try fixture.longPage(.opening, 100);
        _ = try held.draw();
        try held.self.scroll(false, 9);
        try std.testing.expect(!held.screen.anchor.following());
        if (draft.len != 0) try held.keys("\x1b[200~" ++ draft ++ "\x1b[201~\x1b[H");
        const anchor = held.screen.anchor.anchor;
        try held.keys("\x1b[F");
        try std.testing.expectEqualStrings(draft, held.self.input.composition().bytes);
        if (draft.len != 0) {
            try std.testing.expectEqual(draft.len, held.self.input.composition().cursor);
            try std.testing.expectEqualDeep(anchor, held.screen.anchor.anchor);
        } else {
            try std.testing.expect(held.screen.anchor.following());
            try held.keys("\x1b[F");
        }
        try std.testing.expect(held.self.presence == .here);
        try std.testing.expect(held.self.pending.command() == null);
        try std.testing.expect(held.self.submission.facts().view == null);
    }
}

test "SessionFrontend Esc from browsed feed returns to end, Esc there asks before clearing, and Left at the draft's start keeps it through a later departure" {
    for ([_][]const u8{"\x1b"}) |close| {
        var drafts: session_drafts.Drafts = .{};
        defer drafts.deinit(std.testing.allocator);
        const text = "first\nαbeta";
        const caret = "first\nαbe".len;
        {
            const fixture = try FeedFixture.createWithDrafts("aaaaaa", &drafts);
            defer fixture.destroy();
            const held = fixture.held;
            try fixture.longPage(.opening, 100);
            try held.keys("\x1b[200~" ++ text ++ "\x1b[201~\x1b[D\x1b[D");
            _ = try held.draw();
            try held.self.scroll(false, 18);
            try std.testing.expect(!held.screen.anchor.following());
            try held.keys(close);
            try std.testing.expect(held.screen.anchor.following());
            try std.testing.expect(held.left == null);
            try std.testing.expectEqualStrings(text, held.self.input.composition().bytes);
            try std.testing.expectEqual(caret, held.self.input.composition().cursor);
            try std.testing.expect(drafts.take(std.testing.allocator, "aaaaaa") == null);
            try held.keys(close);
            try std.testing.expect(held.left == null);
            try std.testing.expect(held.self.clear_arm.armed());
            try std.testing.expectEqualStrings(text, held.self.input.composition().bytes);
            try held.keys("\x1b[A\x01");
            try std.testing.expectEqual(@as(usize, 0), held.self.input.composition().cursor);
            try std.testing.expect(held.left == null);
            try held.keys("\x1b[D");
            try std.testing.expect(held.root.input.listFocused());
            try std.testing.expect(held.left == null);
            try departHeld(held);
        }
        const reopened = try HeldFrontend.createWithDrafts("aaaaaa", &drafts);
        defer reopened.destroy();
        try std.testing.expectEqualStrings(text, reopened.self.input.composition().bytes);
        try std.testing.expectEqual(@as(usize, 0), reopened.self.input.composition().cursor);
    }
}

fn retryCellForTest(self: *Self) !struct { row: i16, col: i16 } {
    const text = "× The model's reply didn't come through · ctrl+r retries\n";
    const start = std.mem.indexOf(u8, text, "ctrl+r retries").?;
    const width = self.app_content.drawn.width;
    var expected: viewport.Sized(128, true) = .{ .quotes = true };
    try expected.append(text);
    try expected.prepare();
    const height = expected.lineRows(.{ .width = width, .method = self.app_content.props.caps.measure() }, 0);
    const cells = try std.testing.allocator.alloc(vaxis.Cell, @as(usize, height) * width);
    defer std.testing.allocator.free(cells);
    @memset(cells, .{});
    var screen: vaxis.Screen = .{ .width = width, .height = height, .width_method = self.app_content.props.caps.measure(), .buf = cells };
    const win: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = width, .height = height, .screen = &screen };
    _ = expected.draw(win, .{}, true, false, .{}, .{});
    for (cells, 0..) |cell, index| if (expected.cellOffset(cell) == start) return .{ .row = @intCast(self.app_content.drawn.pad + index / width), .col = @intCast(index % width) };
    return error.RetryKeyNotDrawn;
}

test "Ctrl-R and click submit the displayed Session retry offer and preserve the next draft" {
    const Gesture = enum { ctrl_r, click, stale_click };
    for ([_]u16{ 28, 140 }) |width| for (std.enums.values(Gesture)) |gesture| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        held.size = .{ .width = width, .height = 30 };
        const self = &held.self;
        try held.screen.feed.append(&.{.{ .key = .{ .position = 3 }, .ended_turn = 7, .text = .{ .bytes = "× The model's reply didn't come through\n" } }});
        self.chat.live.work.turn = 7;
        self.chat.live.work.actions.retry_offer = 91;
        try held.keys("draft éZ\x1b[D");
        const before = self.input.snapshot();
        _ = try held.draw();
        self.chat.live.work.actions.retry_offer = 92;
        var ctx = held.context();
        switch (gesture) {
            .ctrl_r => try held.keys("\x12"),
            .stale_click => {
                const handler = self.app_content.handler.?;
                const offer = self.app_content.drawnRetryOffer() orelse return error.RetryKeyNotDrawn;
                const file = try held.adopt(3);
                defer file.close(std.testing.io);
                try std.testing.expect(self.submission.facts().view == null);
                try handler.on_retry.?(handler.userdata, &ctx, offer);
                try std.testing.expect(self.submission.facts().view == null and self.submission.task.thread == null);
                try std.testing.expectEqual(@as(?u64, 0xa), self.app_consent.actionId());
            },
            .click => {
                const at = try self.retryCellForTest();
                for ([_]vaxis.Mouse.Type{ .press, .release }) |event| {
                    try self.app_content.widget().handleEvent(&ctx, .{ .mouse = .{ .row = at.row, .col = at.col, .button = .left, .mods = .{}, .type = event } });
                }
            },
        }
        if (gesture != .stale_click) try std.testing.expectEqualDeep(Submission.Intent{ .session_retry = 91 }, self.submission.core.intent orelse return error.MissingRetry);
        try std.testing.expectEqualDeep(before, self.input.snapshot());
        try std.testing.expect(self.submission.facts().message_key == null);
    };
}

test "Ctrl-R after the retry hint leaves the Session or root frame only recovers an original" {
    const Cover = enum { page, settings, sign_in, overview, held_frame };
    const Hold = struct {
        fn held(_: *anyopaque, _: u16) bool {
            return true;
        }
    };
    for (std.enums.values(Cover)) |cover| {
        errdefer std.debug.print("cover={s}\n", .{@tagName(cover)});
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        if (cover == .overview) held.size.width = 140;
        try held.screen.feed.append(&.{.{ .key = .{ .position = 3 }, .ended_turn = 7, .text = .{ .bytes = "× Provider unreachable\n" } }});
        self.chat.live.work.turn = 7;
        self.chat.live.work.actions.retry_offer = 91;
        try held.keys("keep this draft");
        const feed = try held.shownThroughRoot();
        if (std.mem.indexOf(u8, feed, "ctrl+r retries") == null) return error.RetryHintMissing;

        var ctx = held.context();
        switch (cover) {
            .page => {
                const file = try held.tmp.dir.createFile(std.testing.io, "page", .{ .read = true });
                defer file.close(std.testing.io);
                try file.writeStreamingAll(std.testing.io, "Inspected page\n");
                _ = try held.screen.show(.{ .inspection = .{ .io = std.testing.io, .file = file } });
            },
            .settings => try held.root.openSettings(&ctx),
            .sign_in => {
                held.root.sign_in = empty_app_text.widget();
                try held.root.openSignIn(&ctx);
            },
            .overview => {
                try std.testing.expect(try held.root.focusList(&ctx));
                held.size.width = 46;
            },
            .held_frame => held.root.presentation_hold = .{ .context = held, .held = Hold.held },
        }
        const shown = try held.shownThroughRoot();
        if (cover == .page and std.mem.indexOf(u8, shown, "Inspected page") == null) return error.InspectedPageMissing;
        try std.testing.expect(std.mem.indexOf(u8, shown, "ctrl+r retries") == null);
        switch (cover) {
            .page => {},
            .settings => try held.root.showMain(&ctx),
            .sign_in => try held.root.closeSignIn(&ctx),
            .overview => try held.root.focusChat(&ctx),
            .held_frame => held.root.presentation_hold = null,
        }
        try held.keys("\x12");
        try std.testing.expectEqual(@as(?Submission.Intent, null), self.submission.core.intent);
        try std.testing.expectEqualStrings("keep this draft", self.input.composition().bytes);
        if (cover == .page) try held.self.showLatestPage();
        try held.frame();
        try std.testing.expectEqual(@as(?u64, 91), self.app_content.drawnRetryOffer());
        self.submission.core.intent = .{ .session_retry = 47 };
        self.submission.core.key = @splat('K');
        self.submission.core.progress.state = .unconfirmed;
        try held.keys("\x12");
        try std.testing.expectEqualDeep(Submission.Intent{ .session_retry = 47 }, self.submission.core.intent.?);
        try std.testing.expectEqual(@as([36]u8, @splat('K')), self.submission.core.retry);
    }
}

test "a stale Session retry refreshes the chat and releases the draft for sending" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    try held.keys("keep editing");
    self.submission.core.intent = .{ .session_retry = 91 };
    self.submission.core.progress.state = .rejected;
    var code: protocol.Bounded(protocol.max_code_bytes) = .{};
    try code.set("retry_unavailable");
    try self.presentAdmission(.{ .rejected = .{ .kind = .session_retry, .code = code } });
    try std.testing.expectEqual(@as(i96, 0), self.chat.pace.next_ns);
    try std.testing.expect(self.submission.facts().view == null);
    try std.testing.expect(self.composeFacts().view().send.allowed());
    try std.testing.expectEqualStrings("keep editing", self.input.composition().bytes);
}

const CancelledRead = struct {
    fn stopped(task: *Task) bool {
        task.requests().check() catch return true;
        return false;
    }
    fn cancelled(_: *anyopaque, task: *Task) !void {
        try test_poll.waitUntil(task.io, test_poll.after(task.io, .fromSeconds(10)), task, stopped);
        return error.Cancelled;
    }
};

test "SessionFrontend huge person source keeps the following short answer bottom aligned through the reader handoff" {
    const Host = struct {
        fn respond(listener: *std.Io.net.Server, route: []const u8, kind: []const u8, body: []const u8) !void {
            const io = std.testing.io;
            var fds = [_]std.posix.pollfd{.{ .fd = listener.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
            if (try std.posix.poll(&fds, 2000) == 0) return error.TestUnexpectedResult;
            const peer = try listener.accept(io);
            defer peer.close(io);
            var request: [4096]u8 = undefined;
            var used: usize = 0;
            while (true) {
                const got = try std.posix.read(peer.socket.handle, request[used..]);
                if (got == 0) return error.UnexpectedEof;
                used += got;
                if (std.mem.indexOf(u8, request[0..used], "\r\n\r\n")) |end| {
                    const start = std.mem.indexOf(u8, request[0..end], "Content-Length: ").? + "Content-Length: ".len;
                    const finish = std.mem.indexOfScalarPos(u8, request[0..end], start, '\r').?;
                    if (used == end + 4 + try std.fmt.parseInt(usize, request[start..finish], 10)) break;
                }
            }
            var prefix: [96]u8 = undefined;
            try std.testing.expectStringStartsWith(request[0..used], try std.fmt.bufPrint(&prefix, "POST {s} HTTP/1.1\r\n", .{route}));
            var header: [512]u8 = undefined;
            var writer = peer.writer(io, &.{});
            try writer.interface.writeAll(try std.fmt.bufPrint(&header, "HTTP/1.1 200 OK\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nX-Rui-Content-Bytes: {d}\r\nX-Rui-Next-Offset: {d}\r\nConnection: close\r\nX-Rui-Wire-Version: " ++ protocol.wire_version ++ "\r\n\r\n", .{ kind, body.len, body.len, body.len }));
            try writer.interface.writeAll(body);
        }
        fn complete(frontend: *Self) !bool {
            return frontend.reader.completed();
        }
    };
    const io = std.testing.io;
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    var tmp = try @import("socket_fixture.zig").Directory.init();
    defer tmp.cleanup();
    const root = tmp.root[0..tmp.root_len];
    var lease = try @import("platform.zig").StoreLease.acquire(io, root);
    defer lease.release();
    try lease.prepareForServing(false);
    const paths = lease.paths;
    var endpoint = try host_endpoint.claim(io, try .init(std.fs.path.dirname(paths.socket.slice()).?));
    defer endpoint.retire() catch @panic("unable to retire fixture endpoint");
    var listener = try endpoint.listen(.{});
    defer listener.deinit(io);
    const scratch = try held.tmp.dir.createFile(io, "person-source", .{ .read = true });
    defer scratch.close(io);
    const inspection = try held.tmp.dir.createFile(io, "person-answer-page", .{ .read = true });
    defer inspection.close(io);
    const pieces = try held.tmp.dir.createFile(io, "pieces", .{ .read = true });
    defer pieces.close(io);
    self.files = .{ .scratch = scratch, .inspection = inspection, .action = inspection, .details = inspection, .actions = .{ inspection, inspection }, .parts = inspection, .pieces = pieces };
    self.store = root;
    self.session = "k7m2qx";
    self.line.read = .{ .revision = 1, .end = 2 };
    self.chat.update(.created);
    defer {
        self.reader.cancel();
        self.reader.join() catch |err| switch (err) {
            error.Cancelled => {},
            else => @panic(@errorName(err)),
        };
    }
    const person = try std.testing.allocator.alloc(u8, feed_window.row_capacity + 500);
    defer std.testing.allocator.free(person);
    @memset(person, 'x');
    const answer = "SHORT ANSWER done.";
    const person_reference: content_value.Value = .{ .text = .{ .length = person.len, .digest = protocol.contentDigest(person) } };
    const answer_reference: content_value.Reference = .{ .length = answer.len, .digest = protocol.contentDigest(answer) };
    var facts: protocol.ActivityFacts = .{ .end = 2, .aggregates = .{ .as_of = 2 }, .direction = .backward, .count = 2, .work = .{ .revision = 1, .work = .{ .state = .{ .idle = .{ .since = 1 } } } } };
    try facts.work.workspace.set("/");
    facts.items[0] = .{ .position = 2, .ordinal = 0, .at = 1, .value = .{ .assistant = .{ .content = .{ .value = .{ .text = answer_reference } }, .final = true } } };
    facts.items[1] = .{ .position = 1, .ordinal = 0, .at = 1, .value = .{ .user = .{ .admission = 1, .key = .{}, .turn = 1, .state = .applied, .content = .{ .value = person_reference }, .admitted_at = 1 } } };
    var buffer: [4096]u8 = undefined;
    var page = std.Io.Writer.fixed(&buffer);
    try activity_reply.writePage(&page, &facts);
    _ = try self.update(.allow_margin);
    try Host.respond(&listener, "/v1/activity-page", "application/json", page.buffered());
    try Host.respond(&listener, "/v1/activity-content", "application/octet-stream", person);
    try Host.respond(&listener, "/v1/activity-content", "application/octet-stream", answer);
    try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(2)), self, Host.complete);
    try self.settleReader();
    self.chat.pace.next_ns = std.math.maxInt(i96);
    try std.testing.expectEqual(@as(usize, 2), self.job.result.row_count);
    const person_row = self.job.result.rows[0];
    const answer_row = self.job.result.rows[1];
    try std.testing.expect(person_row.length < feed_window.row_capacity);
    try std.testing.expectEqual(person_row.length, answer_row.offset);
    try std.testing.expectEqual(@as(usize, 1), person_row.collapsed_count);
    try std.testing.expectEqualDeep(person_reference, person_row.collapsed_targets[0].content);
    try std.testing.expectEqual(@as(u64, 1), person_row.collapsed_targets[0].position);
    try std.testing.expectEqual(@as(u64, 2), answer_row.key.position);
    try std.testing.expectEqual(@as(usize, 2), held.screen.feed.count);
    try std.testing.expect(held.screen.feed.at_start and held.screen.feed.at_end);
    for ([_]vxfw.MaxSize{ .{ .width = 80, .height = 24 }, .{ .width = 30, .height = 12 } }) |size| {
        held.size = size;
        const frame = try held.shown();
        errdefer std.debug.print("huge person and short answer frame:\n{s}\n", .{frame});
        try std.testing.expect(held.screen.anchor.following());
        var rows = std.mem.splitScalar(u8, frame, '\n');
        var answer_line: ?usize = null;
        var row: usize = 0;
        while (rows.next()) |line| : (row += 1) {
            if (std.mem.eql(u8, std.mem.trimEnd(u8, line, " "), " " ++ answer)) answer_line = row;
        }
        try std.testing.expectEqual(@as(?usize, held.screen.height - 2), answer_line);
        try std.testing.expect(std.mem.indexOf(u8, frame, "─╮") != null);
        try std.testing.expect(std.mem.indexOf(u8, frame, "─╯") != null);
    }
}

test "SessionFrontend summary targets keep clicks exact on landed pages, and an aggregate summary opens nothing" {
    const Domain = struct {
        const line_length = "┄ item 00\n".len;
        fn target(key: u64, index: usize) View.Collapsed {
            return .{ .position = key * 1000 + index, .ordinal = index, .content = .{ .text = .{ .length = 100 + index, .digest = @splat(@intCast(index)) } } };
        }
        fn page(fixture: FeedFixture, key: u64, aggregate: bool) !void {
            const frontend = &fixture.held.self;
            errdefer std.debug.print("boundary page {d} failed; rows {d}, targets {d}\n", .{ key, frontend.screen.feed.count, frontend.screen.feed.target_count });
            const read: feed_reads.Read = if (key == 1) .opening else .scan;
            if (read == .opening) frontend.chat.opening.on(.created);
            const asked = FeedPolicy.request(read, frontend.feedState());
            const job = frontend.freeze(frontend.scheduledRead(read, asked));
            job.result.page = asked;
            var bytes: [2048]u8 = undefined;
            var out = std.Io.Writer.fixed(&bytes);
            for (0..16) |index| try out.print(View.Mark.summary ++ "┄ item {d:0>2}" ++ View.Mark.reset ++ "\n", .{index});
            if (aggregate) try out.writeAll(View.Mark.summary ++ "┄ 9 more summaries" ++ View.Mark.reset ++ "\n");
            try fixture.file.writePositionalAll(std.testing.io, out.buffered(), 0);
            job.result.row_count = 1;
            job.result.rows[0] = .{ .key = .{ .position = key }, .offset = 0, .length = out.end, .tight = false, .collapsed_count = 16 };
            for (job.result.rows[0].collapsed_targets[0..16], 0..) |*item, index| item.* = target(key, index);
            job.result.at_start = read == .opening;
            job.result.at_end = true;
            job.result.low = .{ .position = key };
            job.result.high = .{ .position = key, .ordinal = std.math.maxInt(u64) };
            job.result.cursor = .{ .position = key };
            job.result.new_rows = 1;
            try frontend.launchWith(job, struct {
                fn complete(_: *anyopaque, _: *Task) !void {}
            }.complete);
            try frontend.settleReader();
        }
        fn expectAsked(held: *HeldFrontend, value: View.Collapsed) !void {
            try std.testing.expect(held.self.chat.asks.queued == .ready);
            const asked = held.self.chat.asks.queued.ready.target;
            try std.testing.expectEqualDeep(feed_window.Key{ .position = value.position, .ordinal = value.ordinal }, asked.tool.key);
        }
        fn click(held: *HeldFrontend, key: u64, index: usize, expected: ?View.Collapsed) !void {
            held.self.dropOpenRequest();
            var ctx = held.context();
            const point: feed_window.Point = .{ .key = .{ .position = key }, .offset = index * line_length };
            if (held.self.app_content.messageAt(point)) |message| try appAction(&held.self, &ctx, .{ .collapsed = message });
            errdefer std.debug.print("boundary click key {d} summary {d}, expected {any}, got {s}\n", .{ key, index, expected, @tagName(held.self.chat.asks.queued) });
            if (expected) |value| try expectAsked(held, value) else try std.testing.expect(held.self.chat.asks.queued == .none);
            held.self.dropOpenRequest();
        }
    };
    const fixture = try FeedFixture.create();
    defer fixture.destroy();
    const held = fixture.held;
    for (1..3) |key| try Domain.page(fixture, key, false);
    try std.testing.expectEqual(@as(usize, 32), held.screen.feed.target_count);
    try Domain.click(held, 1, 0, Domain.target(1, 0));
    try Domain.click(held, 2, 15, Domain.target(2, 15));
    try Domain.page(fixture, 3, true);
    try Domain.click(held, 3, 16, null);
    try Domain.click(held, 3, 0, Domain.target(3, 0));
    try Domain.click(held, 3, 15, Domain.target(3, 15));
    try std.testing.expect(held.screen.anchor.following());
}

test "keyboard pane travel keeps the draft and disclosure keys local in both layouts" {
    for ([_]u16{ 80, 140 }) |width| {
        const fixture = try FeedFixture.create();
        defer fixture.destroy();
        const held = fixture.held;
        held.size = .{ .width = width, .height = 24 };
        held.root.size = .{ .width = width, .height = 24 };
        try fixture.page(.opening, &.{
            .{ .key = 10, .text = tool_fold.heading_marker ++ "✓ List files\n" },
            .{ .key = 50, .text = "plain answer\n" },
        }, true, true);
        try held.keys("abc\x1b[D");
        var ctx = held.context();
        const frame = try held.draw();
        const at = screenTextPoint(frame, "plain answer", 0, 0) orelse return error.MissingFeedRow;
        for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| try @import("testing/app_events.zig").mouse(&ctx, frame, .{ .row = at.row, .col = at.col, .button = .left, .type = kind, .mods = .{} });
        try std.testing.expectEqual(.feed, held.root.input.mainField());
        try held.keys("\x1b[D");
        try std.testing.expect(held.root.input.listFocused());
        try std.testing.expect(held.root.listVisible());
        try std.testing.expect(held.left == null);
        try held.keys("\x1b[17~");
        try std.testing.expectEqual(.feed, held.root.input.mainField());
        try held.keys("\x1b[A\x1b[D\x1b[D");
        try std.testing.expectEqual(.feed, held.root.input.mainField());
        try std.testing.expect(held.self.chat.asks.queued == .none);
        try held.keys("\x1b[17~");
        try std.testing.expect(held.root.input.listFocused());
        try held.keys("\x1b[17~\x1b[B\x1b[Cz");
        try std.testing.expectEqualStrings("abzc", held.self.input.composition().bytes);
    }
}

test "clicking an ordinary row focuses the feed and the keyboard can open the previous tool" {
    const fixture = try FeedFixture.create();
    defer fixture.destroy();
    const held = fixture.held;
    try fixture.page(.opening, &.{
        .{ .key = 10, .text = tool_fold.heading_marker ++ "✓ List files\n" },
        .{ .key = 50, .text = "plain answer\n" },
    }, true, true);
    var ctx = held.context();
    const frame = try held.draw();
    const at = screenTextPoint(frame, "plain answer", 0, 0) orelse return error.MissingFeedRow;
    for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| try @import("testing/app_events.zig").mouse(&ctx, frame, .{ .row = at.row, .col = at.col, .button = .left, .type = kind, .mods = .{} });
    try std.testing.expectEqualDeep(feed_window.Window.Spot{ .key = .{ .position = 50 } }, held.self.app_content.selectedSpot().?);
    try std.testing.expectEqual(@import("app_input.zig").Field.feed, held.self.app_hooks.root.input().field);
    try std.testing.expect(held.self.chat.asks.queued == .none);
    try held.keys("\x1b[A");
    try held.keys("\r");
    try std.testing.expectEqualDeep(reads.Target{ .tool = .{ .key = .{ .position = 10 }, .open = true } }, held.self.chat.asks.queued.ready.target);
}

test "chat info captures keys before a waiting permission card without deciding it" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    try captureInfo(held, "Fix retry deadline");
    held.self.app_consent.apply(.{ .adopt = .{ .action = 10, .complete = true } });
    held.self.chat.live.work.first_action = 10;
    const choice = held.self.app_consent.highlight;
    try held.clickStatus();
    try held.keys("\x1b[B\r");
    try held.keys("\x1b");
    try held.keys("\x1b");
    try std.testing.expect(!held.self.panel.open);
    try std.testing.expectEqual(choice, held.self.app_consent.highlight);
    try std.testing.expectEqual(@as(?u64, 10), held.self.app_consent.actionId());
    try std.testing.expect(held.self.submission.core.intent == null);
    try std.testing.expect(held.left == null);
}

test "chat info Archive delegates once and settles only its exact Session answer" {
    for (0..4) |ending| {
        const held = try HeldFrontend.createWithDrafts("k7m2qx", null);
        defer held.destroy();
        var overview: ArchiveOverview = .{ .state = undefined };
        try overview.init();
        defer overview.deinit();
        held.self.lender = overview.lender();
        try captureInfo(held, "Fix retry deadline");
        try held.keys("draft");
        try held.clickStatus();
        _ = try held.draw();
        held.self.app_info.panel.cursor.selected = 8;
        try held.keys("\r");
        try std.testing.expectEqual(@as(usize, 1), overview.archives);
        try std.testing.expectEqual(@as(?usize, 8), held.self.app_info.rows.saving);
        const result: overview_view.ArchiveResult = .{ .request = .{ .reference = "k7m2qx".* }, .outcome = switch (ending) {
            0 => .{ .accepted = "archive-handle" },
            1 => .{ .failed = "refused" },
            2 => .{ .not_sent = "saved-handle" },
            else => .{ .unconfirmed = "saved-handle" },
        } };
        var other = result;
        other.request.reference = "aaaaaa".*;
        held.self.archiveAnswered(other);
        try std.testing.expectEqual(.archive, held.self.panel.saveEffect());
        held.self.archiveAnswered(result);
        var ctx = held.context();
        held.self.app_info.present(held.self.infoProps(held.self.nowMs()));
        try held.self.app_info.widget().handleEvent(&ctx, .tick);
        try std.testing.expect(held.self.app_info.rows.saving == null);
        try std.testing.expectEqual(ending != 0, held.self.app_info.rows.notes[8] != null);
        try std.testing.expectEqualStrings("draft", held.self.input.composition().bytes);
        try std.testing.expect(held.self.pending.command() == null);
    }
}

test "chat info archive admission refuses full and unresolved ledgers without trapping the panel" {
    const Existing = enum { none, archive_pending, archive_unknown, restore_pending, restore_unknown };
    for ([_]struct { bool, Existing }{ .{ true, .none }, .{ false, .archive_pending } }) |case| {
        const full, const existing = case;
        const held = try HeldFrontend.createWithDrafts("k7m2qx", null);
        defer held.destroy();
        var overview: ArchiveOverview = .{ .state = undefined };
        try overview.init();
        defer overview.deinit();
        held.self.lender = overview.lender();
        if (full) {
            for (&overview.state.requests, 0..) |*request, i| {
                var reference: overview_view.Reference = "aaaaaa".*;
                reference[0] += @intCast(i);
                request.* = .{ .kind = .archive, .session = reference, .status = if (i % 2 == 0) .pending else .unknown };
            }
            overview.state.request_count = overview_view.max_requests;
        }
        if (existing != .none) {
            overview.state.requests[0] = .{
                .kind = if (existing == .restore_pending or existing == .restore_unknown) .unarchive else .archive,
                .session = "k7m2qx".*,
                .status = if (existing == .archive_unknown or existing == .restore_unknown) .unknown else .pending,
            };
            overview.state.request_count = @max(1, overview.state.request_count);
        }
        const refused = full or existing != .none;
        const before = overview.state.request_count;
        try captureInfo(held, "Fix retry deadline");
        try held.keys("kept draft");
        try held.clickStatus();
        _ = try held.draw();
        held.self.app_info.panel.cursor.selected = 8;
        try held.keys("\r");
        try std.testing.expectEqual(@as(usize, @intFromBool(!refused)), overview.archives);
        try std.testing.expectEqual(before + @intFromBool(!refused), overview.state.request_count);
        try std.testing.expectEqual(@as(?usize, if (refused) null else 8), held.self.app_info.rows.saving);
        try std.testing.expectEqual(refused, held.self.app_info.rows.notes[8] != null);
        try std.testing.expectEqual(@as(@TypeOf(held.self.panel.saveEffect()), if (refused) .idle else .archive), held.self.panel.saveEffect());
        try held.keys("\x1b");
        try held.clickStatus();
        _ = try held.draw();
        if (refused) {
            held.self.app_info.panel.cursor.selected = 7;
            try held.keys("\r");
            try std.testing.expect(held.self.app_info.editing.isRenaming());
            try held.keys("\x1b");
            overview.state.request_count = 0;
            held.self.app_info.panel.cursor.selected = 8;
            try held.keys("\r");
            try std.testing.expectEqual(@as(usize, 1), overview.archives);
            try std.testing.expectEqual(@as(?usize, 8), held.self.app_info.rows.saving);
        }
        try held.keys("\x1b");
        const result: overview_view.ArchiveResult = .{ .request = .{ .reference = "k7m2qx".* }, .outcome = .completed };
        var other = result;
        other.request.reference = "zzzzzz".*;
        held.self.archiveAnswered(other);
        var ctx = held.context();
        held.self.app_info.present(held.self.infoProps(held.self.nowMs()));
        try held.self.app_info.widget().handleEvent(&ctx, .tick);
        try std.testing.expectEqual(@as(?usize, 8), held.self.app_info.rows.saving);
        held.self.archiveAnswered(result);
        held.self.app_info.present(held.self.infoProps(held.self.nowMs()));
        try held.self.app_info.widget().handleEvent(&ctx, .tick);
        try std.testing.expect(held.self.app_info.rows.saving == null);
        try std.testing.expect(held.self.app_info.rows.notes[8] == null);
        try std.testing.expectEqualStrings("kept draft", held.self.input.composition().bytes);
    }
}

test "chat info archive owner errors propagate instead of becoming ordinary admission refusals" {
    const Failed = struct {
        fn step(_: *anyopaque, _: overview_view.Conversed) !overview_view.IntentAdmission {
            return error.TestArchiveDispatchFailed;
        }
    };
    const held = try HeldFrontend.create();
    defer held.destroy();
    try captureInfo(held, "Fix retry deadline");
    try held.keys("kept draft");
    try held.clickStatus();
    _ = try held.draw();
    held.self.lender.step = Failed.step;
    held.self.app_info.panel.cursor.selected = 8;
    try std.testing.expectError(error.TestArchiveDispatchFailed, held.keys("\r"));
    try std.testing.expect(held.self.app_info.rows.saving == null);
    try std.testing.expect(held.self.app_info.rows.notes[8] == null);
    try std.testing.expectEqual(.idle, held.self.panel.saveEffect());
    try std.testing.expectEqualStrings("kept draft", held.self.input.composition().bytes);
}

test "Enter while the Host line or opening holds sending keeps the draft, names that reason, and a held Host is read again" {
    for ([_]bool{ false, true }) |stopped| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        var host: HostLink = .{ .stopped = stopped };
        host.link(held);
        if (!stopped) held.self.chat.update(.created);
        try held.keys("sent right after a restart\r");
        const said = if (stopped) session_notice.host_not_ready else session_notice.opening_not_ready;
        try std.testing.expect(try rowWith(held, said.words) != null);
        try std.testing.expect(try rowWith(held, "sent right after a restart") != null);
        try std.testing.expect(std.mem.indexOf(u8, try held.shown(), faded_tag) == null);
        try std.testing.expectEqual(@intFromBool(stopped), host.lost);
    }
}

test "chat info Configure and Copy admission either owns work or refuses before publishing pending" {
    const Hold = enum { none, host, upgrade_running, opening, queued_command, running_command, typed_edit, message };
    const Host = struct {
        fn held(_: *anyopaque) bool {
            return true;
        }
        fn lost(_: *anyopaque) void {
            @panic("admission must not start Host work");
        }
        fn start(_: *anyopaque, _: *vxfw.EventContext) !bool {
            return error.UnexpectedHostStart;
        }
        fn notice(_: *anyopaque) ?vxfw.Widget {
            return null;
        }
    };
    const edits: []const ChatInfo.Edit = &.{.{ .effort = .low }};
    for (std.enums.values(Hold)) |hold| for (0..edits.len + 1) |effect| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        try captureInfo(held, "Fix retry deadline");
        switch (hold) {
            .none => {},
            .host => self.app_hooks.host = .{ .context = held, .held = Host.held, .lost = Host.lost, .startable = TestHost.always, .start = Host.start, .notice = Host.notice },
            .upgrade_running => held.upgrade = .{ .run = .checking },
            .opening => self.chat.opening.on(.created),
            .queued_command => self.pending.queueCommand("/requests"),
            .running_command => self.chat.inspection.busy = true,
            .typed_edit => {
                try self.pending.queueEdit(.{ .permission = .bypass });
                self.panel.save = .configure;
            },
            .message => self.submission.core.intent = .{ .message = self.input.submitText("original") },
        }
        defer self.app_hooks.host = null;
        try held.keys("kept draft");
        const before_effect = self.panel.saveEffect();
        const before_edit = self.pending.edit();
        const before_command = self.pending.command();
        const cursor = self.input.composition().cursor;
        const backend = self.infoBackend();
        var ctx = held.context();
        const result = if (effect == edits.len) backend.copy_last_answer(backend.context, &ctx) else backend.configure(backend.context, edits[effect]);
        if (hold != .none) {
            try std.testing.expectError(error.Busy, result);
            try std.testing.expect((try backend.archive(backend.context)) == .refused);
            try std.testing.expectEqual(before_effect, self.panel.saveEffect());
            try std.testing.expectEqualDeep(before_edit, self.pending.edit());
            try std.testing.expectEqualDeep(before_command, self.pending.command());
        } else {
            try result;
            try std.testing.expectEqual(ChatInfo.SaveState.pending, self.infoProps(self.nowMs()).save);
            if (effect == edits.len) {
                try std.testing.expectEqualStrings("/copy", self.pending.command().?);
                try std.testing.expect(self.pending.edit() == null);
            } else {
                try std.testing.expectEqualDeep(edits[effect], self.pending.edit().?);
                try std.testing.expect(self.pending.command() == null);
            }
            try std.testing.expectError(error.Busy, backend.configure(backend.context, .{ .label = "Second" }));
            try std.testing.expectError(error.Busy, backend.copy_last_answer(backend.context, &ctx));
        }
        try std.testing.expectEqualStrings("kept draft", self.input.composition().bytes);
        try std.testing.expectEqual(cursor, self.input.composition().cursor);
        try std.testing.expect(self.reader.thread == null);
        try std.testing.expect(self.app_info.rows.saving == null);
    };
}

test "SUI-136 Current and Configure receipt stay independent across a later edit" {
    const key: [36]u8 = "01234567-89ab-4cde-8012-0123456789ab".*;
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    try captureInfo(held, "Chat");
    self.line.read = .{ .revision = 1, .end = 1 };
    try self.line.model.set("gpt-6.1-terra");
    self.line.effort = .high;
    try held.keys("next draft");
    const backend = self.infoBackend();
    try backend.configure(backend.context, .{ .effort = .medium });
    _ = self.pending.takeEdit().?;
    try self.finishConfigure(.{ .outcome = .{ .unconfirmed = .{ .key = key, .store = try .from("/store-a") } } });
    try std.testing.expectEqualStrings("Updating…", self.footerFacts().?.model);
    try std.testing.expect(info_save.awaitingCurrent(self.panel.saveEffect()) and self.panel.status.owed);
    try std.testing.expectEqual(ChatInfo.SaveState.unconfirmed, self.infoProps(self.nowMs()).save);
    self.job.result.status = true;
    self.job.request.read = .{ .activity = .{ .scan = .{ .page = (FeedPolicy.Cycle{}).page(), .open_status = true } } };
    self.job.env.status_taken = &self.panel.status.pages[1];
    try self.line.model.set("gpt-5.5");
    self.line.effort = .medium;
    try self.applyStatus();
    try std.testing.expectEqualStrings("gpt-5.5", self.footerFacts().?.model);
    try std.testing.expectEqual(model_capability.ReasoningEffort.medium, self.footerFacts().?.effort.?);
    try std.testing.expectEqual(info_save.Effect.unconfirmed, self.panel.saveEffect());
    try std.testing.expectEqualStrings("next draft", self.input.composition().bytes);
    try backend.configure(backend.context, .{ .effort = .high });
    try std.testing.expectEqual(ChatInfo.Edit{ .effort = .high }, self.pending.edit().?);
    try std.testing.expectEqualStrings("next draft", self.input.composition().bytes);
}

test "SUI-136 an unconfirmed panel save keeps the latest Configure until its receipt" {
    const Latest = struct {
        fn read(_: *anyopaque, _: overview_view.Reference) ?@import("configure_outcome.zig").Original {
            return .{ .key = "01234567-89ab-4cde-8012-0123456789ab".*, .store = @import("bounded.zig").Bounded(@import("store_path.zig").max_bytes).from("/store-a") catch unreachable };
        }
    };
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    try captureInfo(held, "Chat");
    self.lender.configure_latest = Latest.read;
    var ctx = held.context();
    try chromeClick(.{ .footer = .effort })(self, &ctx);
    try held.keys("\x1b[B\r");
    try std.testing.expectEqual(@as(?usize, 0), self.app_info.rows.saving);
    self.panel.save = .unconfirmed;
    self.app_info.present(self.infoProps(self.nowMs()));
    try self.app_info.widget().handleEvent(&ctx, .tick);
    const original = Latest.read(undefined, self.chatReference()).?;
    try std.testing.expectEqual(original.key, self.app_info.rows.unconfirmed[0].?.key);
    try std.testing.expect(self.app_info.standaloneUnconfirmed());
    self.app_info.clearUnconfirmed(.{ .original = original, .accepted = true });
    try std.testing.expect(self.app_info.rows.unconfirmed[0] == null and self.app_info.rows.notes[0] == null);
}

test "SUI-136 a configuring slash line never overwrites a save that awaits Current" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    self.panel.save = .refreshing;
    try held.keys("/effort high");
    var ctx = held.context();
    try self.runLine(&ctx);
    try std.testing.expectEqual(info_save.Effect.refreshing, self.panel.saveEffect());
    try std.testing.expect(self.pending.command() == null);
    try say_text.expect("! Busy; try again shortly.", self.notice.pending().?);
}

test "a configuring slash line ends its save at once unless its command waits" {
    for ([_]bool{ false, true }) |waits| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        try held.keys("/effort high");
        if (!waits) held.upgrade = .{ .run = .checking };
        var ctx = held.context();
        try self.runLine(&ctx);
        try std.testing.expectEqual(waits, self.pending.command() != null);
        try std.testing.expectEqual(waits, self.panel.saveEffect() == .configure);
    }
}

test "an Upgrade hold refuses recover, and close leaves a page for the feed" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    held.upgrade = .{ .after = .blocked };
    try self.perform(.recover);
    try say_text.expect("! " ++ session_upgrade.recovery_words, self.notice.pending().?);
    try std.testing.expect(self.chat.asks.queued == .none);
    held.upgrade = .{};
    try held.screen.browsing.append("an inspected page");
    try held.screen.browsing.prepare();
    held.screen.view = .inspection;
    try self.perform(.close);
    try std.testing.expectEqual(.feed, held.screen.view);
}

test "chat info typed configure completion never parses a slash line and retains definite failure" {
    const Configure = struct {
        var accepted: bool = false;
        fn run(init: std.process.Init, _: client.ReadContext, _: []const u8, _: []const u8, attempt: reads.ConfigureAttempt) !@import("configure_outcome.zig").Completion {
            try std.testing.expectEqual(ChatInfo.Edit{ .permission = .ask }, attempt.edit);
            if (!accepted) try std.Io.File.stdout().writeStreamingAll(init.io, "Rui: Configuration not confirmed; inspect the saved request before retrying.\n");
            return .{ .outcome = if (accepted) .{ .accepted = null } else .rejected };
        }
    };
    for ([_]bool{ true, false }) |accepted| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        held.self.files.inspection = try held.tmp.dir.createFile(std.testing.io, "typed-configure", .{ .read = true });
        defer held.self.files.inspection.close(std.testing.io);
        held.self.app_hooks.configure = Configure.run;
        held.self.chat.inspection.update(.{ .chose = .command });
        const backend = held.self.infoBackend();
        try backend.configure(backend.context, .{ .permission = .ask });
        Configure.accepted = accepted;
        const job = held.self.freeze(.{ .inspection = .{ .edit = .of(held.self.pending.takeEdit().?) } });
        try held.self.launch(job);
        held.self.chat.inspection.update(.launched);
        try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(2)), &held.self, struct {
            fn done(self: *Self) !bool {
                return self.reader.completed();
            }
        }.done);
        try held.self.settleReader();
        try std.testing.expect(!held.self.chat.status().inspecting);
        try std.testing.expectEqual(@as(@TypeOf(held.self.panel.saveEffect()), if (accepted) .refreshing else .failed), held.self.panel.saveEffect());
        try std.testing.expect(held.self.job.request.read.inspection == .edit);
        if (!accepted) {
            var bytes: [256]u8 = undefined;
            const count = try held.self.files.inspection.readPositionalAll(std.testing.io, &bytes, 0);
            try std.testing.expect(std.mem.indexOf(u8, bytes[0..count], "Configuration not confirmed") != null);
        }
    }
}

test "confirmed model edits are remembered before any status frame with the effort intent intact on departure" {
    const wire = @import("testing/fake_host.zig");
    const EffortEdit = @import("configure_outcome.zig").EffortEdit;
    const cases = .{
        .{ .edit = ChatInfo.Edit{ .model = "gpt-5.5" }, .default_effort = @as(EffortEdit, .keep) },
        .{ .slash = "/effort high", .default_effort = EffortEdit{ .set = .high } },
    };
    const Host = struct {
        pub fn answer(_: *@This(), fd: std.posix.fd_t) !void {
            var buffer: [8192]u8 = undefined;
            const request = try wire.readRequest(fd, &buffer) orelse return;
            if (!request.is("/v1/inspect-session")) return error.UnexpectedRequest;
            wire.respond(fd, "200 OK", "application/json", "", idleCurrentForTest);
        }
    };
    const Test = struct {
        overview: overview_view.State = undefined,
        remembered: ?@import("configure_outcome.zig").Confirmed = null,

        fn revision(_: *anyopaque) !u64 {
            return 14;
        }
        fn step(raw: *anyopaque, event: overview_view.Conversed) !overview_view.IntentAdmission {
            const fixture: *@This() = @ptrCast(@alignCast(raw));
            const effects = try overview_view.step(&fixture.overview, .{ .conversed = event });
            if (effects.remember_chat) |confirmed| {
                try std.testing.expect(fixture.remembered == null);
                fixture.remembered = confirmed;
            }
            return effects.intent_admission;
        }
        fn configure(_: std.process.Init, _: client.ReadContext, store: []const u8, _: []const u8, attempt: reads.ConfigureAttempt) !@import("configure_outcome.zig").Completion {
            const default_effort: EffortEdit = switch (attempt) {
                .edit => |edit| switch (edit) {
                    .model, .effort => .keep,
                    else => return error.TestUnexpectedResult,
                },
                .slash => |line| edit: {
                    try std.testing.expectEqualStrings("/effort high", line);
                    break :edit .{ .set = .high };
                },
            };
            return .{ .outcome = .{ .accepted = .{ .store = try .from(store), .choice = .{ .connection = @import("connection_name.zig").Name.parse("codex").?, .model = try .from("gpt-5.5"), .effort = .high } } }, .default_effort = default_effort };
        }
        pub fn run(fixture: *@This(), _: *Host, dir: std.Io.Dir, store: []const u8) !void {
            inline for (cases) |case| for ([_]bool{ true, false }) |departing| {
                const storage: *overview_view.Storage = try .create(std.testing.allocator);
                defer storage.destroy(std.testing.allocator);
                fixture.overview.init(storage, .{ .home = "/home" });
                const held = try HeldFrontend.createWithDrafts("k7m2qx", null);
                defer held.destroy();
                const self = &held.self;
                self.store = store;
                self.files.inspection = try dir.createFile(std.testing.io, "configure-view", .{ .read = true });
                defer self.files.inspection.close(std.testing.io);
                self.files.scratch = try dir.createFile(std.testing.io, "configure-facts", .{ .read = true });
                defer self.files.scratch.close(std.testing.io);
                try captureInfo(held, "Existing chat");
                self.line.provider = .parse("codex");
                self.app_hooks.context = fixture;
                self.app_hooks.configure = configure;
                self.app_hooks.defaults_revision = revision;
                self.lender = quiet_overview;
                self.lender.context = fixture;
                self.lender.step = step;
                if (@hasField(@TypeOf(case), "edit")) {
                    const backend = self.infoBackend();
                    try backend.configure(backend.context, case.edit);
                } else {
                    try held.keys(case.slash);
                    var ctx = held.context();
                    try self.runLine(&ctx);
                }
                if (self.pending.edit() != null) try self.startQueuedEdit() else try self.startQueuedCommand();
                try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(2)), self, struct {
                    fn done(frontend: *Self) !bool {
                        return frontend.reader.completed();
                    }
                }.done);
                if (departing) {
                    self.stop();
                    try std.testing.expect(try self.settleDeparture(.detached, {}).end == .detached);
                } else try self.settleReader();
                const confirmed = fixture.remembered orelse return error.MissingConfirmedChoice;
                try std.testing.expectEqual(@as(?u64, 14), confirmed.revision);
                try std.testing.expectEqualStrings(store, confirmed.accepted.store.slice());
                try std.testing.expectEqualStrings("codex", confirmed.accepted.choice.connection.slice());
                try std.testing.expectEqualStrings("gpt-5.5", confirmed.accepted.choice.model.slice());
                try std.testing.expectEqual(@as(?model_capability.ReasoningEffort, .high), confirmed.accepted.choice.effort);
                try std.testing.expectEqualDeep(case.default_effort, confirmed.default_effort);
                fixture.remembered = null;
            };
        }
    };
    var host: Host = .{};
    var fixture: Test = .{};
    try wire.withHost(&host, &fixture);
}

test "chat info retains Session detach keys with full-page and standalone choices and preserves the hidden draft" {
    const Shown = enum { panel, panel_choice, standalone };
    for (std.enums.values(Shown)) |shown| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        try captureInfo(held, "Fix retry deadline");
        try held.keys("kept draft");
        if (shown == .standalone) {
            var ctx = held.context();
            try held.self.footerClick(&ctx, .effort);
            try std.testing.expect(held.self.app_info.standaloneOpen());
        } else try held.clickStatus();
        _ = try held.draw();
        if (shown == .panel_choice) {
            held.self.app_info.panel.cursor.selected = 0;
            try held.keys("\r");
            try std.testing.expect(held.self.app_info.hasChoice());
        }
        try held.keys("\x03");
        try std.testing.expectEqual(@as(?Outcome, .detached), held.left);
        try std.testing.expectEqualStrings("kept draft", held.self.input.composition().bytes);
        try std.testing.expect(held.self.submission.core.intent == null);
    }
}

test "chat info retains the Session stop binding in full-page and standalone choices" {
    for ([_][]const u8{"\x18"}) |bytes| for ([_]bool{ false, true }) |standalone| {
        const held = try HeldFrontend.createWithDrafts("k7m2qx", null);
        defer held.destroy();
        var overview: ArchiveOverview = .{ .state = undefined };
        try overview.init();
        defer overview.deinit();
        held.self.lender = overview.lender();
        held.self.chat.live.work.state = .{ .working = .{ .since = 1 } };
        held.self.chat.live.work.actions.stop = true;
        try captureInfo(held, "Fix retry deadline");
        try held.keys("kept draft");
        if (standalone) {
            var ctx = held.context();
            try held.self.footerClick(&ctx, .effort);
            try held.keys("ignored\x1b[200~paste\t\r\x1b[201~");
        } else {
            try held.clickStatus();
            _ = try held.draw();
            try held.keys("\r");
        }
        try held.keys(bytes);
        try std.testing.expectEqual(@as(usize, 1), overview.stops + overview.archives);
        try std.testing.expect((held.self.panel.open or held.self.app_info.standaloneOpen()) and held.self.app_info.hasChoice());
        try std.testing.expectEqualStrings("kept draft", held.self.input.composition().bytes);
        try std.testing.expect(held.self.submission.core.intent == null);
    };
}

test "chat info typed configure supersedes every cancellable read without making cancellation fatal" {
    const Configure = struct {
        var calls: usize = 0;
        fn run(_: std.process.Init, _: client.ReadContext, _: []const u8, _: []const u8, attempt: reads.ConfigureAttempt) !@import("configure_outcome.zig").Completion {
            try std.testing.expectEqual(ChatInfo.Edit{ .permission = .ask }, attempt.edit);
            calls += 1;
            return .{ .outcome = .rejected };
        }
        fn settled(self: *Self) !bool {
            _ = try self.update(.allow_margin);
            return self.reader.thread == null and !self.inspectionQueued() and !self.chat.status().inspecting;
        }
    };
    for ([_]ReadPhase{ .activity, .permission, .fill }) |phase| {
        errdefer std.debug.print("superseded read: {s}\n", .{@tagName(phase)});
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        try captureInfo(held, "Fix retry deadline");
        self.files.inspection = try held.tmp.dir.createFile(std.testing.io, "configure-cancel", .{ .read = true });
        defer self.files.inspection.close(std.testing.io);
        self.app_hooks.configure = Configure.run;
        Configure.calls = 0;
        try self.launchWith(self.freeze(readOf(self, phase)), CancelledRead.cancelled);
        const backend = self.infoBackend();
        try backend.configure(backend.context, .{ .permission = .ask });
        try std.testing.expect(self.pending.command() == null);
        try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), self, Configure.settled);
        try std.testing.expectEqual(@as(usize, 1), Configure.calls);
        try std.testing.expectEqual(.failed, self.panel.saveEffect());
        try std.testing.expect(self.presence == .here and held.left == null);
        try std.testing.expect(self.submission.core.intent == null);
    }
}

test "repair details rewrite from byte zero on first repeated and changed held failures" {
    const Entry = enum { owner, details_control };
    const long_page = comptime page: {
        const line = "Changed environment guidance. Shorten these variables before recovery.\n";
        var bytes: [line.len * 80]u8 = undefined;
        for (0..80) |i| @memcpy(bytes[i * line.len ..][0..line.len], line);
        break :page bytes;
    };
    const cases = [_]struct { key: u8, state: Submission.State, page: ?[]const u8, body: []const u8, last_error: ?anyerror = null, error_line: []const u8 = "", replace_failure: bool = true }{
        .{ .key = 'K', .state = .not_started, .page = null, .body = "Publication/admission may be incomplete; ctrl+r retries this exact original." },
        .{ .key = 'K', .state = .not_started, .page = &long_page, .body = &long_page },
        .{ .key = 'K', .state = .rejected, .page = null, .body = "Submission rejected; /discard releases only this original, retaining the next draft.", .replace_failure = false },
    };
    for (std.enums.values(Entry)) |entry| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        self.files.details = try held.tmp.dir.createFile(std.testing.io, "repair-details", .{ .read = true });
        defer self.files.details.close(std.testing.io);
        const original = self.input.submitText("original message");
        self.submission.core.intent = .{ .message = original };
        try held.keys("kept draft\x1b[D");
        const cursor = self.input.composition().cursor;
        for (cases) |case| {
            self.submission.core.key = @splat(case.key);
            self.submission.core.progress.state = case.state;
            self.submission.core.last_error = case.last_error;
            if (case.replace_failure) self.holdFailure(.{ .too_large = case.page });
            const expected = try std.fmt.allocPrint(std.testing.allocator, "Original reserved request: {s}\n{s}\n{s}", .{ self.submission.core.key, case.body, case.error_line });
            defer std.testing.allocator.free(expected);
            const bytes = try std.testing.allocator.alloc(u8, expected.len);
            defer std.testing.allocator.free(bytes);
            for (0..2) |opening| {
                errdefer std.debug.print("repair entry={s}, key={c}, page_bytes={d}, opening={d}\n", .{ @tagName(entry), case.key, case.body.len, opening });
                switch (entry) {
                    .owner => try self.showSubmissionFailure(),
                    .details_control => try held.clickDetails(),
                }
                try std.testing.expectEqual(@as(u64, expected.len), (try self.files.details.stat(std.testing.io)).size);
                try std.testing.expectEqual(expected.len, try self.files.details.readPositionalAll(std.testing.io, bytes, 0));
                try std.testing.expectEqualStrings(expected, bytes);
                try std.testing.expectEqualStrings(expected, self.screen.browsing.text());
                try std.testing.expect(std.mem.indexOfScalar(u8, bytes, 0) == null);
                try std.testing.expectEqual(Screen.ViewKind.details, self.screen.view);
                try std.testing.expectEqualStrings("kept draft", self.input.composition().bytes);
                try std.testing.expectEqual(cursor, self.input.composition().cursor);
                try std.testing.expectEqualStrings("original message", try self.input.message(original));
            }
        }
    }
}

test "repair details own their page identity and one Escape returns without inheriting request rows" {
    const Prior = enum { requests_page, command_read };
    const Entry = enum { owner, details_control };
    const original_key = "01234567-89ab-4cde-8012-0123456789ab";
    for (std.enums.values(Prior)) |prior| for ([_][]const u8{ "", "kept draft" }) |draft| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        self.files.details = try held.tmp.dir.createFile(std.testing.io, "repair-details", .{ .read = true });
        defer self.files.details.close(std.testing.io);
        const requests = try held.tmp.dir.createFile(std.testing.io, "requests", .{ .read = true });
        defer requests.close(std.testing.io);
        try requests.writePositionalAll(std.testing.io, "Local recovery handles\n", 0);
        const message = self.input.submitText("exact original");
        self.submission.core.intent = .{ .message = message };
        self.submission.core.key = original_key.*;
        self.submission.core.progress.state = .unconfirmed;
        self.submission.core.last_error = error.RequestBindingMismatch;
        self.saved_requests.offer(.{ .nanoseconds = 1 }, "09:00", "22222222-89ab-4cde-8012-0123456789ab");
        self.chat.inspection.update(.{ .chose = if (prior == .requests_page) .requests else .command });
        const read_kind = self.chat.status().inspection;
        if (draft.len != 0) try held.keys(draft);
        const cursor = self.input.composition().cursor;
        for (std.enums.values(Entry)) |entry| {
            errdefer std.debug.print("repair close prior={s} draft={s} entry={s}\n", .{ @tagName(prior), draft, @tagName(entry) });
            if (prior == .requests_page) {
                _ = try self.screen.show(.{ .inspection = .{ .io = std.testing.io, .file = requests } });
                _ = try held.draw();
                if (draft.len == 0) try std.testing.expect(self.requestList() != null);
            }
            switch (entry) {
                .owner => try self.showSubmissionFailure(),
                .details_control => try held.clickDetails(),
            }
            try std.testing.expectEqualDeep(read_kind, self.chat.status().inspection);
            try std.testing.expect(self.requestList() == null);
            _ = try held.draw();
            try std.testing.expect(self.menu.shown == null);
            try held.keys("\x1b");
            try std.testing.expectEqual(Screen.ViewKind.feed, self.screen.view);
            try std.testing.expect(self.presence == .here and held.left == null);
            try std.testing.expectEqualStrings(draft, self.input.composition().bytes);
            try std.testing.expectEqual(cursor, self.input.composition().cursor);
            try std.testing.expectEqualStrings(original_key, &self.submission.core.key);
            try std.testing.expectEqualStrings("exact original", try self.input.message(message));
            try std.testing.expect(self.submission.core.intent != null and self.submission.core.retry == null);
            try std.testing.expect(self.pending.command() == null);
        }
    };
}

test "repair details keep explicit command cancellation and return to the adopted Action" {
    for ([_]bool{ false, true }) |action| {
        const held = try HeldFrontend.withEmptySkills();
        defer held.destroy();
        const self = &held.self;
        self.files.details = try held.tmp.dir.createFile(std.testing.io, "repair-details", .{ .read = true });
        defer self.files.details.close(std.testing.io);
        const action_file = if (action) try held.adopt(2) else null;
        defer if (action_file) |file| file.close(std.testing.io);
        self.submission.core.intent = .{ .message = self.input.submitText("exact original") };
        self.submission.core.progress.state = .unconfirmed;
        self.submission.core.key = "01234567-89ab-4cde-8012-0123456789ab".*;
        try self.showSubmissionFailure();
        if (!action) {
            try held.keys("/ef");
            _ = try held.draw();
            try std.testing.expectEqual(.drawn, self.menu.shown.?.seen);
            try held.keys("\x1b");
            try std.testing.expectEqual(Screen.ViewKind.details, self.screen.view);
            try std.testing.expectEqualStrings("", self.input.composition().bytes);
        }
        _ = try held.draw();
        try std.testing.expect(self.menu.shown == null);
        try held.keys("\x1b");
        try std.testing.expectEqual(if (action) Screen.ViewKind.action else Screen.ViewKind.feed, self.screen.view);
        try std.testing.expectEqual(action, self.app_consent.asking());
        try std.testing.expect(self.presence == .here and held.left == null);
        try std.testing.expectEqualStrings("exact original", try self.input.message(self.submission.core.intent.?.message));
        try std.testing.expect(self.submission.core.retry == null and self.pending.command() == null);
    }
}

test "chat info repair details never overwrite the active reader staging file" {
    const Staging = struct {
        var ready: std.atomic.Value(bool) = .init(false);
        const bytes = "staged feed and exact Configure diagnostics must survive";
        fn run(raw: *anyopaque, task: *Task) !void {
            const job: *Job = @ptrCast(@alignCast(raw));
            try job.env.files.inspection.writePositionalAll(task.io, bytes, 0);
            ready.store(true, .release);
            try test_poll.waitUntil(task.io, test_poll.after(task.io, .fromSeconds(10)), &task.cancellation.stopped, test_poll.isSet);
            return error.Cancelled;
        }
    };
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    self.files.inspection = try held.tmp.dir.createFile(std.testing.io, "active-staging", .{ .read = true });
    defer self.files.inspection.close(std.testing.io);
    self.files.details = try held.tmp.dir.createFile(std.testing.io, "original-details", .{ .read = true });
    defer self.files.details.close(std.testing.io);
    self.submission.core.intent = .{ .message = self.input.submitText("original message") };
    self.submission.core.progress.state = .not_started;
    self.submission.core.key = @splat('K');
    Staging.ready.store(false, .release);
    try self.launchWith(self.freeze(self.activityRead()), Staging.run);
    defer {
        self.reader.cancel();
        _ = self.joinReader();
    }
    try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(2)), &Staging.ready, test_poll.isSet);
    try self.showSubmissionFailure();
    try std.testing.expectEqual(Screen.ViewKind.details, self.screen.view);
    try std.testing.expect(std.mem.indexOf(u8, self.screen.browsing.text(), "Original reserved request: KKK") != null);
    var bytes: [128]u8 = undefined;
    const count = try self.files.inspection.readPositionalAll(std.testing.io, &bytes, 0);
    try std.testing.expectEqualStrings(Staging.bytes, bytes[0..count]);
    try std.testing.expect(self.reader.thread != null and !self.reader.completed());
}

test "chat input stays untinted and bottom anchored with fixed rules at 140 and 46 columns" {
    for ([_]vxfw.Size{ .{ .width = 140, .height = 40 }, .{ .width = 46, .height = 30 } }) |size| {
        for ([_]?overview_view.Rgb{ null, .{ 255, 255, 255 } }) |background| {
            for ([_]Caps.Depth{ .direct, .indexed, .none }) |depth| {
                for ([_][]const u8{ "", "first line\nsecond line\nthird line" }) |draft| {
                    for ([_]bool{ false, true }) |list_focused| {
                        const held = try HeldFrontend.create();
                        defer held.destroy();
                        held.size = .{ .width = size.width, .height = size.height };
                        held.root.size = size;
                        held.caps = .{ .background = background, .depth = depth };
                        try held.keys("\x1b[200~");
                        try held.keys(draft);
                        try held.keys("\x1b[201~");
                        try std.testing.expectEqualStrings(draft, held.self.input.composition().bytes);
                        held.root.input.area = if (list_focused) .list else .main;
                        const surface = try held.draw();
                        var rendered: vaxis.Screen = try .init(held.arena.allocator(), .{ .rows = size.height, .cols = size.width, .x_pixel = 0, .y_pixel = 0 });
                        try surface.render(.{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = size.width, .height = size.height, .screen = &rendered }, held.self.app_input.composer.widget());
                        const ink = style.of(held.caps, .{});
                        const plain = style.of(held.caps, .{ .colour = .quiet });
                        const lit = !list_focused;
                        const rows: u16 = if (draft.len == 0) 1 else 3;
                        const first = size.height - rows - 1;
                        const column = held.self.app_screen.column.?;
                        const left: u16 = column.x;
                        const right: u16 = column.x + column.width - 1;
                        try std.testing.expectEqualStrings(style.frame(held.caps, .top_left, lit).char.grapheme, rendered.readCell(left, first - 1).?.char.grapheme);
                        try std.testing.expectEqualStrings(style.frame(held.caps, .horizontal, lit).char.grapheme, rendered.readCell(left + 1, first - 1).?.char.grapheme);
                        try std.testing.expectEqualStrings(style.frame(held.caps, .top_right, lit).char.grapheme, rendered.readCell(right, first - 1).?.char.grapheme);
                        try std.testing.expectEqualStrings(style.frame(held.caps, .bottom_right, lit).char.grapheme, rendered.readCell(right, size.height - 1).?.char.grapheme);
                        for (first..first + rows) |row| {
                            try std.testing.expectEqualStrings(style.frame(held.caps, .vertical, lit).char.grapheme, rendered.readCell(left, @intCast(row)).?.char.grapheme);
                            try std.testing.expectEqualStrings(style.frame(held.caps, .vertical, lit).char.grapheme, rendered.readCell(right, @intCast(row)).?.char.grapheme);
                        }
                        try std.testing.expectEqual(style.frame(held.caps, .top_left, lit).style.fg, rendered.readCell(left, first - 1).?.style.fg);
                        try std.testing.expectEqual(style.frame(held.caps, .bottom_right, lit).style.fg, rendered.readCell(right, size.height - 1).?.style.fg);
                        if (!list_focused) {
                            try std.testing.expectEqual(@as(u16, size.height - 2), rendered.cursor.row);
                            try std.testing.expectEqual(vaxis.Cell.CursorShape.block_blink, rendered.cursor_shape);
                        }
                        for (0..size.width) |col| {
                            for (first - 1..size.height) |row| try std.testing.expectEqual(plain.bg, rendered.readCell(@intCast(col), @intCast(row)).?.style.bg);
                        }
                        const first_text = rendered.readCell(left + 2, first).?;
                        if (draft.len != 0) {
                            try std.testing.expectEqual(ink.fg, first_text.style.fg);
                        } else {
                            try std.testing.expectEqualStrings(" ", first_text.char.grapheme);
                        }
                    }
                }
            }
        }
    }
}

test "chat info supplies the one bottom footer after the input and both dividers" {
    for ([_]vxfw.Size{ .{ .width = 140, .height = 40 }, .{ .width = 46, .height = 30 } }) |size| for ([_]bool{ false, true }) |choice| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        held.size = .{ .width = size.width, .height = size.height };
        held.root.size = size;
        held.root.session = held.self.widget();
        held.root.session_keys = held.self.keyOwner();
        try captureInfo(held, "Fix retry deadline");
        try held.keys("kept draft");
        try held.clickStatus();
        _ = try held.draw();
        if (choice) {
            try held.keys("\x1b[B\x1b[B\x1b[B\r");
            try std.testing.expect(held.self.app_info.model_choice.state.active);
        }
        const surface = try held.draw();
        const base = surface.children[0].surface;
        const input = (try held.drawnInput(base));
        try std.testing.expectEqual(@as(usize, 2), input.surface.children.len);
        const footer = input.surface.children[1];
        try std.testing.expectEqual(@as(i17, size.height - 1), input.origin.row + footer.origin.row);
        try std.testing.expectEqual(@as(u16, 1), footer.surface.size.height);
        const panel = try held.drawnPanel(base);
        try std.testing.expectEqual(input.origin.row + 1, panel.origin.row);
        try std.testing.expectEqual(@as(i17, size.height - 2), panel.origin.row + panel.surface.size.height);
        const text = try held.shown();
        try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, text, "· info"));
        try std.testing.expect(std.mem.indexOf(u8, text, "alt+i info") == null);
        var rows = std.mem.splitScalar(u8, text, '\n');
        var row: usize = 0;
        var previous: []const u8 = "";
        while (rows.next()) |line| : (row += 1) {
            if (row == size.height - 1) {
                try std.testing.expect(std.mem.indexOf(u8, line, "Fix retry deadline") != null);
                try std.testing.expect(std.mem.indexOf(u8, line, "esc") != null);
                try std.testing.expectEqual(true, std.mem.endsWith(u8, std.mem.trimEnd(u8, line, " "), "╯"));
            } else if (row == size.height - 2) {
                try std.testing.expect(std.mem.indexOf(u8, line, "kept draft") != null);
            } else if (row == @as(usize, @intCast(input.origin.row))) {
                try std.testing.expectEqual(true, std.mem.endsWith(u8, std.mem.trimEnd(u8, line, " "), "╮"));
            }
            if (std.mem.indexOf(u8, line, "Rename     Archive") != null) {
                const inside = std.mem.trim(u8, previous, " ");
                try std.testing.expect(inside.len >= 2 * "│".len);
                try std.testing.expectEqual(true, std.mem.startsWith(u8, inside, "│"));
                try std.testing.expectEqual(true, std.mem.endsWith(u8, inside, "│"));
                try std.testing.expectEqualStrings("", std.mem.trim(u8, inside["│".len .. inside.len - "│".len], " "));
            }
            previous = line;
        }
        try held.keys("\x1b");
        if (choice) try held.keys("\x1b");
        try std.testing.expect(!held.self.panel.open);
        try std.testing.expect((try rowWith(held, "alt+i info")) == null);
        try std.testing.expectEqualStrings("kept draft", held.self.input.composition().bytes);
    };
}

test "App Session Escape closes drawn command list before leaving chat" {
    const held = try HeldFrontend.withEmptySkills();
    defer held.destroy();
    try held.frame();
    try held.keys("/ne");
    try held.frame();
    try std.testing.expectEqual(.drawn, held.self.menu.shown.?.seen);
    try held.keys("\x1b");
    try std.testing.expectEqual(@as(?Outcome, null), held.left);
    try std.testing.expect(held.root.session != null);
    try std.testing.expect(held.root.input.mainFocused());
    try std.testing.expectEqualStrings("", held.self.input.composition().bytes);
    try held.frame();
    try std.testing.expect(held.self.menu.current(held.self.menuSource()) == null);
    try held.keys("\x1b");
    try std.testing.expectEqual(@as(?Outcome, .returned), held.left);
}

test "App Session palette total budget stays between input rules and reserves feed rows" {
    const Find = struct {
        fn widget(surface: vxfw.Surface, target: vxfw.Widget) ?vxfw.SubSurface {
            if (surface.widget.eql(target)) return .{ .origin = .{ .row = 0, .col = 0 }, .surface = surface };
            for (surface.children) |child| {
                var found = @This().widget(child.surface, target) orelse continue;
                found.origin.row += child.origin.row;
                found.origin.col += child.origin.col;
                return found;
            }
            return null;
        }
    };
    for ([_]struct { width: u16, height: u16, more: []const u8 }{
        .{ .width = 140, .height = 40, .more = "3 more" },
        .{ .width = 46, .height = 30, .more = "6 more" },
    }) |case| {
        const held = try HeldFrontend.withEmptySkills();
        defer held.destroy();
        held.size = .{ .width = case.width, .height = case.height };
        const before = try held.draw();
        const input_before = Find.widget(before, held.self.app_input.widget()).?;
        try held.keys("/");
        const opened = try held.draw();
        const input_open = Find.widget(opened, held.self.app_input.widget()).?;
        const panel = Find.widget(opened, held.self.app_palette.widget()).?;
        try std.testing.expect(input_open.origin.row < input_before.origin.row);
        try std.testing.expectEqual(input_before.origin.row + input_before.surface.size.height, input_open.origin.row + input_open.surface.size.height);
        const text = try held.shown();
        try std.testing.expect(std.mem.indexOf(u8, text, "/new") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "type to narrow") == null);

        var rendered: vaxis.Screen = try .init(held.arena.allocator(), .{ .rows = case.height, .cols = case.width, .x_pixel = 0, .y_pixel = 0 });
        try opened.render(.{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = case.width, .height = case.height, .screen = &rendered }, held.self.app_input.composer.widget());
        const ground = rendered.readCell(case.width - 1, case.height - 3).?.style.bg;
        const selected = style.of(held.caps, .{ .background = .selection });
        var last: std.Io.Writer.Allocating = .init(held.arena.allocator());
        for (0..panel.surface.size.height) |row| for (0..panel.surface.size.width) |col| {
            const cell = panel.surface.readCell(@intCast(col), @intCast(row));
            if (row == panel.surface.size.height - 1) try last.writer.writeAll(cell.char.grapheme);
            if (row == 0) {
                try std.testing.expectEqual(selected.bg, cell.style.bg);
                try std.testing.expectEqual(selected.reverse, cell.style.reverse);
            } else {
                try std.testing.expectEqual(ground, cell.style.bg);
                try std.testing.expect(!cell.style.reverse);
            }
            for ([_][]const u8{ "┌", "┐", "└", "┘", "│" }) |border|
                try std.testing.expect(!std.mem.eql(u8, border, cell.char.grapheme));
        };
        try std.testing.expectEqualStrings(case.more, std.mem.trim(u8, last.written(), " "));
        try held.keys("\x7f");
        const closed = try held.draw();
        const input_closed = Find.widget(closed, held.self.app_input.widget()).?;
        try std.testing.expectEqual(input_before.origin.row, input_closed.origin.row);
        try std.testing.expectEqual(input_before.surface.size.height, input_closed.surface.size.height);
        try std.testing.expect(Find.widget(closed, held.self.app_palette.widget()) == null);
        try std.testing.expectEqualStrings("", held.self.input.composition().bytes);
        try std.testing.expect(std.mem.indexOf(u8, try held.shown(), "/new") == null);
    }
    const held = try HeldFrontend.withEmptySkills();
    defer held.destroy();
    const before = try held.draw();
    const input_before = Find.widget(before, held.self.app_input.widget()).?;
    const feed_before = held.self.app_content.size;
    try held.keys("/");
    const after = try held.draw();
    try std.testing.expect(Find.widget(after, held.self.app_input.widget()).?.origin.row < input_before.origin.row);
    try std.testing.expect(held.self.app_content.size.height < feed_before.height);
    held.self.menu.shown.?.highlight = held.self.menu.shown.?.list.count - 1;
    for (1..49) |height| {
        held.size.height = @intCast(height);
        const surface = try held.draw();
        const input = Find.widget(surface, held.self.app_input.widget()).?;
        const panel = Find.widget(surface, held.self.app_palette.widget()).?;
        const limit = @max(1, height / 3 -| 1);
        try std.testing.expectEqual(limit, held.self.app_palette.max_height);
        try std.testing.expect(panel.surface.size.height <= limit);
        const composer = Find.widget(surface, held.self.app_input.composer.widget()).?;
        const rule: u16 = if (composer.surface.size.height >= 3) 1 else 0;
        try std.testing.expectEqual(input.origin.row + rule, panel.origin.row);
        if (panel.surface.size.height == 0) {
            try std.testing.expectEqual(@as(u16, 0), panel.surface.size.height);
            try std.testing.expectEqual(.hidden, held.self.menu.shown.?.seen);
        } else {
            try std.testing.expect(panel.surface.size.height > 0);
            try std.testing.expectEqual(.drawn, held.self.menu.shown.?.seen);
            const index = held.self.menu.shown.?.highlight - held.self.app_palette.first;
            const rect = held.self.app_palette.hover.targets[index];
            try std.testing.expect(panel.surface.readCell(@intCast(rect.col), @intCast(rect.row)).style.reverse);
        }
    }
}

test "App Session palette clicks follow Enter for command words options and values and retain hover across frames" {
    const Case = struct { draft: []const u8, word: []const u8, after: []const u8, queued: ?[]const u8 = null, notice: ?[]const u8 = null };
    for ([_]Case{
        .{ .draft = "/ef", .word = "effort ", .after = "/effort " },
        .{ .draft = "/effort ", .word = "low", .after = "", .queued = "/effort low" },
    }) |case| {
        errdefer std.debug.print("draft={s}, word={s}\n", .{ case.draft, case.word });
        const held = try HeldFrontend.withEmptySkills();
        defer held.destroy();
        try captureInfo(held, "Palette");
        held.self.line.read = .{ .revision = 1, .end = 1 };
        try held.self.line.model.set("gpt-5.5");
        try held.keys(case.draft);
        _ = try held.draw();
        const shown = if (held.self.menu.shown) |*shown| shown else return error.TestExpectedCommandList;
        const index = for (shown.list.shown(), 0..) |entry, index| {
            if (std.mem.eql(u8, case.word, entry.word)) break index;
        } else return error.TestExpectedRow;
        shown.highlight = @min(index + 1, shown.list.count - 1);
        const selected = shown.highlight;
        _ = try held.draw();
        const target = held.self.app_palette.hover.targets[index - held.self.app_palette.first];
        const row: i16 = @intCast(target.row);
        const widget_ = held.self.app_palette.widget();
        var events = held.context();
        try widget_.handleEvent(&events, .mouse_enter);
        try widget_.handleEvent(&events, .{ .mouse = .{ .col = 2, .row = row, .button = .none, .type = .motion, .mods = .{} } });
        _ = try held.draw();
        try std.testing.expect(held.self.app_palette.hover.pointing);
        const palette = try widget_.draw(.{ .arena = held.arena.allocator(), .cell_arena = held.arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 20 }, .cell_size = .{} });
        const cell = palette.readCell(2, @intCast(row));
        if (selected == index) try std.testing.expect(cell.style.reverse) else {
            try std.testing.expect(!cell.style.reverse);
            try std.testing.expectEqual(held.self.app_palette.hover_style.bg, cell.style.bg);
            try std.testing.expectEqual(held.self.app_palette.hover_style.ul_style, cell.style.ul_style);
            try std.testing.expect(palette.readCell(2, @intCast(held.self.app_palette.hover.targets[selected - held.self.app_palette.first].row)).style.reverse);
        }
        try std.testing.expectEqual(selected, held.self.menu.shown.?.highlight);
        try std.testing.expectEqualStrings(case.draft, held.self.input.composition().bytes);
        for (events.cmds.items) |command| try std.testing.expect(command != .request_focus);
        try widget_.handleEvent(&events, .mouse_leave);
        _ = try held.draw();
        try std.testing.expect(!held.self.app_palette.hover.pointing);
        if (selected != index) {
            const plain = try widget_.draw(.{ .arena = held.arena.allocator(), .cell_arena = held.arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 20 }, .cell_size = .{} });
            try std.testing.expect(!plain.readCell(2, @intCast(row)).style.reverse);
        }
        try widget_.handleEvent(&events, .{ .mouse = .{ .col = 2, .row = row, .button = .left, .type = .press, .mods = .{} } });
        try std.testing.expectEqualStrings(case.after, held.self.input.composition().bytes);
        if (case.queued) |expected| try std.testing.expectEqualStrings(expected, held.self.pending.command().?) else try std.testing.expectEqual(null, held.self.pending.command());
        if (case.notice) |expected| try say_text.expect(expected, held.self.notice.current(held.self.nowMs()).?);
        try std.testing.expect(held.self.submission.facts().view == null);
    }
}

test "App Session palette refuses clicks on stale drafts closed lists and during paste or approval" {
    const held = try HeldFrontend.withEmptySkills();
    defer held.destroy();
    try held.keys("/r");
    _ = try held.draw();
    const widget_ = held.self.app_palette.widget();
    var events = held.context();
    const target = held.self.app_palette.hover.targets[0];
    const click: vxfw.Event = .{ .mouse = .{ .col = @intCast(target.col), .row = @intCast(target.row), .button = .left, .type = .press, .mods = .{} } };
    try held.keys("en");
    try widget_.handleEvent(&events, click);
    try std.testing.expectEqualStrings("/ren", held.self.input.composition().bytes);
    try held.keys("\x1b[B\x1b[A");
    try widget_.handleEvent(&events, click);
    try std.testing.expectEqualStrings("/ren", held.self.input.composition().bytes);
    try std.testing.expectEqual(null, held.self.pending.command());
    _ = try held.draw();
    held.root.input.paste = .forwarding;
    events.consume_event = false;
    try held.root.widget().captureEvent(&events, click);
    try std.testing.expect(events.consume_event);
    try std.testing.expectEqualStrings("/ren", held.self.input.composition().bytes);
    held.root.input.paste = .idle;
    held.self.app_consent.apply(.{ .adopt = .{ .action = 41, .complete = true } });
    try widget_.handleEvent(&events, click);
    try std.testing.expectEqualStrings("/ren", held.self.input.composition().bytes);
    held.self.app_consent.apply(.withdraw);
    held.self.menu.shown.?.close();
    try widget_.handleEvent(&events, click);
    try std.testing.expectEqualStrings("/ren", held.self.input.composition().bytes);
    try std.testing.expectEqual(null, held.self.pending.command());
}

test "App Session rejected editor clicks retain Enter refusal effects" {
    const Case = struct { reason: keymap.Refusal, clears: bool, notice: []const u8 };
    const cases = [_]Case{
        .{ .reason = .invalid, .clears = true, .notice = "! Input rejected; nothing sent. Enter plain text or paste again." },
        .{ .reason = .overflow, .clears = true, .notice = "! input too long; nothing sent. Draft cleared. Enter a shorter message." },
        .{ .reason = .paste_overflow, .clears = false, .notice = "! Paste too long; draft unchanged." },
        .{ .reason = .edit_rejected, .clears = false, .notice = "! Input rejected; nothing sent. Enter plain text or paste again." },
    };
    for (cases) |case| for ([_]bool{ false, true }) |pointer| {
        const held = try HeldFrontend.withEmptySkills();
        defer held.destroy();
        const self = &held.self;
        _ = self.input.append("/eff");
        self.input.editor().rejected = case.reason;
        if (pointer) try held.click("/effort") else {
            _ = try held.draw();
            try held.keys("\r");
        }
        try std.testing.expectEqualStrings(if (case.clears) "" else "/eff", self.input.composition().bytes);
        try std.testing.expectEqualStrings(case.notice, try barShows(held));
        try std.testing.expect(self.pending.command() == null);
        try std.testing.expect(self.submission.core.intent == null);
    };
}

fn clickOtherRow(held: *HeldFrontend, label: []const u8, draft: []const u8) !void {
    const frame = try held.draw();
    const point = screenTextPoint(frame, label, 0, 0) orelse return error.MissingSlashRow;
    var ctx = held.context();
    try @import("testing/app_events.zig").mouse(&ctx, frame, .{ .col = point.col, .row = point.row, .button = .none, .type = .motion, .mods = .{} });
    const hovered = try held.draw();
    const screen = try held.renderScreen(hovered);
    try std.testing.expect(!screen.readCell(@intCast(point.col), @intCast(point.row)).?.style.reverse);
    try std.testing.expectEqualStrings(draft, held.self.input.composition().bytes);
    for (ctx.cmds.items) |command| try std.testing.expect(command != .request_focus);
    try held.clickAt(hovered, point);
}

test "App Session palette ignores replaced Requests and takes a newly drawn row with an empty draft" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    const older = "01234567-89ab-4cde-8012-0123456789ab";
    const newer = "01234567-89ab-4cde-8012-0123456789ac";
    held.screen.view = .inspection;
    held.self.chat.inspection.update(.{ .chose = .requests });
    held.self.saved_requests.offer(.{ .nanoseconds = 1 }, "09:00", older);
    const before = try held.draw();
    const original = screenTextPoint(before, older, 0, 0) orelse return error.MissingRequest;
    held.self.saved_requests.offer(.{ .nanoseconds = 2 }, "09:05", newer);
    try held.clickAt(before, original);
    try std.testing.expectEqual(null, held.self.pending.command());
    try clickOtherRow(held, older, "");
    try std.testing.expectEqualStrings("/result " ++ older, held.self.pending.command().?);
    try std.testing.expectEqualStrings("", held.self.input.composition().bytes);
}

test "Tab, Enter and a click on a drawn skill replace only the caret word without sending" {
    const entries = [_]skill_suggestions.Entry{
        .{ .name = "read", .description = "Read a file" },
        .{ .name = "recap", .description = "Summarise" },
        .{ .name = "review", .description = "Review a change" },
    };
    const Select = enum { tab, enter, click };
    for (std.enums.values(Select)) |select| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        defer _ = self.skills.reset();
        const ask = self.skills.next("", false).?;
        _ = self.skills.end(ask, .{ .answered = .{ .entries = &entries, .total = entries.len } }, "");
        try held.keys("please /re now\x1b[D\x1b[D\x1b[D\x1b[D");
        switch (select) {
            .tab, .enter => {
                try highlightSlash(held, "/review");
                try held.keys(if (select == .tab) "\t" else "\r");
            },
            .click => try clickOtherRow(held, "/review", "please /re now"),
        }
        try std.testing.expectEqualStrings("please /review now", self.input.composition().bytes);
        try std.testing.expectEqual("please /review".len, self.input.composition().cursor);
        try std.testing.expectEqual(null, self.pending.command());
        try std.testing.expectEqual(null, self.submission.facts().view);
    }
}

test "chat footer Tab focuses the model word without moving the draft, Enter opens its choice, and typing returns to the draft at its caret" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    try captureInfo(held, "Chat");
    self.line.read = .{ .revision = 1, .end = 1 };
    try self.line.model.set("gpt-5.5");
    try held.keys("kept draft\x1b[D\x1b[D");
    const cursor = self.input.composition().cursor;
    try held.frame();
    try held.keys("\t\t");
    try std.testing.expectEqual(session_chrome.FooterFocus.model, self.app_hooks.root.input().field);
    try std.testing.expectEqualStrings("kept draft", self.input.composition().bytes);
    try std.testing.expectEqual(cursor, self.input.composition().cursor);
    try held.keys("\r");
    try std.testing.expect(!self.panel.open and self.app_info.standaloneOpen() and self.app_info.model_choice.state.active);
    try std.testing.expectEqualStrings("kept draft", self.input.composition().bytes);
    try held.keys("\x1b");
    try std.testing.expect(!self.app_info.standaloneOpen());
    try std.testing.expectEqual(cursor, self.input.composition().cursor);
    try held.keys("\t!");
    try std.testing.expectEqual(session_chrome.FooterFocus.input, self.app_hooks.root.input().field);
    try std.testing.expectEqualStrings("kept dra!ft", self.input.composition().bytes);
}

test "chat footer drawn model and effort clicks configure only this Session after confirmation" {
    inline for ([_]session_chrome.FooterField{ .model, .effort }) |field| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        try captureInfo(held, "Chat");
        self.line.read = .{ .revision = 1, .end = 1 };
        try self.line.model.set("gpt-5.5");
        self.line.effort = .high;
        self.panel.status.pages[self.panel.status.shown.?].effort_override = true;
        try held.keys("draft\x1b[D");
        const cursor = self.input.composition().cursor;
        var ctx = held.context();
        try chromeClick(.{ .footer = field })(self, &ctx);
        try std.testing.expect(self.app_info.standaloneOpen() and !self.panel.open);
        try std.testing.expectEqualStrings("draft", self.input.composition().bytes);
        try std.testing.expectEqual(cursor, self.input.composition().cursor);
        try std.testing.expect(self.pending.edit() == null);
        if (field == .model) {
            try std.testing.expect(self.app_info.model_choice.state.active);
            try held.keys("gpt-5.5\r");
            try std.testing.expectEqualStrings("gpt-5.5", self.pending.edit().?.model);
        } else {
            try held.keys("\x1b[A\r");
            try std.testing.expectEqual(ChatInfo.Edit{ .effort = .medium }, self.pending.edit().?);
        }
        try std.testing.expectEqual(.configure, self.panel.saveEffect());
        try std.testing.expect(!self.app_info.standaloneOpen());
        try std.testing.expectEqualStrings("gpt-5.5", self.footerFacts().?.model);
        try std.testing.expectEqual(model_capability.ReasoningEffort.high, self.footerFacts().?.effort.?);
        self.panel.save = .failed;
        self.app_info.present(self.infoProps(self.nowMs()));
        try self.app_info.widget().handleEvent(&ctx, .tick);
        try std.testing.expect(self.app_info.standaloneOpen());
        try std.testing.expect(self.app_info.rows.notes[if (field == .model) @as(usize, 4) else 0] != null);
        try held.keys("\x1b");
        try std.testing.expect(!self.app_info.standaloneOpen());
        try std.testing.expectEqualStrings("draft", self.input.composition().bytes);
        try std.testing.expectEqual(cursor, self.input.composition().cursor);
    }
}

test "chat footer accepted effort preserves the meter during refresh" {
    for ([_]bool{ false, true }) |dismiss| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        try captureInfo(held, "Chat");
        self.line.read = .{ .revision = 1, .end = 1 };
        try self.line.model.set("gpt-5.5");
        self.line.effort = .high;
        self.panel.status.pages[self.panel.status.shown.?].effort_override = true;
        var ctx = held.context();
        try chromeClick(.{ .footer = .effort })(self, &ctx);
        try held.keys("\x1b[A\r");
        if (dismiss) {
            try held.keys("\x1b");
            try std.testing.expect(self.app_info.standaloneField() == null);
        }
        try std.testing.expectEqualStrings("gpt-5.5", self.footerFacts().?.model);
        try std.testing.expectEqual(model_capability.ReasoningEffort.high, self.footerFacts().?.effort.?);
        self.files.inspection = try held.tmp.dir.createFile(std.testing.io, "inspection", .{ .read = true });
        defer self.files.inspection.close(std.testing.io);
        try self.files.inspection.writePositionalAll(std.testing.io, "Rui: Configured.\n", 0);
        self.chat.inspection.update(.{ .chose = .command });
        self.job.request.read = readOf(self, .inspection);
        self.job.result.configure = .{ .outcome = .{ .accepted = null } };
        try self.finishConfigure(self.job.result.configure);
        try self.showInspection();
        try std.testing.expectEqual(.refreshing, self.panel.saveEffect());
        try std.testing.expectEqualStrings("gpt-5.5", self.footerFacts().?.model);
        try std.testing.expectEqual(model_capability.ReasoningEffort.high, self.footerFacts().?.effort.?);
        try std.testing.expect((try rowWith(held, "Configured.")) == null);
        self.toPanel(.message_sent);
        try std.testing.expectEqualStrings("Updating…", self.footerFacts().?.model);
        try std.testing.expect(self.footerFacts().?.effort == null);
        try std.testing.expect(self.panel.footerEdit());
    }
}

test "chat footer pending save retains the original choice owner when another word is clicked" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    try captureInfo(held, "Chat");
    var ctx = held.context();
    try chromeClick(.{ .footer = .effort })(self, &ctx);
    try std.testing.expect(self.app_info.standaloneOpen());
    try held.keys("\x1b[B\r");
    try std.testing.expectEqual(@as(?usize, 0), self.app_info.rows.saving);
    try std.testing.expectEqual(@as(?ChatInfo.Row, .effort), self.app_info.standaloneField());
    const edit = self.pending.edit().?;
    try chromeClick(.{ .footer = .model })(self, &ctx);
    try std.testing.expectEqual(@as(?usize, 0), self.app_info.rows.saving);
    try std.testing.expectEqual(@as(?ChatInfo.Row, .effort), self.app_info.standaloneField());
    try std.testing.expectEqualDeep(edit, self.pending.edit().?);
    self.panel.save = .failed;
    self.app_info.present(self.infoProps(self.nowMs()));
    try self.app_info.widget().handleEvent(&ctx, .tick);
    try std.testing.expect(self.app_info.standaloneOpen());
    try std.testing.expect(self.app_info.rows.notes[0] != null);
    try std.testing.expect(self.app_info.rows.notes[4] == null);
}

test "a deferred footer choice opens when the footer settles it, and Escape cancels it without touching the draft" {
    const Source = struct {
        ready: bool = false,
        fn snapshot(raw: *anyopaque) ModelChoice.Snapshot {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return .{ .ready = self.ready, .revision = 1 };
        }
    };
    for ([_]bool{ false, true }) |read_first| {
        const cancel = read_first;
        errdefer std.debug.print("read_first={}\n", .{read_first});
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        if (read_first) try captureInfo(held, "Chat");
        try held.keys("draft\x1b[D");
        const cursor = self.input.composition().cursor;
        var source: Source = .{ .ready = !read_first };
        self.lender = quiet_overview;
        self.lender.context = &source;
        self.lender.models = Source.snapshot;
        var ctx = held.context();
        try chromeClick(.{ .footer = .model })(self, &ctx);
        try self.openFooterChoice(&ctx);
        try std.testing.expectEqual(@as(?session_chrome.FooterField, .model), self.footer.pending);
        try std.testing.expect(self.panel.status.owed and !self.panel.open);
        try std.testing.expect(!self.app_info.standaloneOpen() and !self.app_info.model_choice.state.active);
        if (cancel) try held.keys("\x1b");
        if (!read_first) try captureInfo(held, "Chat");
        source.ready = true;
        try self.openFooterChoice(&ctx);
        try std.testing.expect(held.left == null);
        try std.testing.expectEqual(!cancel, self.app_info.standaloneOpen());
        try std.testing.expectEqual(!cancel, self.app_info.model_choice.state.active);
        try std.testing.expectEqual(@as(?session_chrome.FooterField, null), self.footer.pending);
        try std.testing.expectEqual(session_chrome.FooterFocus.input, self.app_hooks.root.input().field);
        try std.testing.expectEqualStrings("draft", self.input.composition().bytes);
        try std.testing.expectEqual(cursor, self.input.composition().cursor);
    }
}

test "chat footer enter pick hint clicks the existing choice without opening Chat Info" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    try captureInfo(held, "Chat");
    try held.keys("draft\x1b[D");
    const cursor = self.input.composition().cursor;
    var ctx = held.context();
    try chromeClick(.{ .footer = .effort })(self, &ctx);
    const low = for (self.app_info.panel.cursor.choice.?.list.labels, 0..) |label, index| {
        if (std.mem.eql(u8, label, "low")) break index;
    } else return error.TestExpectedLowChoice;
    for (0..self.app_info.panel.cursor.choice.?.list.labels.len) |_| {
        const selected = self.app_info.panel.cursor.choice.?.selected;
        if (selected == low) break;
        try held.keys(if (selected < low) "\x1b[B" else "\x1b[A");
    }
    try std.testing.expectEqual(low, self.app_info.panel.cursor.choice.?.selected);
    try chromeClick(.footer_pick)(self, &ctx);
    try std.testing.expectEqual(ChatInfo.Edit{ .effort = .low }, self.pending.edit().?);
    try std.testing.expectEqual(.configure, self.panel.saveEffect());
    try std.testing.expect(!self.panel.covers(self.app_info.standaloneOpen()));
    try std.testing.expectEqualStrings("draft", self.input.composition().bytes);
    try std.testing.expectEqual(cursor, self.input.composition().cursor);
    try chromeClick(.footer_pick)(self, &ctx);
    try std.testing.expect(!self.panel.open);
    try std.testing.expectEqual(ChatInfo.Edit{ .effort = .low }, self.pending.edit().?);
}

test "chat footer deferred model choice is cancelled by typing or a background click without losing input" {
    const Source = struct {
        ready: bool = false,
        fn snapshot(raw: *anyopaque) ModelChoice.Snapshot {
            return .{ .ready = @as(*@This(), @ptrCast(@alignCast(raw))).ready };
        }
    };
    for ([_]bool{ false, true }) |click| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        try captureInfo(held, "Chat");
        try held.keys("draft");
        var source: Source = .{};
        self.lender = quiet_overview;
        self.lender.context = &source;
        self.lender.models = Source.snapshot;
        var ctx = held.context();
        try self.footerClick(&ctx, .model);
        try std.testing.expectEqual(@as(?session_chrome.FooterField, .model), self.footer.pending);
        if (click) {
            held.size = .{ .width = 140, .height = 24 };
            const frame = try held.root.widget().draw(.{ .arena = held.arena.allocator(), .cell_arena = held.arena.allocator(), .min = .{}, .max = held.size, .cell_size = .{} });
            for ([_]vaxis.Mouse{
                .{ .row = 10, .col = 60, .button = .right, .type = .press, .mods = .{} },
                .{ .row = 10, .col = 60, .button = .left, .type = .press, .mods = .{ .alt = true } },
                .{ .row = 10, .col = 60, .button = .left, .type = .release, .mods = .{} },
            }) |mouse| {
                try @import("testing/app_events.zig").mouse(&ctx, frame, mouse);
                try std.testing.expectEqual(@as(?session_chrome.FooterField, .model), self.footer.pending);
            }
            try @import("testing/app_events.zig").mouse(&ctx, frame, .{ .row = 10, .col = 60, .button = .left, .type = .press, .mods = .{} });
            try std.testing.expectEqual(@import("app_input.zig").Target.input, @import("app_input.zig").currentFocus(held.root.input));
        } else try held.keys("!");
        try std.testing.expectEqual(@as(?session_chrome.FooterField, null), self.footer.pending);
        source.ready = true;
        try self.openFooterChoice(&ctx);
        try std.testing.expect(!self.app_info.standaloneOpen());
        try std.testing.expectEqualStrings(if (click) "draft" else "draft!", self.input.composition().bytes);
    }
}

test "clipboard read drops when focus leaves for a drawn model choice and returns before synchronization" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    try captureInfo(held, "Chat");
    self.line.read = .{ .revision = 1, .end = 1 };
    try self.line.model.set("gpt-5.5");
    try held.keys("kept draft");
    const frame = try held.root.widget().draw(.{ .arena = held.arena.allocator(), .cell_arena = held.arena.allocator(), .min = .{}, .max = held.size, .cell_size = .{} });
    const button = std.mem.indexOfScalar(@import("app_input.zig").Target, held.root.focus_frame.slice(), .model) orelse return error.TestExpectedModelButton;
    const rect = (held.root.pointer_regions[button] orelse return error.TestExpectedModelButton).bounds;
    var ctx = held.context();
    const root = held.root.widget();
    const generation = Root.clipboardGeneration(root) orelse return error.TestExpectedClipboardDestination;
    for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| try @import("testing/app_events.zig").mouse(&ctx, frame, .{
        .row = @intCast(rect.row),
        .col = @intCast(rect.col),
        .button = .left,
        .type = kind,
        .mods = .{},
    });
    try std.testing.expect(self.app_info.standaloneOpen());
    try held.deliver(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.escape } });
    try std.testing.expect(!self.app_info.standaloneOpen());
    var result: vxfw.clipboard.Result = .{ .generation = generation, .outcome = .{ .text = "x" } };
    try root.handleEvent(&ctx, .{ .clipboard_read = &result });
    try std.testing.expectEqualStrings("kept draft", self.input.composition().bytes);
}

test "chat footer facts and title follow the current line, never a cached inspection, and the effort control appears with the line's effort" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    try captureInfo(held, "Cached name");
    const cached = &self.panel.status.pages[self.panel.status.shown.?];
    try cached.model.set("cached-model");
    cached.effort = .high;
    self.line.read = .{ .revision = 1, .end = 1 };
    self.line.label = .{ .len = 0 };
    try self.line.label.?.set("Chat");
    try self.line.model.set("model");
    self.line.effort = .low;
    self.line.context = session_line.Context.atLeft(62);
    const facts = self.line.facts(self.home).?;
    try std.testing.expectEqualStrings("Chat", self.titleName());
    try std.testing.expectEqualStrings("model", facts.model);
    try std.testing.expectEqual(@as(?model_capability.ReasoningEffort, .low), facts.effort);
    try std.testing.expectEqual(@as(?u8, 62), if (facts.context) |reading| reading.left() else null);
    self.line.read = null;
    try std.testing.expect(self.line.facts(self.home) == null);
    try std.testing.expectEqualStrings(self.session, self.titleName());
    const focus = @import("app_input.zig");
    try held.frame();
    try std.testing.expect(std.mem.indexOfScalar(focus.Target, held.root.focus_frame.slice(), .effort) == null);
    self.line.read = .{ .revision = 4, .end = 1 };
    cached.effort = null;
    try held.frame();
    try std.testing.expect(std.mem.indexOfScalar(focus.Target, held.root.focus_frame.slice(), .effort) != null);
}

test "chat standalone footer close clicks match Escape and preserve admitted saves" {
    const Rejected = struct {
        fn configure(_: *anyopaque, _: ChatInfo.Edit) !void {
            return error.AccessDenied;
        }
    };
    const width: u16 = 46;
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    try captureInfo(held, "Chat");
    held.size = .{ .width = width, .height = 40 };
    try held.keys("kept draft\x1b[D");
    const cursor = self.input.composition().cursor;
    var ctx = held.context();
    for ([_]bool{ false, true }) |failed| {
        try self.app_info.openStandaloneChoice(&ctx, .effort);
        if (failed) {
            const configure = self.app_info.backend.configure;
            self.app_info.backend.configure = Rejected.configure;
            try self.app_info.standaloneWidget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.enter } });
            self.app_info.backend.configure = configure;
        }
        _ = try held.draw();
        const footer = try self.app_input.facts.draw(.{ .arena = held.arena.allocator(), .cell_arena = held.arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 1 }, .cell_size = .{} });
        const close = for (footer.children) |child| {
            if (child.surface.widget.eql(self.chrome.close.widget())) break child;
        } else return error.TestExpectedCloseTarget;
        try std.testing.expectEqual(@as(u16, 9), close.surface.size.width);
        try std.testing.expect(close.origin.col + close.surface.size.width <= width);
        var text: std.Io.Writer.Allocating = .init(held.arena.allocator());
        for (footer.buffer) |cell| try text.writer.writeAll(cell.char.grapheme);
        try std.testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, text.written(), " "), if (failed) "enter retry · esc close" else "enter pick · esc close"));
        for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| try @import("testing/app_events.zig").mouse(&ctx, footer, .{ .row = 0, .col = @intCast(close.origin.col), .button = .left, .mods = .{}, .type = kind });
        try std.testing.expect(!self.app_info.standaloneOpen() and !self.panel.open);
        try std.testing.expectEqual(session_chrome.FooterFocus.input, self.app_hooks.root.input().field);
        try std.testing.expectEqualStrings("kept draft", self.input.composition().bytes);
        try std.testing.expectEqual(cursor, self.input.composition().cursor);
        try std.testing.expect(self.pending.edit() == null);
        try self.app_info.openStandaloneChoice(&ctx, .effort);
        try held.keys("\x1b");
        try std.testing.expect(!self.app_info.standaloneOpen());
    }
    try self.app_info.openStandaloneChoice(&ctx, .effort);
    _ = try held.draw();
    const stale_footer = try self.app_input.facts.draw(.{ .arena = held.arena.allocator(), .cell_arena = held.arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 1 }, .cell_size = .{} });
    const close = for (stale_footer.children) |child| {
        if (child.surface.widget.eql(self.chrome.close.widget())) break child;
    } else return error.TestExpectedCloseTarget;
    const pick = for (stale_footer.children) |child| {
        if (child.surface.widget.eql(self.chrome.pick.widget())) break child;
    } else return error.TestExpectedPickTarget;
    for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| try @import("testing/app_events.zig").mouse(&ctx, stale_footer, .{ .row = 0, .col = @intCast(pick.origin.col), .button = .left, .mods = .{}, .type = kind });
    try std.testing.expect(!self.app_info.standaloneOpen());
    const pending = self.app_info.rows.saving;
    try std.testing.expect(pending != null);
    for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| try @import("testing/app_events.zig").mouse(&ctx, stale_footer, .{ .row = 0, .col = @intCast(close.origin.col), .button = .left, .mods = .{}, .type = kind });
    try std.testing.expect(self.app_info.standaloneField() == null);
    try std.testing.expectEqual(pending, self.app_info.rows.saving);
    try std.testing.expectEqualStrings("kept draft", self.input.composition().bytes);
    try std.testing.expectEqual(cursor, self.input.composition().cursor);
}

test "chat standalone choice closes through every real screen ending and leaves the draft usable" {
    const Fault = struct {
        fn close(raw: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            self.closePresentation();
        }
    };
    for (std.enums.values(session_chrome.StandaloneCases.Ending)) |ending| {
        errdefer std.debug.print("Chat ending {s}\n", .{@tagName(ending)});
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        try captureInfo(held, "Chat");
        held.root.main_presentation = .{ .context = self, .close = Fault.close };
        try held.keys("kept draft");
        const cursor = self.input.composition().cursor;
        var ctx = held.context();
        try self.app_info.openStandaloneChoice(&ctx, .model);
        _ = try held.draw();
        const footer = try self.app_input.facts.draw(.{ .arena = held.arena.allocator(), .cell_arena = held.arena.allocator(), .min = .{}, .max = .{ .width = 46, .height = 1 }, .cell_size = .{} });
        const close = for (footer.children) |child| {
            if (child.surface.widget.eql(self.chrome.close.widget())) break child;
        } else return error.TestExpectedCloseTarget;
        try std.testing.expect(self.app_info.standaloneOpen());
        switch (ending) {
            .escape => try held.keys("\x1b"),
            .close_click => for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| try @import("testing/app_events.zig").mouse(&ctx, footer, .{ .row = 0, .col = @intCast(close.origin.col), .button = .left, .mods = .{}, .type = kind }),
            .navigate => {
                try held.root.openSettings(&ctx);
                try std.testing.expect(!self.app_info.standaloneOpen() and self.app_info.standaloneField() == null);
                try held.root.showMain(&ctx);
            },
            .refresh => self.app_info.refresh(),
        }
        try std.testing.expect(!self.app_info.standaloneOpen());
        try std.testing.expect(self.app_info.standaloneField() == null);
        try held.keys("!");
        try std.testing.expectEqualStrings("kept draft!", self.input.composition().bytes);
        try std.testing.expectEqual(cursor, self.input.composition().cursor - 1);
    }
}

test "chat standalone accepted departure ends presentation before handing back an intact draft" {
    var drafts: session_drafts.Drafts = .{};
    defer drafts.deinit(std.testing.allocator);
    const held = try HeldFrontend.createWithDrafts("aaaaaa", &drafts);
    defer held.destroy();
    const self = &held.self;
    try captureInfo(held, "Chat");
    try held.keys("kept draft");
    var ctx = held.context();
    try self.app_info.openStandaloneChoice(&ctx, .effort);
    try self.app_info.standaloneWidget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.enter } });
    const admitted = self.app_info.rows.saving;
    try std.testing.expect(admitted != null);
    try held.keys("\x03");
    try std.testing.expectEqual(@as(?Outcome, .detached), held.left);
    try std.testing.expect(self.app_info.standaloneField() == null);
    try std.testing.expectEqual(admitted, self.app_info.rows.saving);
    try std.testing.expect(self.footer.pending == null);
    try std.testing.expectEqualStrings("kept draft", self.input.composition().bytes);
    const saved = drafts.take(std.testing.allocator, "aaaaaa").?;
    defer saved.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("kept draft", saved.snapshot.bytes);
}

test "FeedView code copy confirms the clicked message only after the clipboard accepts it" {
    const t = std.testing;
    const held = try HeldFrontend.create();
    defer held.destroy();
    held.caps.unicode = false;
    const self = &held.self;
    var buffer: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try out.writeAll(TerminalText.body_on ++ TerminalText.full_width_on);
    try (TerminalText.CodeHeader{ .line = 0, .language = "zig" }).write(&out);
    try out.writeAll("return 1;\n" ++ TerminalText.full_width_off ++ TerminalText.body_off);
    for (0..2) |index| {
        try seedFeed(held.screen, out.buffered());
        held.screen.feed.entries[index].has_source = true;
    }
    const frame = try held.draw();
    const at = screenTextPoint(frame, "copy", 0, 0) orelse return error.MissingCodeAction;
    var ctx = held.context();
    for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| try @import("testing/app_events.zig").mouse(&ctx, frame, .{ .col = at.col, .row = at.row, .button = .left, .type = kind, .mods = .{} });
    const message = self.pending.takeCopy() orelse return error.MissingMessageCopy;
    try t.expectEqualDeep(held.screen.feed.entries[0].key, message.key);
    try t.expectEqual(0, message.code_line.?);
    self.job.request.read = .{ .inspection = .{ .copy_message = message } };
    self.job.result.copied = .{ .clipboard = .{ .start = 0, .length = 10 } };
    try t.expectError(error.UnexpectedCopy, self.showCopy(.other));
    try t.expectEqual(at, screenTextPoint(try held.draw(), "copy", 0, 0).?);
    self.app_hooks.copy = struct {
        fn take(_: *anyopaque, _: std.Io.File, _: u64, _: u64) !void {}
    }.take;
    try self.showCopy(.other);
    const accepted = try held.draw();
    try t.expectEqual(at, screenTextPoint(accepted, "sent", 0, 0).?);
    try t.expect(screenTextPoint(accepted, "copy", 0, 0).?.row > at.row);
}

test "whole message source cannot overwrite a newer drag selection" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    self.app_hooks.copy = struct {
        fn unexpected(_: *anyopaque, _: std.Io.File, _: u64, _: u64) !void {
            return error.StaleCopy;
        }
    }.unexpected;
    self.job.request.read = .{ .inspection = .{ .copy_message = .{ .key = .{ .position = 1 }, .tiles = false } } };
    self.job.result.copied = .{ .clipboard = .{ .start = 0, .length = 1 } };
    self.app_content.selection_revision += 1;
    try self.showCopy(.other);
}

test "App Session copy button feedback follows only its own clipboard completion and refusal" {
    const Copies = struct {
        var result: reads.Copied = .no_answer;
        fn read(raw: *anyopaque, _: *Task) !void {
            const job: *Job = @ptrCast(@alignCast(raw));
            job.result.copied = result;
        }
        fn take(_: *anyopaque, _: std.Io.File, _: u64, _: u64) !void {}
        fn refuse(_: *anyopaque, _: std.Io.File, _: u64, _: u64) !void {
            return error.AccessDenied;
        }
        fn run(self: *Self, copy: reads.Copy, effect: @TypeOf(self.panel.saveEffect()), copied: reads.Copied) !void {
            self.chat.inspection.update(.{ .chose = .{ .copy = copy } });
            self.panel.save = effect;
            result = copied;
            try self.launchWith(self.freeze(.{ .inspection = .{ .copy_answer = copy } }), read);
            self.chat.inspection.update(.launched);
            try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(2)), self, struct {
                fn done(frontend: *Self) !bool {
                    return frontend.reader.completed();
                }
            }.done);
            try self.settleReader();
        }
    };
    const clipboard: reads.Copied = .{ .clipboard = .{ .start = 0, .length = 0 } };
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    self.app_hooks.copy = Copies.take;
    try Copies.run(self, .answer, .copy, clipboard);
    try std.testing.expectEqual(.saved, self.panel.saveEffect());
    try std.testing.expect(self.infoProps(self.nowMs()).copied);
    self.notice.update(.dismiss);
    try std.testing.expect(!self.infoProps(self.nowMs()).copied);

    for ([_]@TypeOf(self.panel.saveEffect()){ .idle, .saved }) |before| {
        for ([_]reads.Copy{.code}) |copy| {
            if (before == .saved) try Copies.run(self, .answer, .copy, clipboard);
            try Copies.run(self, copy, before, clipboard);
            try say_text.expect("Sent to clipboard", self.notice.current(self.nowMs()).?);
            try std.testing.expectEqual(before, self.panel.saveEffect());
            try std.testing.expect(!self.infoProps(self.nowMs()).copied);
        }
    }

    try Copies.run(self, .answer, .copy, .no_answer);
    try std.testing.expectEqual(.failed, self.panel.saveEffect());
    try std.testing.expect(!self.infoProps(self.nowMs()).copied);

    self.app_hooks.copy = Copies.refuse;
    try std.testing.expectError(error.AccessDenied, Copies.run(self, .code, .saved, clipboard));
    try std.testing.expectEqual(.saved, self.panel.saveEffect());
    try std.testing.expectError(error.AccessDenied, Copies.run(self, .answer, .copy, clipboard));
    try std.testing.expectEqual(.failed, self.panel.saveEffect());
    try std.testing.expect(!self.infoProps(self.nowMs()).copied);
}

test "App Session Left at the draft's start focuses the list in both layouts, while Esc leaves only an empty draft" {
    const Key = enum { left, escape };
    for ([_]struct { width: u16, draft: struct { bytes: []const u8, cursor: usize }, key: Key }{
        .{ .width = 140, .draft = .{ .bytes = "draft", .cursor = 0 }, .key = .left },
        .{ .width = 46, .draft = .{ .bytes = "", .cursor = 0 }, .key = .left },
        .{ .width = 46, .draft = .{ .bytes = "", .cursor = 0 }, .key = .escape },
        .{ .width = 46, .draft = .{ .bytes = "draft", .cursor = 5 }, .key = .left },
    }) |case| {
        const width = case.width;
        const draft = case.draft;
        const key = case.key;
        errdefer std.debug.print("width={d} draft='{s}'@{d} key={s}\n", .{ width, draft.bytes, draft.cursor, @tagName(key) });
        const held = try HeldFrontend.create();
        defer held.destroy();
        held.size = .{ .width = width, .height = 30 };
        held.root.size = .{ .width = width, .height = 30 };
        _ = try held.draw();
        _ = held.self.input.append(draft.bytes);
        held.self.input.editor().setCursor(draft.cursor);
        try held.keys(switch (key) {
            .left => "\x1b[D",
            .escape => "\x1b",
        });
        const empty = draft.bytes.len == 0;
        const at_start = key == .left and draft.cursor == 0;
        const to_list = at_start;
        try std.testing.expectEqual(to_list, held.root.input.listFocused());
        if (to_list) {
            try std.testing.expectEqual(@as(?Outcome, null), held.left);
            _ = try held.draw();
            try std.testing.expect(!try composerShowsCaret(held.arena.allocator(), &held.self.app_input.composer, held.size.width.?));
            try std.testing.expect(held.root.session != null);
        } else if (empty) {
            try std.testing.expectEqual(@as(?Outcome, .returned), held.left);
        } else {
            try std.testing.expectEqual(@as(?Outcome, null), held.left);
            try std.testing.expectEqualStrings(draft.bytes, held.self.input.composition().bytes);
            try std.testing.expectEqual(if (key == .left and !at_start) draft.cursor - 1 else draft.cursor, held.self.input.composition().cursor);
        }
    }
}

test "empty chat footer folder comes from current line with frontend home" {
    var self: Self = undefined;
    self.home = "/home/u";
    self.session = "ref";
    self.hint.update(.unavailable);
    self.line = .{ .read = .{ .revision = 1, .end = 0 } };
    try self.line.model.set("gpt-6.1-sol");
    self.line.effort = .low;
    self.line.folder = .{};
    try self.line.folder.?.set("/home/u/code/rui");
    for ([_]usize{ 46, 140 }) |width| {
        var buffer: [session_chrome.facts_bytes]u8 = undefined;
        try std.testing.expectEqualStrings("gpt-6.1-sol · low", session_chrome.factsRow(&buffer, self.line.facts(self.home), null, width, .unicode, .unicode));
        var right: [session_chrome.facts_right_bytes]u8 = undefined;
        try std.testing.expectEqualStrings("~/code/rui", session_chrome.factsRight(&right, self.line.facts(self.home)).?);
    }
    self.line.folder = null;
    try std.testing.expect(self.line.facts(self.home).?.folder == null);
    self.line.read = null;
    try std.testing.expect(self.line.facts(self.home) == null);
}

test "empty chat composer placeholder follows current no-message facts" {
    var fixture: ChromeFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    fixture.self.line.read = .{ .revision = 1, .end = 0 };
    for ([_]u16{ 46, 140 }) |width| {
        const ctx: vxfw.DrawContext = .{ .arena = fixture.arena.allocator(), .cell_arena = fixture.arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 24 }, .cell_size = .{} };
        _ = try fixture.widget.draw(ctx);
        const shown = try composerPromptRow(fixture.arena.allocator(), &fixture.self.app_input.composer, width);
        try std.testing.expect(std.mem.indexOf(u8, shown, "What shall we work on?") != null);
        fixture.self.line.first = .{ .position = 1, .content = .unavailable };
        _ = try fixture.widget.draw(ctx);
        const hidden = try composerPromptRow(fixture.arena.allocator(), &fixture.self.app_input.composer, width);
        try std.testing.expect(std.mem.indexOf(u8, hidden, "What shall we work on?") == null);
        fixture.self.line.first = null;
    }
    fixture.self.line.read = null;
    _ = try fixture.draw();
    const bare = try composerPromptRow(fixture.arena.allocator(), &fixture.self.app_input.composer, 140);
    try std.testing.expect(std.mem.indexOf(u8, bare, "What shall we work on?") == null);
}

test "App Session Tab projection visits only drawn input and chrome controls at both widths" {
    const focus = @import("app_input.zig");
    for ([_]u16{ 46, 140 }) |width| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        held.size = .{ .width = width, .height = 30 };
        try captureInfo(held, "Chat");
        held.self.line.read = .{ .revision = 1, .end = 0 };
        try held.self.line.model.set("gpt-5.5");
        held.self.line.effort = .high;
        held.self.hint.update(.unavailable);
        held.self.line.folder = .{};
        try held.self.line.folder.?.set("/work");
        _ = held.self.input.append("draft");
        const ctx: vxfw.DrawContext = .{ .arena = held.arena.allocator(), .cell_arena = held.arena.allocator(), .min = .{}, .max = held.size, .cell_size = .{} };
        _ = try held.root.widget().draw(ctx);
        const order = try held.arena.allocator().dupe(focus.Target, held.root.focus_frame.slice());
        try std.testing.expect(std.mem.indexOfScalar(focus.Target, order, .input) != null);
        try std.testing.expect(std.mem.indexOfScalar(focus.Target, order, .model) != null);
        try std.testing.expectEqual(width == 46, std.mem.indexOfScalar(focus.Target, order, .back) != null);
        for ([_]bool{ false, true }) |reverse| {
            held.root.input.area = .main;
            held.root.input.field = .input;
            var index = std.mem.indexOfScalar(focus.Target, order, .input).?;
            for (0..order.len) |_| {
                try held.keys(if (reverse) "\x1b[Z" else "\t");
                index = (index + (if (reverse) order.len - 1 else @as(usize, 1))) % order.len;
                try std.testing.expectEqual(order[index], focus.currentFocus(held.root.input));
                _ = try held.root.widget().draw(ctx);
                try std.testing.expectEqual(order[index] == .input, try composerShowsCaret(held.arena.allocator(), &held.self.app_input.composer, held.size.width.?));
                try std.testing.expectEqualStrings("draft", held.self.input.composition().bytes);
            }
        }
        var events = held.context();
        try chromeClick(.status)(&held.self, &events);
        _ = try held.root.widget().draw(ctx);
        try std.testing.expect(held.root.focus_frame.modal);
        const selected = held.self.app_info.panel.cursor.selected;
        try held.keys("\t");
        try std.testing.expect(selected != held.self.app_info.panel.cursor.selected);
        try held.keys("\x1b[Z");
        try std.testing.expectEqual(selected, held.self.app_info.panel.cursor.selected);
        try std.testing.expectEqualStrings("draft", held.self.input.composition().bytes);
    }
}

test "App Session composer click recovers submission from every drawn focus target at both widths" {
    const focus = @import("app_input.zig");
    const Pointer = @import("testing/app_events.zig");
    const Locate = struct {
        const Point = struct { row: i16, col: i16 };

        fn composer(surface: vxfw.Surface, widget_: vxfw.Widget) ?Point {
            if (surface.widget.eql(widget_)) return .{ .row = 0, .col = 0 };
            for (surface.children) |child| {
                if (composer(child.surface, widget_)) |point| return .{
                    .row = point.row + @as(i16, @intCast(child.origin.row)),
                    .col = point.col + @as(i16, @intCast(child.origin.col)),
                };
            }
            return null;
        }
    };
    for ([_]u16{ 46, 140 }) |width| {
        var visited: focus.Frame = .{};
        for (std.enums.values(focus.Target)) |target| {
            const held = try HeldFrontend.create();
            defer held.destroy();
            var list_text: vxfw.Text = .{ .text = "Session list" };
            held.root.list = list_text.widget();
            held.size = .{ .width = width, .height = 30 };
            try captureInfo(held, "Chat");
            held.self.line.read = .{ .revision = 1, .end = 0 };
            try held.self.line.model.set("gpt-5.5");
            held.self.line.effort = .high;
            held.self.hint.update(.unavailable);
            held.self.line.folder = .{};
            try held.self.line.folder.?.set("/work");
            _ = held.self.input.append("click recovered draft");
            const draw_ctx: vxfw.DrawContext = .{ .arena = held.arena.allocator(), .cell_arena = held.arena.allocator(), .min = .{}, .max = held.size, .cell_size = .{} };
            _ = try held.root.widget().draw(draw_ctx);
            const order = held.root.focus_frame.slice();
            const input_index = std.mem.indexOfScalar(focus.Target, order, .input).?;
            const model_index = std.mem.indexOfScalar(focus.Target, order, .model).?;
            const effort_index = std.mem.indexOfScalar(focus.Target, order, .effort).?;
            try std.testing.expect(input_index < model_index and model_index < effort_index);
            try std.testing.expect(std.mem.indexOfScalar(focus.Target, order, .info) == null);
            if (width == 46) {
                const back_index = std.mem.indexOfScalar(focus.Target, order, .back).?;
                try std.testing.expect(input_index < back_index and back_index < model_index);
            } else {
                const list_index = std.mem.indexOfScalar(focus.Target, order, .list).?;
                try std.testing.expect(list_index < input_index);
            }
            const drawn = std.mem.indexOfScalar(focus.Target, order, target) != null;
            if (drawn) {
                visited.append(target);
                var steps: usize = 0;
                while (focus.currentFocus(held.root.input) != target) : (steps += 1) {
                    try std.testing.expect(steps < held.root.focus_frame.len);
                    try held.keys("\t");
                }
            }
            const frame = try held.root.widget().draw(draw_ctx);
            if (!drawn) {
                switch (target) {
                    .list => held.root.input.area = .list,
                    .settings_row => held.root.input.area = .settings_row,
                    .input, .model, .effort => return error.TestUnexpectedResult,
                    else => held.root.input.area = .{ .button = target },
                }
            }
            try std.testing.expectEqual(target, focus.currentFocus(held.root.input));
            const at = Locate.composer(frame, held.self.app_input.composer.widget()) orelse return error.TestUnexpectedResult;
            var ctx = held.context();
            for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| {
                try Pointer.mouse(&ctx, frame, .{ .row = at.row, .col = at.col, .button = .left, .type = kind, .mods = .{} });
            }
            try std.testing.expectEqual(focus.Target.input, focus.currentFocus(held.root.input));
            try std.testing.expectEqualStrings("click recovered draft", held.self.input.composition().bytes);
            try std.testing.expect(held.self.submission.core.intent == null);
            _ = try held.root.widget().draw(draw_ctx);
            try std.testing.expect(try composerShowsCaret(held.arena.allocator(), &held.self.app_input.composer, held.size.width.?));
            try held.keys("\r");
            try std.testing.expect(held.self.submission.core.intent != null);
            try std.testing.expect(held.self.submission.core.intent.? == .message);
            try std.testing.expectEqualStrings("click recovered draft", try held.self.input.message(held.self.submission.core.intent.?.message));
            try std.testing.expectEqual(@as(u64, 1), held.self.chat.asks.sent);
            try std.testing.expect(held.left == null);
            try std.testing.expect(!modalFocus(&held.self));
            try std.testing.expect(held.root.input.layer == .main);
        }
        for ([_]focus.Target{ .input, .model, .effort }) |target| {
            try std.testing.expect(std.mem.indexOfScalar(focus.Target, visited.slice(), target) != null);
        }
        try std.testing.expect(std.mem.indexOfScalar(focus.Target, visited.slice(), .info) == null);
        try std.testing.expectEqual(width == 46, std.mem.indexOfScalar(focus.Target, visited.slice(), .back) != null);
        try std.testing.expectEqual(width == 140, std.mem.indexOfScalar(focus.Target, visited.slice(), .list) != null);
    }
}

test "App Session Tab and Shift-Tab beside no row they accept keep the draft and its caret" {
    const entries = [_]skill_suggestions.Entry{.{ .name = "review", .description = "Review a change" }};
    for ([_]struct { text: []const u8, key: []const u8 }{
        .{ .text = "plain text", .key = "\t" },
        .{ .text = "/review", .key = "\x1b[Z" },
    }) |case| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        defer _ = self.skills.reset();
        errdefer std.debug.print("Tab: key={any} draft={s}\n", .{ case.key, case.text });
        try std.testing.expect(self.skills.end(self.skills.next("", false).?, .{ .answered = .{ .entries = @constCast(&entries), .total = entries.len } }, "") == .none);
        _ = self.input.append(case.text);
        try held.frame();
        try held.keys(case.key);
        try std.testing.expectEqualStrings(case.text, self.input.composition().bytes);
        try std.testing.expectEqual(case.text.len, self.input.composition().cursor);
        try std.testing.expect(self.submission.core.intent == null and !self.input.lent());
        try std.testing.expect(held.left == null);
    }
}

test "App Session bracketed paste keeps Tab literal with drawn command and skill rows" {
    const entries = [_]skill_suggestions.Entry{.{ .name = "review", .description = "Review a change" }};
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    defer _ = self.skills.reset();
    try std.testing.expect(self.skills.end(self.skills.next("", false).?, .{ .answered = .{ .entries = @constCast(&entries), .total = entries.len } }, "") == .none);
    _ = self.input.append("/review");
    self.input.editor().setCursor("/re".len);
    try held.frame();
    try held.keys("\x1b[200~a\tb\n/review\x1b[201~");
    try std.testing.expectEqualStrings("/rea\tb\n/reviewview", self.input.composition().bytes);
    try std.testing.expectEqual("/rea\tb\n/review".len, self.input.composition().cursor);
    try std.testing.expect(!held.root.input.inPaste() and !self.input.editor().pasting());
    try std.testing.expect(self.submission.core.intent == null and !self.input.lent());
    try std.testing.expect(held.left == null);
}

test "SUI-12 rejected paste preserves the draft and editing clears the notice" {
    for ([_][]const u8{ "\u{301}discarded", "prefix\n\u{301}discarded" }) |paste| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        try held.keys("kept\x01");
        try held.keys("\x1b[200~");
        try held.keys(paste);
        try held.keys("\x1b[201~");
        try std.testing.expectEqualStrings("kept", held.self.input.composition().bytes);
        try std.testing.expect(std.mem.indexOf(u8, try held.shown(), "Input rejected") != null);
        try std.testing.expect(held.self.submission.core.intent == null);
        try held.keys("x\x7f");
        try std.testing.expectEqualStrings("kept", held.self.input.composition().bytes);
        try std.testing.expect(std.mem.indexOf(u8, try held.shown(), "Input rejected") == null);
        try std.testing.expect(held.self.submission.core.intent == null);
    }
}

test "App Session paste completion preserves retained draft caret after empty newline and ordinary pastes" {
    for ([_]u16{ 46, 140 }) |width| for ([_]bool{ false, true }) |list_focused| for ([_][]const u8{ "", "\n", "pq" }) |paste| for (0..3) |cursor| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        held.size = .{ .width = width, .height = 30 };
        held.root.size = .{ .width = width, .height = 30 };
        _ = try held.draw();
        _ = held.self.input.append("ab");
        held.self.input.editor().setCursor(cursor);
        held.root.input.area = if (list_focused) .list else .main;
        try held.keys("\x1b[200~");
        try std.testing.expectEqual(!list_focused, held.self.input.editor().pasting());
        try held.keys(paste);
        try held.keys("\x1b[201~");
        try std.testing.expect(!held.root.input.inPaste());
        try std.testing.expect(!held.self.input.editor().pasting());
        try std.testing.expect(held.self.submission.core.intent == null and !held.self.input.lent());
        var pasted: [32]u8 = undefined;
        const accepted = if (list_focused) "" else paste;
        const expected = try std.fmt.bufPrint(&pasted, "{s}{s}{s}", .{ "ab"[0..cursor], accepted, "ab"[cursor..] });
        try std.testing.expectEqualStrings(expected, held.self.input.composition().bytes);
        const after_paste = held.self.input.composition().cursor;
        try std.testing.expectEqual(cursor + accepted.len, after_paste);
        var ctx = held.context();
        try held.root.showMain(&ctx);
        try held.keys(if (after_paste == 0) "X" else "\x1b[DX");
        const insert = after_paste -| 1;
        var edited: [32]u8 = undefined;
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&edited, "{s}X{s}", .{ expected[0..insert], expected[insert..] }), held.self.input.composition().bytes);
        try std.testing.expectEqual(insert + 1, held.self.input.composition().cursor);
        try std.testing.expect(held.self.submission.core.intent == null and !held.self.input.lent());
    };
}

test "new and clear navigate without sending or changing the old chat and reject arguments" {
    for ([_][]const u8{ "/new", "/clear" }) |name| {
        var drafts: session_drafts.Drafts = .{};
        const held = try HeldFrontend.createWithDrafts("k7m2qx", &drafts);
        defer held.destroy();
        held.self.line = .{ .read = .{ .revision = 7, .end = 10 }, .effort = .high, .first = .{ .position = 1, .content = .{ .value = .{ .text = .{ .length = 0, .digest = protocol.contentDigest("") } } } } };
        try held.self.line.model.set("gpt-5.5");
        try seedFeed(held.screen, "OLD ANSWER\n");
        const work = held.self.chat.live.work;
        const line = held.self.line;
        try held.keys(name);
        try held.keys(" foo\r");
        try std.testing.expect(held.left == null and held.self.submission.core.intent == null);
        try std.testing.expect(std.mem.indexOf(u8, try held.shown(), "! Usage:") != null);
        try held.keys(name);
        try held.keys("\r");
        try std.testing.expectEqual(@as(?Outcome, .new_session), held.left);
        try std.testing.expect(held.self.submission.core.intent == null and held.self.pending.command() == null);
        try std.testing.expectEqual(work, held.self.chat.live.work);
        try std.testing.expectEqual(line, held.self.line);
        try std.testing.expect(std.mem.indexOf(u8, try held.shown(), "OLD ANSWER") != null);
    }
}

test "conversation slash pin and unpin share organization admission without model or command dispatch" {
    for ([_]bool{ false, true }) |pinned| for ([_]bool{ false, true }) |completion| {
        const held = try HeldFrontend.withSkillsFor("k7m2qx");
        defer held.destroy();
        var overview: ArchiveOverview = .{ .state = undefined };
        try overview.init();
        defer overview.deinit();
        held.self.lender = overview.lender();
        held.self.command = UnusedArchiveCommand.command;
        UnusedArchiveCommand.calls = 0;
        const original = held.self.input.submitText("retained original");
        const line = if (pinned) (if (completion) "/pi" else "/pin") else (if (completion) "/unp" else "/unpin");
        try held.keys(line);
        if (completion) try held.settle();
        try held.keys("\r");
        try std.testing.expectEqual(@as(usize, 1), overview.pins);
        try std.testing.expectEqual(pinned, overview.pin_requested.?);
        try std.testing.expectEqualStrings("", held.self.input.composition().bytes);
        try std.testing.expectEqualStrings("retained original", try held.self.input.message(original));
        try std.testing.expect(held.self.pending.command() == null);
        try std.testing.expect(held.self.submission.facts().view == null);
        try std.testing.expectEqual(@as(usize, 0), UnusedArchiveCommand.calls);
        _ = try overview_view.step(&overview.state, .{ .mutation = .{ .origin = overview.last_origin, .outcome = .{ .unconfirmed = "saved-pin-handle" } } });
        try held.keys(if (pinned) "/unpin\r" else "/pin\r");
        try std.testing.expectEqual(@as(usize, 1), overview.pins);
        try std.testing.expectEqual(@as(usize, 1), overview.state.request_count);
        var buffer: [1024]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        try overview_view.writeDeparture(&overview.state, null, &writer);
        try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "Check with rui request inspect saved-pin-handle\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "To resend, run rui request recover saved-pin-handle\n") != null);
    };
}

test "App Session quote gesture preserves the caret and cancels under Escape modal and footer input" {
    const Pointer = @import("testing/app_events.zig");
    const Case = enum { insert, escape, modal, footer, input };
    for (std.enums.values(Case)) |case| {
        var fixture: ChromeFixture = undefined;
        try fixture.init();
        defer fixture.deinit();
        try fixture.root.openSession(&fixture.ctx, fixture.self.rootAttachment());
        const self = fixture.self;
        self.screen.feed.trim(self.screen.feed.count, 0);
        var document: viewport.Sized(128, true) = .{};
        try document.append(TerminalText.body_on ++ "quoted source\n" ++ TerminalText.body_off);
        try document.prepare();
        try self.screen.feed.append(&.{.{ .key = .{ .position = 1 }, .text = feed_window.Text.fromDocument(&document) }});
        self.screen.anchor.follow();
        _ = self.input.append("leftRIGHT");
        self.input.editor().setCursor(4);
        const rows = try fixture.rows();
        const row = ChromeFixture.find(&rows, "quoted source").?;
        const frame = try fixture.draw();
        const start_row = switch (case) {
            .footer => 23,
            .input => 22,
            else => row,
        };
        try Pointer.mouse(&fixture.ctx, frame, .{ .row = @intCast(start_row), .col = 1, .type = .press, .button = .left, .mods = .{ .alt = true } });
        try Pointer.mouse(&fixture.ctx, frame, .{ .row = @intCast(row), .col = 13, .type = .drag, .button = .left, .mods = .{ .alt = true } });
        switch (case) {
            .escape => try fixture.press(.{ .codepoint = vaxis.Key.escape }),
            .modal => {
                self.panel.open = true;
                _ = try fixture.draw();
            },
            else => {},
        }
        try Pointer.mouse(&fixture.ctx, frame, .{ .row = @intCast(row), .col = 13, .type = .release, .button = .left, .mods = .{ .alt = true } });
        try std.testing.expectEqualStrings(if (case == .insert) "left\n\n> quoted source\nRIGHT" else "leftRIGHT", self.input.composition().bytes);
        try std.testing.expect(!self.input.lent());
        try std.testing.expectEqual(null, self.submission.core.intent);
        try std.testing.expectEqual(departure.Presence.here, self.presence);
        for (fixture.ctx.cmds.items) |command| try std.testing.expect(command != .copy_to_clipboard);
        if (case == .insert) try std.testing.expectEqual(@as(usize, "left\n\n> quoted source\n".len), self.input.composition().cursor);
    }
}

test "Session modal custody changes before a new focus projection is drawn" {
    const focus = @import("app_input.zig");
    for ([_]bool{ false, true }) |footer_choice| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        try captureInfo(held, "Chat");
        held.self.line.read = .{ .revision = 1, .end = 1 };
        try held.self.line.model.set("gpt-5.5");
        held.self.line.effort = .high;
        try held.frame();
        held.root.input.area = .main;
        held.root.input.field = .input;
        var events = held.context();
        if (footer_choice) {
            try chromeClick(.{ .footer = .effort })(&held.self, &events);
        } else {
            try chromeClick(.status)(&held.self, &events);
        }
        try std.testing.expect(modalFocus(&held.self));
        try std.testing.expect(!held.root.focus_frame.modal);
        const area = held.root.input.area;
        const field = held.root.input.field;
        try held.keys("\t");
        try std.testing.expectEqual(area, held.root.input.area);
        try std.testing.expectEqual(field, held.root.input.field);
        try held.frame();
        try std.testing.expect(held.root.focus_frame.modal);
        try held.keys("\x1b");
        try std.testing.expect(!modalFocus(&held.self));
        const current = focus.currentFocus(held.root.input);
        const expected = focus.tabNext(held.root.focus_frame.slice(), current, false).?;
        try held.keys("\t");
        try std.testing.expectEqual(expected, focus.currentFocus(held.root.input));
    }
}

test "consent and full panels compose across adoption, nested choices, and draft focus" {
    const PanelCase = enum { settings, info };
    const Steps = struct {
        fn open(held: *HeldFrontend, panel: PanelCase) !void {
            switch (panel) {
                .settings => {
                    var ctx = held.context();
                    try held.root.openSettings(&ctx);
                },
                .info => try held.clickStatus(),
            }
        }
        fn choice(held: *HeldFrontend, panel: PanelCase) !void {
            switch (panel) {
                .settings => {
                    _ = try held.shownThroughRoot();
                    held.root.settings_page.select(.permissions);
                    held.root.settings_page.panel.openChoice(&@import("setting_words.zig").permission_labels, 0);
                    try std.testing.expect(held.root.settings_page.hasChoice());
                },
                .info => {
                    try held.keys("\x1b[B\r");
                    try std.testing.expect(held.self.app_info.hasChoice());
                },
            }
        }
        fn consentShown(held: *HeldFrontend, panel: PanelCase) !bool {
            _ = panel;
            return std.mem.indexOf(u8, try held.shownThroughRoot(), "Allow once") != null;
        }
        fn closeChoice(held: *HeldFrontend, panel: PanelCase) !void {
            switch (panel) {
                .settings => held.root.settings_page.cancelChoice(),
                .info => try held.keys("\x1b"),
            }
        }
        fn close(held: *HeldFrontend, panel: PanelCase) !void {
            switch (panel) {
                .settings => {
                    var ctx = held.context();
                    try held.root.showMain(&ctx);
                },
                .info => try held.keys("\x1b"),
            }
        }
    };
    for (std.enums.values(PanelCase)) |panel| for ([_]bool{ false, true }) |adopt_before| for ([_]bool{ false, true }) |draft| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        try captureInfo(held, "Panel test chat");
        var file: ?std.Io.File = null;
        defer if (file) |f| f.close(std.testing.io);
        if (adopt_before) {
            file = try held.adopt(3);
            if (draft) try held.keys("draft");
        }
        try Steps.open(held, panel);
        try Steps.choice(held, panel);
        if (!adopt_before) file = try held.adopt(3);
        try std.testing.expectEqual(@as(?u64, 0xa), held.self.app_consent.actionId());
        try std.testing.expect(!try Steps.consentShown(held, panel));
        try std.testing.expect(std.mem.indexOf(u8, try held.shownThroughRoot(), if (panel == .settings) "ask first" else "run without asking") != null);
        try Steps.closeChoice(held, panel);
        try std.testing.expect(!try Steps.consentShown(held, panel));
        try Steps.close(held, panel);
        if (!adopt_before and draft) {
            try held.keys("draft");
            try Steps.open(held, panel);
            try Steps.choice(held, panel);
            _ = try held.shown();
            try Steps.closeChoice(held, panel);
            try Steps.close(held, panel);
        }
        try std.testing.expectEqual(if (draft) ConsentPolicy.Row.draft else .selector, held.self.app_consent.row);
        if (draft) {
            try std.testing.expectEqualStrings("draft", held.self.input.composition().bytes);
            try held.keys("\x1b");
        }
        try std.testing.expect(std.mem.indexOf(u8, try held.shown(), "Allow once") != null);
        try std.testing.expectEqual(@as(?u64, 0xa), held.self.app_consent.actionId());
        try std.testing.expect(held.self.submission.core.intent == null);
    };
}

test "SUI-44 empty chat welcome is centred until the first message" {
    for ([_]u16{ 46, 140 }) |width| for ([_]bool{ false, true }) |unicode| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        held.size = .{ .width = width, .height = if (width == 46) 30 else 40 };
        held.caps.unicode = unicode;
        held.caps.depth = .direct;
        const subtitle = if (unicode) "cotton · light enough to carry far" else "cotton - light enough to carry far";
        try std.testing.expect(std.mem.indexOf(u8, try held.shown(), "cotton") == null);
        held.self.line = .{ .read = .{ .revision = 1, .end = 0 }, .folder = .{} };
        try held.self.line.folder.?.set("/work");
        const welcome = try held.shown();
        for ([_][]const u8{ "Permission:", "Bash runs without", "Bash commands can run without asking you" }) |absent|
            try std.testing.expect(std.mem.indexOf(u8, welcome, absent) == null);
        const empty = try held.shown();
        var lines = std.mem.splitScalar(u8, empty, '\n');
        var found = false;
        var row: u16 = 0;
        while (lines.next()) |line| : (row += 1) {
            const trimmed = std.mem.trim(u8, line, " ");
            if (!std.mem.eql(u8, trimmed, "rui")) continue;
            found = true;
            try std.testing.expect(@abs(@as(isize, @intCast(2 * std.mem.indexOf(u8, line, "rui").? + 3)) - @as(isize, width)) <= 2);
            const next = lines.next().?;
            try std.testing.expectEqualStrings(subtitle, std.mem.trim(u8, next, " "));
            const cells = @import("display_text.zig").width(subtitle, .{ .viewport = held.caps.width });
            const col = std.mem.indexOf(u8, next, subtitle).?;
            try std.testing.expect(@abs(@as(isize, @intCast(2 * col + cells)) - @as(isize, width)) <= 2);
            const gpa = held.arena.allocator();
            var screen: vaxis.Screen = try .init(gpa, .{ .rows = held.size.height.?, .cols = width, .x_pixel = 0, .y_pixel = 0 });
            const window: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = width, .height = held.size.height.?, .screen = &screen };
            const surface = try held.draw();
            try surface.render(window, held.self.widget());
            try std.testing.expectEqual(style.of(held.caps, .{ .colour = .quiet }).fg, screen.readCell(@intCast(col), row + 1).?.style.fg);
        }
        try std.testing.expect(found);
        try held.keys("draft");
        try std.testing.expect(std.mem.indexOf(u8, try held.shown(), subtitle) != null);
        const ticket = held.self.input.submitText("first message");
        held.self.submission.core.intent = .{ .message = ticket };
        try std.testing.expect(std.mem.indexOf(u8, try held.shown(), subtitle) == null);
        held.self.submission.core.intent = null;
        held.self.line.first = .{ .position = 1, .content = .{ .value = .{ .text = .{ .length = 0, .digest = protocol.contentDigest("") } } } };
        held.self.line.folder = null;
        try std.testing.expect(std.mem.indexOf(u8, try held.shown(), subtitle) == null);
    };
}

test "SUI-4 a draft keeps its text and caret across Settings" {
    for ([_]u16{ 46, 140 }) |width| for ([_]bool{ false, true }) |escape| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        held.size = .{ .width = width, .height = 30 };
        held.root.size = .{ .width = width, .height = 30 };
        try held.keys("draft");
        held.self.input.editor().setCursor(2);
        var ctx = held.context();
        try held.root.openSettings(&ctx);
        _ = try held.draw();
        try std.testing.expect(!try composerShowsCaret(held.arena.allocator(), &held.self.app_input.composer, held.size.width.?));
        try held.keys(if (escape) "\x1b" else "x");
        try std.testing.expectEqual(@import("app_input.zig").Layer.main, held.root.input.layer);
        try std.testing.expectEqualStrings(if (escape) "draft" else "drxaft", held.self.input.composition().bytes);
        try std.testing.expectEqual(@as(usize, if (escape) 2 else 3), held.self.input.composition().cursor);
        _ = try held.draw();
        try std.testing.expect(try composerShowsCaret(held.arena.allocator(), &held.self.app_input.composer, held.size.width.?));
    };
}

test "SUI-17 activity tail and new-entry projection" {
    const cases = [_]*const fn () anyerror!void{
        FeedView.testActivityTail,
        @import("ActivityBlock.zig").testActivityDomain,
        queuedAndTakenAcrossWork,
        localQueueHandoff,
        localAppliedFill,
        localQueueImage,
        newerQueueHandoff,
        stoppedQueueHandoff,
        freshQueueScroll,
        queuedProjection,
        queuedPresentation,
        heldScrollArrivals,
    };
    for (cases, 0..) |case, index| case() catch |err| {
        std.debug.print("projection case {d}\n", .{index});
        return err;
    };
}

test "SUI-19 message and composer layout" {
    const cases = [_]*const fn () anyerror!void{
        FeedView.testMessageLayout,
        @import("Composer.zig").testMessageLayout,
        optimisticInputRows,
        optimisticEnteredFrame,
        constrainedQueueRecovery,
        scrollbackQueueRecovery,
        queuedAdmissionRecovery,
        keyedAcceptedHandoff,
        uncertainAppliedHandoff,
    };
    for (cases, 0..) |case, index| case() catch |err| {
        std.debug.print("projection case {d}\n", .{index});
        return err;
    };
}

test "SUI-248 narrow background tools only stop a tool identified in the last frame" {
    var overview: ArchiveOverview = .{ .state = undefined };
    try overview.init();
    defer overview.deinit();
    const held = try HeldFrontend.create();
    defer held.destroy();
    held.size = .{ .width = 16, .height = 10 };
    held.self.lender = overview.lender();
    held.self.line = .{ .read = .{ .revision = 1, .end = 1 }, .model = try .from("model"), .background = 2 };
    held.self.tool_rows.add(.{ .action = 7, .words = try .from("Build"), .line = .{}, .since = 1 });
    held.self.tool_rows.add(.{ .action = 9, .words = try .from("Test"), .line = .{}, .since = 1 });
    var ctx = held.context();
    try @import("Chip.zig").activate(&held.self.chrome.tools, &ctx);
    const narrow = try held.shown();
    errdefer std.debug.print("{s}\n", .{narrow});
    try std.testing.expect(std.mem.indexOf(u8, narrow, "Build") != null);
    try std.testing.expect(std.mem.indexOf(u8, narrow, "Test") != null);
    try held.keys("\x1b[B");
    _ = try held.shown();
    const tools = &held.self.app_tools;
    try std.testing.expectEqual(@as(usize, 1), tools.stop_count);
    const click = tools.stops[0].rect;
    try tools.widget().handleEvent(&ctx, .{ .mouse = .{ .col = @intCast(click.col), .row = @intCast(click.row), .button = .left, .type = .press, .mods = .{} } });
    try std.testing.expectEqual(@as(usize, 1), overview.action_stops);
    try std.testing.expectEqual(@as(u64, 9), overview.stopped_action);
    try held.keys("\x1b[A");
    held.size.width = 14;
    try std.testing.expect(std.mem.indexOf(u8, try held.shown(), "widen") != null);
    try held.keys("\r");
    try std.testing.expectEqual(@as(usize, 1), overview.action_stops);
    held.size.width = 20;
    try std.testing.expect(std.mem.indexOf(u8, try held.shown(), "Build") != null);
    try held.keys("\r");
    try std.testing.expectEqual(@as(usize, 2), overview.action_stops);
    try std.testing.expectEqual(@as(u64, 7), overview.stopped_action);
}

test "SUI-248 Enter or a click on a row's stop asks the overview once per tool; every chat over it shows the stop until the Host answers" {
    var overview: ArchiveOverview = .{ .state = undefined };
    try overview.init();
    defer overview.deinit();
    const Chat = struct {
        fn open(lender: Lender) !*HeldFrontend {
            const held = try HeldFrontend.createWithDrafts("k7m2qx", null);
            errdefer held.destroy();
            held.size = .{ .width = 100, .height = 24 };
            held.self.lender = lender;
            held.self.line = .{ .read = .{ .revision = 1, .end = 1 }, .model = try .from("model"), .background = 2 };
            held.self.tool_rows.add(.{ .action = 7, .words = try .from("Watch the release"), .line = .{}, .since = 1 });
            held.self.tool_rows.add(.{ .action = 9, .words = try .from("Read the docs page"), .line = .{}, .since = 1 });
            var ctx = held.context();
            try @import("Chip.zig").activate(&held.self.chrome.tools, &ctx);
            return held;
        }

        fn offered(held: *HeldFrontend) ![]const u64 {
            _ = try held.shown();
            const tools = &held.self.app_tools;
            var actions: [background_list.max_rows]u64 = undefined;
            return std.testing.allocator.dupe(u64, tools.offered(&actions));
        }
    };
    const held = try Chat.open(overview.lender());
    defer held.destroy();
    const before = try Chat.offered(held);
    defer std.testing.allocator.free(before);
    try std.testing.expectEqualSlices(u64, &.{ 7, 9 }, before);
    try held.keys("\x1b[200~\x1b[B\r");
    try held.keys("\x1b");
    try held.keys("\x1b[201~");
    try std.testing.expectEqual(@as(usize, 0), overview.action_stops);
    try std.testing.expect(held.self.tools.open);
    try std.testing.expectEqual(@as(?u64, 7), held.self.tools.highlight);
    try held.keys("\r\r");
    try std.testing.expectEqual(@as(usize, 1), overview.action_stops);
    try std.testing.expectEqual(@as(u64, 7), overview.stopped_action);
    var offered = try Chat.offered(held);
    try std.testing.expectEqualSlices(u64, &.{9}, offered);
    std.testing.allocator.free(offered);
    try std.testing.expect(std.mem.indexOf(u8, try held.shown(), "stopping") != null);
    var ctx = held.context();
    const first_stop = overview.last_origin;
    const click = held.self.app_tools.stops[0];
    try held.self.app_tools.widget().handleEvent(&ctx, .{ .mouse = .{ .col = @intCast(click.rect.col), .row = @intCast(click.rect.row), .button = .left, .type = .press, .mods = .{} } });
    try std.testing.expectEqual(@as(usize, 2), overview.action_stops);
    try std.testing.expectEqual(@as(u64, 9), overview.stopped_action);
    const again = try Chat.open(overview.lender());
    defer again.destroy();
    offered = try Chat.offered(again);
    try std.testing.expectEqualSlices(u64, &.{}, offered);
    std.testing.allocator.free(offered);
    try again.keys("\r");
    try std.testing.expectEqual(@as(usize, 2), overview.action_stops);
    _ = try overview_view.step(&overview.state, .{ .mutation = .{ .origin = overview.last_origin, .outcome = .{ .failed = "action_finished" } } });
    offered = try Chat.offered(held);
    try std.testing.expectEqualSlices(u64, &.{9}, offered);
    std.testing.allocator.free(offered);
    _ = try overview_view.step(&overview.state, .{ .mutation = .{ .origin = first_stop, .outcome = .{ .unconfirmed = "stop-handle" } } });
    offered = try Chat.offered(held);
    try std.testing.expectEqualSlices(u64, &.{ 7, 9 }, offered);
    std.testing.allocator.free(offered);
    try held.keys("\r");
    try std.testing.expectEqual(@as(usize, 3), overview.action_stops);
}

test "SUI-248 `& N` opens the running tools' list in the draft's place; arrows move it and Esc gives the draft back" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    held.size = .{ .width = 100, .height = 24 };
    held.self.line = .{ .read = .{ .revision = 1, .end = 1 }, .model = try .from("model"), .background = 2 };
    held.self.tool_rows.add(.{ .action = 7, .words = try .from("Watch the release"), .line = try .from("3 of 10 built"), .since = 1 });
    held.self.tool_rows.add(.{ .action = 9, .words = try .from("Read the docs page"), .line = .{}, .since = 1 });
    try held.keys("draft words");
    var shown = try held.shown();
    errdefer std.debug.print("{s}\n", .{shown});
    try std.testing.expect(std.mem.indexOf(u8, shown, "& 2") != null and std.mem.indexOf(u8, shown, "draft words") != null);
    var ctx = held.context();
    try @import("Chip.zig").activate(&held.self.chrome.tools, &ctx);
    try std.testing.expect(held.self.tools.open);
    shown = try held.shown();
    try std.testing.expect(std.mem.indexOf(u8, shown, "Watch the release · 3 of 10 built") != null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "Read the docs page") != null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "draft words") == null);
    try held.keys("\x1b[Bx\x1b[200~pasted\x1b[201~");
    var pasted: vxfw.clipboard.Result = .{ .generation = 1, .outcome = .{ .text = "clipboard" } };
    try pasteClipboard(&held.self, &ctx, &pasted);
    try std.testing.expectEqual(@as(?u64, 9), held.self.tools.highlight);
    try std.testing.expect(held.self.freeze(held.self.activityRead()).request.read.activity.scan.read_tools);
    held.self.job = .{};
    try held.keys("\x1b");
    try std.testing.expect(!held.self.tools.open);
    shown = try held.shown();
    try std.testing.expectEqualStrings("draft words", held.self.input.composition().bytes);
    try std.testing.expectEqual(0, held.self.input.images().len);
    try std.testing.expect(std.mem.indexOf(u8, shown, "draft words") != null);
}

test "`& N`, the model word and the effort word share one edge view: a second click closes it, another word replaces it, and the draft stays" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    try captureInfo(held, "Chat");
    self.line = .{ .read = .{ .revision = 1, .end = 1 }, .model = try .from("gpt-5.5"), .effort = .high, .background = 1 };
    self.panel.status.pages[self.panel.status.shown.?].effort_override = true;
    self.tool_rows.add(.{ .action = 7, .words = try .from("Watch the release"), .line = .{}, .since = 1 });
    try held.keys("draft\x1b[D");
    const cursor = self.input.composition().cursor;
    var ctx = held.context();
    try chromeClick(.tools)(self, &ctx);
    try std.testing.expect(self.tools.open);
    try chromeClick(.tools)(self, &ctx);
    try std.testing.expect(!self.tools.open);
    inline for ([_]session_chrome.FooterField{ .model, .effort }) |field| {
        try chromeClick(.{ .footer = field })(self, &ctx);
        try std.testing.expectEqual(@as(?ChatInfo.Row, @field(ChatInfo.Row, @tagName(field))), self.app_info.standaloneField());
        try chromeClick(.{ .footer = field })(self, &ctx);
        try std.testing.expect(!self.app_info.standaloneOpen());
    }
    try chromeClick(.{ .footer = .model })(self, &ctx);
    try chromeClick(.{ .footer = .effort })(self, &ctx);
    try std.testing.expectEqual(@as(?ChatInfo.Row, .effort), self.app_info.standaloneField());
    try chromeClick(.tools)(self, &ctx);
    try std.testing.expect(self.tools.open and !self.app_info.standaloneOpen());
    try chromeClick(.{ .footer = .model })(self, &ctx);
    try std.testing.expect(!self.tools.open and self.app_info.standaloneOpen());
    try chromeClick(.{ .footer = .model })(self, &ctx);
    try std.testing.expect(!self.tools.open and !self.app_info.standaloneOpen());
    try chromeClick(.tools)(self, &ctx);
    try chromeClick(.{ .footer = .effort })(self, &ctx);
    try chromeClick(.tools)(self, &ctx);
    try std.testing.expect(self.tools.open and !self.app_info.standaloneOpen());
    try chromeClick(.tools)(self, &ctx);
    try std.testing.expect(!self.tools.open and !self.app_info.standaloneOpen());
    try std.testing.expectEqualStrings("draft", self.input.composition().bytes);
    try std.testing.expectEqual(cursor, self.input.composition().cursor);
}

test "navigation retains the return route but never replays a drawn permission after withdrawal" {
    for ([_]bool{ false, true }) |typing| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        held.size = .{ .width = 75, .height = 26 };
        const file = try held.adopt(3);
        defer file.close(std.testing.io);
        if (typing) _ = held.self.app_consent.route(.printable);
        _ = try held.shownThroughRoot();
        try std.testing.expect(held.root.committed == .transient_chat);
        held.self.app_consent.apply(.withdraw);
        _ = try held.screen.show(.withdraw_action);
        var vx: vaxis.Vaxis = undefined;
        vx.screen_last = try .init(std.testing.allocator, 75, 26);
        defer vx.screen_last.deinit(std.testing.allocator);
        try held.root.beginSwitch(std.testing.allocator, &vx, "unused".*);
        defer held.root.endSwitch();
        const pending = held.root.switching.?;
        try std.testing.expectEqualStrings(held.self.session, &pending.handoff.view().destination_on_cancel.chat);
        try std.testing.expectEqual(@as(usize, 0), pending.cells.len);
    }
}

test "navigation reveals a permission before a historical hit without exposing the unrelated tail" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    defer held.root.endSwitch();
    try seedFeed(held.screen, "Unrelated tail\n");
    held.root.committed = .list;
    try held.root.beginSwitch(std.testing.allocator, &held.screen.vx, null);
    var visits: @import("chat_open.zig").Visits = .{};
    visits.request(.{ .match = .{ .session = "unused".*, .position = 8, .ordinal = 0 } });
    const visit = visits.accept("unused".*);
    held.root.visit(.{ .select = visit });
    held.root.visit(.{ .bound = visits.bind(visit, held.self.session).? });
    held.self.revealActivity(.{ .position = 8 });
    try std.testing.expectEqual(Landing.waiting, landing(&held.self, visit.activity()));
    const file = try held.adopt(3);
    defer file.close(std.testing.io);
    try std.testing.expectEqual(Landing.permission, landing(&held.self, visit.activity()));
    held.self.app_consent.highlight = .deny;
    _ = held.self.app_consent.route(.printable);
    _ = held.self.input.append("kept");
    const card = try held.shownThroughRoot();
    try std.testing.expect(permissionSelector(&held.self) != null);
    try std.testing.expectEqual(ConsentPolicy.Row.selector, held.self.app_consent.focus());
    try std.testing.expectEqual(ConsentPolicy.Choice.deny, held.self.app_consent.highlight);
    try std.testing.expectEqualStrings("kept", held.self.input.composition().bytes);
    try std.testing.expect(std.mem.indexOf(u8, card, "Allow once") != null);
    try std.testing.expect(std.mem.indexOf(u8, card, "Unrelated tail") == null);
    try std.testing.expect(held.self.chat.asks.reveal == .queued);
    try std.testing.expect(held.self.app_consent.handle(.{ .press = .allow_once }, false) == null);
    try std.testing.expect(held.self.app_consent.pressed != null);
    try std.testing.expect(held.self.app_consent.observe(.{ .held = false, .awaited = null }));
    try std.testing.expect(held.self.app_consent.handle(.{ .release = .allow_once }, false) == null);
    try std.testing.expect(held.self.app_consent.handle(.enter, false) == null);
    _ = try held.screen.show(.withdraw_action);
    const reading = try held.shownThroughRoot();
    try std.testing.expect(std.mem.indexOf(u8, reading, "Unrelated tail") == null);
    try std.testing.expectEqual(Landing.waiting, landing(&held.self, visit.activity()));
    try std.testing.expect(std.mem.indexOf(u8, reading, "Allow once") == null);
    try std.testing.expectEqualDeep(feed_window.Key{ .position = 8 }, (try held.self.nextRead(.allow_margin)).?.reveal);
}

test "navigation waits through hidden opening pages before publishing a visible or authoritatively empty chat" {
    for ([_]bool{ false, true }) |empty| {
        const fixture = try FeedFixture.create();
        defer fixture.destroy();
        const held = fixture.held;
        const list: vxfw.Text = .{ .text = "Previous list" };
        held.root.overview = list.widget();
        held.root.committed = .list;
        try held.root.beginSwitch(std.testing.allocator, &held.screen.vx, null);
        defer held.root.endSwitch();
        var visits: @import("chat_open.zig").Visits = .{};
        const visit = visits.accept(held.self.session[0..session_id.bytes].*);
        held.root.visit(.{ .select = visit });
        held.root.visit(.{ .bound = visits.bind(visit, held.self.session).? });
        const hidden = [_]FeedFixture.Row{ .{ .key = 316, .text = "" }, .{ .key = 317, .text = "" } };
        try fixture.page(.opening, &hidden, false, true);
        const pending = try held.shownThroughRoot();
        try std.testing.expect(std.mem.indexOf(u8, pending, "Previous list") != null);
        try std.testing.expect(Root.clipboardGeneration(held.root.widget()) == null);
        const state = held.self.feedState();
        try std.testing.expect(!state.geometry_ready);
        try std.testing.expectEqual(feed_reads.Read.fill_above, FeedPolicy.nextRead(state, .defer_margin).?);
        if (empty) {
            try fixture.page(.fill_above, &.{}, true, false);
        } else try fixture.longPage(.fill_above, 300);
        const landed = try held.shownThroughRoot();
        try std.testing.expect(held.root.switching == null);
        try std.testing.expect(std.mem.indexOf(u8, landed, "Previous list") == null);
        try std.testing.expect(std.mem.indexOf(u8, landed, "Opening…") == null);
        if (empty) continue;
        try std.testing.expect(std.mem.indexOf(u8, landed, "entry 315 line 7") != null);
        try held.self.scroll(false, 80);
        held.screen.feed.trim(0, 4);
        const previous = try held.shownThroughRoot();
        try held.self.jumpToEnd();
        try fixture.page(.opening, &hidden, false, true);
        const waiting = try held.shownThroughRoot();
        try std.testing.expectEqualStrings(firstRows(previous, held.screen.height), firstRows(waiting, held.screen.height));
        try fixture.longPage(.fill_above, 300);
        try std.testing.expect(std.mem.indexOf(u8, try held.shownThroughRoot(), "entry 315 line 7") != null);
    }
}

test "navigation keeps the origin inert after a sparse failure until explicit keyboard retry or Escape" {
    for ([_]bool{ false, true }) |retry| {
        const fixture = try FeedFixture.createWithDrafts("b11111", null);
        defer fixture.destroy();
        const held = fixture.held;
        const self = &held.self;
        var vx: vaxis.Vaxis = undefined;
        vx.screen_last = try .init(std.testing.allocator, 80, 24);
        defer vx.screen_last.deinit(std.testing.allocator);
        vx.screen_last.writeCell(0, 3, .{ .char = .{ .grapheme = "A" } });
        held.root.size = .{ .width = 80, .height = 24 };
        held.root.committed = .chat;
        held.root.overview = .{ .userdata = self, .eventHandler = struct {
            fn cancel(raw: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) !void {
                const frontend: *Self = @ptrCast(@alignCast(raw));
                if (event == .key_press and @import("keypress.zig").named(event.key_press) == .ctrl_r) return frontend.retryOpening();
                try std.testing.expect(event == .key_press and event.key_press.codepoint == vaxis.Key.escape);
                try frontend.cancelOpening(ctx);
            }
        }.cancel, .drawFn = appDraw };
        try held.root.beginSwitch(std.testing.allocator, &vx, "a11111".*);
        defer held.root.endSwitch();
        var visits: @import("chat_open.zig").Visits = .{};
        const visit = visits.accept(held.self.session[0..session_id.bytes].*);
        held.root.visit(.{ .select = visit });
        held.root.visit(.{ .bound = visits.bind(visit, held.self.session).? });
        try fixture.page(.opening, &.{.{ .key = 316, .text = "" }}, false, true);
        self.chat.pace.next_ns = std.math.maxInt(i96);
        const next = (try self.nextRead(.defer_margin)).?.feed;
        const job = self.freeze(self.scheduledRead(next.read, next.page));
        job.result.page = next.page;
        try self.launchWith(job, RowWorkers.fail);
        try self.settleReader();
        for (0..3) |_| {
            const text = try held.shownThroughRoot();
            try std.testing.expect(std.mem.indexOf(u8, text, "b11111 unavailable. ctrl+r retry  Esc cancel") != null);
            try std.testing.expect(std.mem.indexOf(u8, text, "\nA") != null);
            try std.testing.expect(try self.nextRead(.defer_margin) == null);
            try std.testing.expect(Root.clipboardGeneration(held.root.widget()) == null);
        }
        try held.keys("hidden\x1b[200~\x12pasted\x1b[201~\r");
        try std.testing.expectEqualStrings("", self.input.composition().bytes);
        try std.testing.expect(self.submission.facts().view == null);
        try std.testing.expect(landing(self, null) == .unavailable);
        if (!retry) {
            try held.keys("\x1b");
            try std.testing.expectEqual(@as(?Outcome, .returned), held.left);
            continue;
        }
        try held.keys("\x12");
        try std.testing.expect(landing(self, null) == .waiting);
        const resumed = (try self.nextRead(.defer_margin)).?.feed;
        try std.testing.expectEqual(feed_reads.Read.fill_above, resumed.read);
        try std.testing.expectEqual(316, resumed.page.?.from.?.position);
        try fixture.longPage(.fill_above, 300);
        const text = try held.shownThroughRoot();
        try std.testing.expect(std.mem.indexOf(u8, text, "entry 315 line 7") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "Esc cancel") == null);
        try std.testing.expect(held.root.switching == null);
    }
}

test "a sparse tail reconciles the permission scan before publishing the latest window" {
    for ([_]bool{ false, true }) |advanced| {
        const fixture = try FeedFixture.create();
        defer fixture.destroy();
        const self = &fixture.held.self;
        try fixture.longPage(.opening, 100);
        _ = try fixture.held.draw();
        fixture.held.screen.feed.trim(0, 4);
        try self.jumpToEnd();
        try fixture.page(.opening, &.{.{ .key = 331, .text = "" }}, false, true);
        const pending = (try self.nextRead(.defer_margin)).?.feed.page.?;
        const edge: u64 = if (advanced) 332 else 331;
        const job = self.freeze(self.scheduledRead(.permission, null));
        try std.testing.expectEqual(feed_reads.Read.scan, job.request.read.purpose().pageRead().?);
        job.result.cursor = .{ .position = edge };
        job.result.high = .{ .position = edge, .ordinal = std.math.maxInt(u64) };
        job.result.at_end = true;
        try self.launchWith(job, RowWorkers.ok);
        try self.settleReader();
        try std.testing.expectEqual(edge, self.chat.pace.scanCycle().cursor.?.position);
        const next = (try self.nextRead(.defer_margin)).?.feed;
        try std.testing.expectEqual(if (advanced) feed_reads.Read.opening else feed_reads.Read.fill_above, next.read);
        try std.testing.expectEqual(!advanced, self.chat.opening.current(.fill_above, pending));
        if (advanced) try fixture.longPage(.opening, 317) else try fixture.longPage(.fill_above, 315);
        try std.testing.expectEqualDeep(self.chat.pace.scanCycle().cursor, self.screen.feed.high);
        try fixture.page(.scan, &.{.{ .key = edge + 1, .text = "next message" }}, false, true);
        try std.testing.expectEqual(edge + 1, self.screen.feed.high.?.position);
    }
}

test "late image support preserves a mixed Mermaid answer and defers replacement during selection" {
    const diagrams = @import("diagram_feed.zig");
    const Ready = struct {
        fn at(_: *anyopaque, _: [32]u8) ?vaxis.Image {
            return vaxis.Image.init(42, 100, 40);
        }
        fn start(_: *anyopaque, _: diagrams.Diagrams.Ticket, _: diagrams.Request) void {
            unreachable;
        }
        fn cancel(_: *anyopaque, _: diagrams.Diagrams.Ticket) void {
            unreachable;
        }
    };
    const held = try HeldFrontend.create();
    defer held.destroy();
    try held.settle();
    held.caps.images = true;
    var previews: diagrams.Diagrams = .{ .context = held, .start = Ready.start, .cancel = Ready.cancel, .profile = .{ .renderer = "test", .backend = "test", .options = "", .fonts = "", .metrics = "" } };
    const self = &held.self;
    self.app_hooks.diagrams = &previews;
    self.app_hooks.thumbnail_at = Ready.at;
    self.app_hooks.thumbnails = fakeThumbnails;
    const key: feed_window.Key = .{ .position = 1 };
    const code = "flowchart LR\nA-->B\n";
    const window = &held.screen.feed;
    const original = "[Image 1]\n" ++ code;
    try window.append(&.{.{ .key = key, .text = .{ .bytes = original }, .images = .{ .mode = .labelled } }});
    previews.beginRead().add(key, 1, code);
    previews.install(window, key);
    const cell: vxfw.Size = .{ .width = 10, .height = 20 };
    const before = previews.retainedBlocks()[0].request(cell, held.size.size().width, .{}, 0).digest(previews.profile);
    held.screen.anchor.apply(.{ .pin = .{ .key = key } });
    const anchor = held.screen.anchor.anchor;
    const refresh = self.rowRefresh().?;
    const point: feed_window.Point = .{ .key = key, .offset = 1 };
    self.app_content.selection = .{ .press = .{ .row = 0, .col = 0 }, .pointer = .{ .row = 0, .col = 1 }, .size = held.size.size(), .anchor = .{ .start = point, .end = point }, .head = .{ .start = point, .end = point }, .phase = .dragging };
    try self.showRefreshedRows(refresh);
    try std.testing.expect(self.app_content.selectionHeld());
    try std.testing.expect(self.rowRefresh() == null);
    try std.testing.expectEqualStrings(original, window.text(key).bytes);
    self.app_content.selection = null;
    previews.beginRead().add(key, 0, code);
    const payload = TerminalText.tiles_on ++ code;
    self.files.inspection = try held.tmp.dir.createFile(std.testing.io, "image", .{ .read = true });
    defer self.files.inspection.close(std.testing.io);
    try self.files.inspection.writePositionalAll(std.testing.io, payload, 0);
    self.job = .{};
    self.job.result.row_count = 1;
    const row = &self.job.result.rows[0];
    row.* = .{ .key = key, .length = payload.len, .offset = 0, .tight = false };
    row.images.add(.{ .owner = .{ .message = 1 }, .ordinal = 0, .reference = .{ .digest = @splat(1), .length = 1 }, .media = .{ .format = .png, .width = 4, .height = 3 } });
    try self.showRefreshedRows(refresh);
    try std.testing.expectEqualStrings(code, window.text(key).bytes);
    try std.testing.expectEqualDeep(anchor, held.screen.anchor.anchor);
    try std.testing.expectEqual(1, window.entries[0].images.count);
    try std.testing.expectEqual(1, previews.retainedBlocks().len);
    const block = &previews.retainedBlocks()[0];
    try std.testing.expectEqual(window.entries[0].inserted, block.inserted);
    try std.testing.expectEqual(0, block.start);
    const after = block.request(cell, held.size.size().width, .{}, 0);
    try std.testing.expectEqual(before, after.digest(previews.profile));
    _ = previews.beginRead();
    try self.showRefreshedRows(refresh);
    try std.testing.expectEqual(1, previews.retainedBlocks().len);
    try std.testing.expect(self.rowRefresh() == null);
}

test "Mermaid tile opens the history viewer and Escape restores the same feed anchor" {
    const diagrams = @import("diagram_feed.zig");
    const Ready = struct {
        fn at(_: *anyopaque, _: [32]u8) ?vaxis.Image {
            return vaxis.Image.init(42, 100, 40);
        }
        fn start(_: *anyopaque, _: diagrams.Diagrams.Ticket, _: diagrams.Request) void {
            unreachable;
        }
        fn cancel(_: *anyopaque, _: diagrams.Diagrams.Ticket) void {
            unreachable;
        }
    };
    const held = try HeldFrontend.create();
    defer held.destroy();
    try held.settle();
    held.caps.images = true;
    var previews: diagrams.Diagrams = .{ .context = held, .start = Ready.start, .cancel = Ready.cancel, .profile = .{ .renderer = "test", .backend = "test", .options = "", .fonts = "", .metrics = "" } };
    const self = &held.self;
    self.app_hooks.diagrams = &previews;
    self.app_hooks.thumbnail_at = Ready.at;
    self.app_hooks.thumbnails = fakeThumbnails;
    const key: feed_window.Key = .{ .position = 1 };
    const code = "flowchart LR\nA-->B\n";
    try held.screen.feed.append(&.{.{ .key = key, .text = .{ .bytes = code } }});
    previews.staging.add(key, 0, code);
    previews.install(&held.screen.feed, key);
    _ = try drawPictured(held);
    const before = held.screen.anchor.anchor;
    const images = self.app_content.tileImages();
    try std.testing.expectEqual(1, images.len);
    const digest = images[0].digest;
    var ctx = held.context();
    try appImage(self, &ctx, .{ .digest = digest, .at = 0, .count = 1 });
    const cover = try held.shownThroughRoot();
    try std.testing.expect(std.mem.indexOf(u8, cover, "Image 1 of 1") != null);
    try std.testing.expectEqual(42, self.image_view.props.image.?.id);
    try std.testing.expectEqual(.history, self.image_view.props.keys);
    try held.keys("\x1b");
    _ = try drawPictured(held);
    try std.testing.expect(self.history_viewing == null);
    try std.testing.expectEqualDeep(before, held.screen.anchor.anchor);
    try std.testing.expectEqual(digest, self.app_content.tileImages()[0].digest);
}

test "Mermaid runtime uploads rendered Markdown once, expands, releases and reconnects from frontend scratch" {
    const Runtime = @import("DiagramRuntime.zig");
    if (!Runtime.enabled) return error.SkipZigTest;
    const Helper = struct {
        fn at(raw: *anyopaque, digest: [32]u8) ?vaxis.Image {
            const fixture: *HeldFrontend = @ptrCast(@alignCast(raw));
            const runtime: *Runtime = @ptrCast(@alignCast(fixture.self.app_hooks.diagrams.?.context));
            return runtime.lookup(digest);
        }
        fn capture(raw: *anyopaque, body: []const u8) void {
            const batch: *@import("diagram_feed.zig").Batch = @ptrCast(@alignCast(raw));
            batch.add(.{ .position = 1 }, 0, body);
        }
        fn drawRoot(fixture: *HeldFrontend) !void {
            _ = try fixture.root.widget().draw(.{ .arena = fixture.arena.allocator(), .cell_arena = fixture.arena.allocator(), .min = .{}, .max = fixture.size, .cell_size = .{ .width = 10, .height = 20 } });
        }
        fn expectTick(fixture: *HeldFrontend, redraw: bool) !void {
            var tick = fixture.context();
            tick.redraw = false;
            try fixture.deliver(&tick, .tick);
            try std.testing.expectEqual(redraw, tick.redraw);
        }
        fn compactSearch(fixture: *HeldFrontend) !void {
            const size = fixture.size;
            defer fixture.size = size;
            fixture.size = .{ .width = 75, .height = 24 };
            var focus = fixture.context();
            try fixture.root.focusSearch(&focus);
            try drawRoot(fixture);
            try std.testing.expect(!fixture.self.app_hooks.root.sessionMain());
            try expectTick(fixture, false);
            try expectTick(fixture, false);
            try fixture.root.focusChat(&focus);
            try std.testing.expect(fixture.self.app_hooks.root.sessionMain());
            try expectTick(fixture, true);
        }
        fn placement(surface: vxfw.Surface) ?vaxis.Image.Placement {
            for (surface.buffer) |cell| if (cell.image) |image| return image.*;
            for (surface.children) |child| if (placement(child.surface)) |image| return image;
            return null;
        }
        fn wait(runtime: *Runtime) !void {
            if (runtime.task.thread == null) return error.MissingConversion;
            try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), runtime, Runtime.completed);
        }
    };
    const held = try HeldFrontend.create();
    defer held.destroy();
    try held.settle();
    held.caps.images = true;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var vx = try vaxis.init(io, a, &held.environ, .{});
    vx.caps.kitty_graphics = true;
    var bytes = std.Io.Writer.Allocating.init(a);
    defer bytes.deinit();
    defer vx.deinit(a, &bytes.writer);
    var terminal: @import("TerminalApp.zig").Attention = .{ .vx = &vx, .out = &bytes.writer };
    var attachments: composer_thumbnails = .{};
    const file = try held.tmp.dir.createFile(io, "render", .{ .read = true });
    var runtime: Runtime = .{ .io = io, .terminal = terminal.images(), .attachments = &attachments, .cache = .init(io, file, 1024 * 1024) };
    defer runtime.deinit();
    var previews: @import("diagram_feed.zig").Diagrams = undefined;
    runtime.attach(&previews);
    const self = &held.self;
    self.app_hooks.diagrams = &previews;
    self.app_hooks.thumbnail_at = Helper.at;
    self.app_hooks.thumbnails = fakeThumbnails;
    try Helper.compactSearch(held);
    try Helper.drawRoot(held);
    try Helper.expectTick(held, false);
    previews.day_ms -= std.time.ms_per_day;
    var output = std.Io.Writer.Allocating.init(a);
    defer output.deinit();
    var renderer: @import("AnswerRenderer.zig") = .{ .out = &output.writer, .destination = .{ .viewport = .unicode }, .diagrams = .{ .context = &previews.staging, .capture = Helper.capture } };
    try renderer.feed("```mermaid\nflowchart LR\nLoad --> Save\n```\n");
    try renderer.finish();
    var document: viewport.Sized(512, true) = .{};
    try document.append(output.written());
    try document.prepare();
    const key: feed_window.Key = .{ .position = 1 };
    try held.screen.feed.append(&.{.{ .key = key, .text = feed_window.Text.fromDocument(&document) }});
    previews.install(&held.screen.feed, key);
    try Helper.compactSearch(held);
    attachments.entries[0] = .{ .digest = @splat(42), .image = .init(99, 4096, 2048) };
    const denied = try drawPictured(held);
    try std.testing.expect(screenTextPoint(denied, "Load", 0, 0) != null);
    try std.testing.expect(runtime.task.thread == null);
    try std.testing.expectEqual(99, attachments.lookup(@splat(42)).?.id);
    attachments.entries[0] = null;
    const loading = try drawPictured(held);
    try std.testing.expect(screenTextPoint(loading, "Load", 0, 0) == null);
    try std.testing.expect(Helper.placement(loading) == null);
    try Helper.wait(&runtime);
    try std.testing.expectEqual(0, bytes.written().len);
    _ = try drawPictured(held);
    try std.testing.expect(std.mem.indexOf(u8, bytes.written(), ";iVBORw0KGgo") != null);
    const sent = bytes.written().len;
    const digest = self.app_content.tileImages()[0].digest;
    const first = runtime.lookup(digest).?;
    _ = try drawPictured(held);
    try std.testing.expectEqual(sent, bytes.written().len);
    try std.testing.expectEqual(0, self.held_thumbnails.count);
    var ctx = held.context();
    try appImage(self, &ctx, .{ .digest = digest, .at = 0, .count = 1 });
    try Helper.drawRoot(held);
    try Helper.wait(&runtime);
    try Helper.drawRoot(held);
    try std.testing.expectEqual(first, runtime.lookup(digest).?);
    try std.testing.expect(self.image_view.props.image.?.width > first.width);
    try held.keys("\x1b");
    _ = try drawPictured(held);
    try std.testing.expectEqual(first, runtime.lookup(digest).?);
    try std.testing.expectEqual(1, runtime.count);
    held.caps.images = false;
    _ = try drawPictured(held);
    try std.testing.expectEqual(0, runtime.count);
    try std.testing.expectEqual(2, std.mem.count(u8, bytes.written(), "\x1b_Ga=d,d=I"));
    const cursor = runtime.cache.?.cursor;
    held.caps.images = true;
    _ = try drawPictured(held);
    try Helper.wait(&runtime);
    _ = try drawPictured(held);
    try std.testing.expect(runtime.lookup(digest).?.id != first.id);
    try std.testing.expectEqual(cursor, runtime.cache.?.cursor);
    const original_caps = held.caps;
    const fallback = runtime.lookup(digest).?;
    try appImage(self, &ctx, .{ .digest = digest, .at = 0, .count = 1 });
    try Helper.drawRoot(held);
    try Helper.wait(&runtime);
    const pending = bytes.written().len;
    held.caps.backgroundReported(if (original_caps.skin() == .night) @splat(255) else @splat(0));
    held.caps.depth = .indexed;
    try Helper.drawRoot(held);
    try std.testing.expectEqual(pending, bytes.written().len);
    try std.testing.expectEqual(fallback, self.image_view.props.image.?);
    try Helper.wait(&runtime);
    try std.testing.expectEqual(held.caps.skin() == .day, runtime.job.source.request.light);
    try std.testing.expect(runtime.job.source.request.indexed);
    try Helper.drawRoot(held);
    const themed = self.image_view.props.image.?;
    try std.testing.expect(themed.width > fallback.width);
    held.caps = original_caps;
    try Helper.drawRoot(held);
    try std.testing.expectEqual(fallback, self.image_view.props.image.?);
    try std.testing.expectEqual(1, runtime.count);
    try Helper.wait(&runtime);
    try std.testing.expectEqual(held.caps.skin() == .day, runtime.job.source.request.light);
    try std.testing.expectEqual(held.caps.depth == .indexed, runtime.job.source.request.indexed);
    try Helper.drawRoot(held);
    try std.testing.expect(self.image_view.props.image.?.id != themed.id);
    try std.testing.expect(self.image_view.props.image.?.width > fallback.width);
    const original_size = held.size;
    held.size = .{ .width = 140, .height = 40 };
    try Helper.drawRoot(held);
    try std.testing.expectEqual(fallback, self.image_view.props.image.?);
    try Helper.wait(&runtime);
    const before_resize = bytes.written().len;
    held.size = .{ .width = 120, .height = 40 };
    try Helper.drawRoot(held);
    try std.testing.expectEqual(before_resize, bytes.written().len);
    try std.testing.expectEqual(fallback, self.image_view.props.image.?);
    try Helper.wait(&runtime);
    try Helper.drawRoot(held);
    try std.testing.expectEqual(1200, self.image_view.props.image.?.width);
    held.size = original_size;
    try held.keys("\x1b");
    try Helper.drawRoot(held);
    try std.testing.expectEqual(fallback, runtime.lookup(digest).?);
    runtime.detach();
    runtime.attach(&previews);
    previews.staging.add(key, 0, "flowchart LR\nLoad --> Save\n");
    previews.install(&held.screen.feed, key);
    _ = try drawPictured(held);
    try Helper.wait(&runtime);
    const before = bytes.written().len;
    previews.count = 0;
    _ = try drawPictured(held);
    try std.testing.expectEqual(before, bytes.written().len);
    try std.testing.expectEqual(0, runtime.count);

    const tall = "flowchart TD\nA --> B\nB --> C\nC --> D\nD --> E\nE --> F\nF --> G\nG --> H\nH --> I\nI --> J\nJ --> K\nK --> L\n";
    const second: feed_window.Key = .{ .position = 2 };
    try held.screen.feed.append(&.{.{ .key = second, .text = .{ .bytes = tall } }});
    previews.beginRead().add(second, 0, tall);
    previews.install(&held.screen.feed, second);
    previews.beginRead().add(key, 0, "flowchart LR\nLoad --> Save\n");
    previews.install(&held.screen.feed, key);
    _ = try drawPictured(held);
    try std.testing.expectEqual(2, previews.demand.visible);
    try Helper.wait(&runtime);
    const shown = Helper.placement(try drawPictured(held)) orelse return error.MissingTallPreview;
    const image = runtime.lookup(self.app_content.tileImages()[0].digest).?;
    try std.testing.expect(image.height > self.app_content.size.height * 40);
    try std.testing.expectEqual(1, previews.demand.count);
    try std.testing.expect(runtime.task.thread == null);
    try held.screen.feed.append(&.{.{ .key = .{ .position = 3 }, .text = .{ .bytes = @as([48]u8, @splat(10)) ++ "after\n" } }});
    for (0..2) |_| {
        try std.testing.expect(Helper.placement(try drawPictured(held)) == null);
        try std.testing.expectEqual(0, runtime.count);
    }
    for (0..50) |_| {
        self.app_content.scroll(-1);
        try std.testing.expect(Helper.placement(try drawPictured(held)) == null);
        if (runtime.task.thread != null) break;
    }
    try Helper.wait(&runtime);
    try std.testing.expect(Helper.placement(try drawPictured(held)) == null);
    try std.testing.expectEqual(1, runtime.count);
    const warm = bytes.written().len;
    const restored = for (0..self.app_content.size.height) |_| {
        self.app_content.scroll(-1);
        if (Helper.placement(try drawPictured(held))) |placement| break placement;
    } else return error.MissingRestoredPreview;
    try std.testing.expectEqual(warm, bytes.written().len);
    self.app_content.scroll(1);
    try std.testing.expect(Helper.placement(try drawPictured(held)) == null);
    try std.testing.expectEqual(1, runtime.count);
    self.app_content.scroll(-1);
    try std.testing.expectEqual(restored.img_id, Helper.placement(try drawPictured(held)).?.img_id);
    try std.testing.expectEqual(warm, bytes.written().len);
    try std.testing.expect(restored.img_id != shown.img_id);
    const crop = restored.options.clip_region orelse return error.MissingBottomCrop;
    try std.testing.expectEqual(image.height, (crop.y orelse 0) + crop.height.?);
    try std.testing.expect(crop.height.? <= 20);
}

test "error copy uses the drawn offline identity for Enter and Space and keeps refused details selectable" {
    const Offline = struct {
        fn lost(_: *anyopaque) void {
            unreachable;
        }
        fn start(_: *anyopaque, _: *vxfw.EventContext) !bool {
            return error.UnexpectedHostStart;
        }
        fn notice(_: *anyopaque) ?vxfw.Widget {
            return null;
        }
    };
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    var ctx = held.context();
    _ = self.input.append("draft");
    self.app_hooks.host = .{ .context = held, .held = TestHost.always, .lost = Offline.lost, .startable = TestHost.never, .start = Offline.start, .notice = Offline.notice };
    const explanation = @import("failure_presentation.zig").describe(.{ .subject = .{ .model = .{ .operation = 9, .attempt = 1 } }, .observed_at = 86400, .evidence = null }, .{ .legacy_code = "provider_authentication_backend_failed" });
    const key: feed_window.Key = .{ .position = 7 };
    try held.screen.feed.append(&.{.{ .key = key, .ended_turn = 8, .error_copy = .{ .session = "k7m2qx".*, .explanation = explanation }, .text = .{ .bytes = "× Rui couldn't get credentials for the provider\n" } }});
    _ = try held.draw();
    try appFocusFeed(self, &ctx);
    self.feedEntered();
    for ([_]u21{ vaxis.Key.enter, ' ' }, 1..) |keycode, count| {
        _ = try held.draw();
        try std.testing.expect(self.app_content.focusedError() != null);
        try std.testing.expect(self.feedKey(.close) == .overview);
        try std.testing.expect(self.feedKey(.open) == .compose);
        try held.deliver(&ctx, .{ .key_press = .{ .codepoint = keycode } });
        try std.testing.expectEqual(count, clipboardCount(&ctx));
        try std.testing.expect(std.mem.endsWith(u8, lastClipboard(&ctx).?, "rui diagnostics show --session k7m2qx --operation 9 --attempt 1"));
        try say_text.expect("Copy requested", self.notice.current(self.nowMs()).?);
        try std.testing.expectEqualStrings("draft", self.input.composition().bytes);
        try std.testing.expectEqual(key, self.app_content.selectedSpot().?.key);
    }
    var tiny: [8]u8 = undefined;
    var limited: std.Io.Writer = .{ .buffer = &tiny, .vtable = &.{ .drain = std.Io.Writer.failingDrain, .flush = std.Io.Writer.noopFlush } };
    self.app_hooks.clipboard.out = &limited;
    _ = try held.draw();
    try held.deliver(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.enter } });
    try std.testing.expectEqual(Screen.ViewKind.details, held.screen.view);
    try std.testing.expectEqualStrings(lastClipboard(&ctx).?, held.screen.shownPage().text());
    try std.testing.expectEqual(2, clipboardCount(&ctx));
}

test "error copy refusal owns its details page and one Escape restores the draft" {
    const Prior = enum { none, requests, command };
    for (std.enums.values(Prior)) |prior| for ([_][]const u8{ "", "kept draft" }) |draft| for ([_]bool{ false, true }) |mouse| {
        errdefer std.debug.print("prior={s} draft={s} mouse={}\n", .{ @tagName(prior), draft, mouse });
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        if (draft.len != 0) {
            try held.keys(draft);
            try held.keys("\x1b[D");
        }
        const before = self.input.snapshot();
        if (prior != .none) {
            const file = try held.tmp.dir.createFile(std.testing.io, "prior", .{ .read = true });
            defer file.close(std.testing.io);
            try file.writePositionalAll(std.testing.io, "Previous page\n", 0);
            self.saved_requests.offer(.{ .nanoseconds = 1 }, "09:00", "22222222-89ab-4cde-8012-0123456789ab");
            self.chat.inspection.update(.{ .chose = if (prior == .requests) .requests else .command });
            _ = try held.screen.show(.{ .inspection = .{ .io = std.testing.io, .file = file } });
            _ = try held.draw();
            if (prior == .requests and draft.len == 0) try std.testing.expect(self.menu.shown != null);
            try held.self.showLatestPage();
        }
        const kind = self.chat.status().inspection;
        const failure: View.ErrorCopy = .{ .session = "k7m2qx".*, .explanation = @import("failure_presentation.zig").legacy(.{ .legacy_code = "retry_exhausted" }) };
        try held.screen.feed.append(&.{.{ .key = .{ .position = 7 }, .ended_turn = 8, .error_copy = failure, .text = .{ .bytes = "× Retries ran out\n" } }});
        var ctx = held.context();
        var tiny: [8]u8 = undefined;
        var limited: std.Io.Writer = .{ .buffer = &tiny, .vtable = &.{ .drain = std.Io.Writer.failingDrain, .flush = std.Io.Writer.noopFlush } };
        self.app_hooks.clipboard.out = &limited;
        _ = try held.draw();
        if (mouse) {
            try std.testing.expectEqual(1, self.app_content.drawn.errors.len);
            const at = self.app_content.drawn.errors[0].rect;
            for ([_]vaxis.Mouse.Type{ .press, .release }) |event| try self.app_content.widget().handleEvent(&ctx, .{ .mouse = .{ .row = @intCast(at.row), .col = @intCast(at.col), .button = .left, .mods = .{}, .type = event } });
        } else {
            try appFocusFeed(self, &ctx);
            self.feedEntered();
            _ = try held.draw();
            try held.deliver(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.enter } });
        }
        self.app_hooks.clipboard.out = null;
        _ = try held.draw();
        try std.testing.expect(self.requestList() == null and self.menu.shown == null);
        try std.testing.expectEqual(Screen.ViewKind.details, held.screen.view);
        try std.testing.expect(self.app_hooks.root.input().draftFocused());
        try std.testing.expectEqualDeep(kind, self.chat.status().inspection);
        for ([_]vaxis.Mouse.Type{ .press, .drag, .release }) |event| try self.app_document.widget().handleEvent(&ctx, .{ .mouse = .{ .row = 0, .col = if (event == .press) 0 else 8, .button = .left, .mods = .{}, .type = event } });
        try std.testing.expectEqual(1, clipboardCount(&ctx));
        try std.testing.expect(std.mem.indexOf(u8, held.screen.shownPage().text(), lastClipboard(&ctx).?) != null);
        if (draft.len == 0) try held.keys("\r");
        try std.testing.expect(self.pending.command() == null and self.submission.core.retry == null);
        try held.keys("\x1b");
        try std.testing.expectEqual(Screen.ViewKind.feed, held.screen.view);
        try std.testing.expect(self.presence == .here and held.left == null);
        try std.testing.expectEqualDeep(before, self.input.snapshot());
    };
}

test "late width answer restages retained text, links and diagrams as a fresh draw after selection" {
    const diagram = @import("diagram_feed.zig");
    const NoImage = struct {
        fn start(_: *anyopaque, _: diagram.Diagrams.Ticket, _: diagram.Request) void {}
        fn cancel(_: *anyopaque, _: diagram.Diagrams.Ticket) void {}
    };
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    const window = &held.screen.feed;
    var previews: diagram.Diagrams = .{ .context = held, .start = NoImage.start, .cancel = NoImage.cancel, .profile = .{ .renderer = "test", .backend = "test", .options = "", .fonts = "", .metrics = "" } };
    self.app_hooks.diagrams = &previews;
    const key: feed_window.Key = .{ .position = 1 };
    const tail: feed_window.Key = .{ .position = 2 };
    const code = "flowchart LR\nA-->B\n";
    const cluster = "🧑‍🧑‍🧑‍🧑‍🧑";
    const source = TerminalText.user_message_on ++ cluster ++ " 👩‍💻 " ++ TerminalText.link_open ++ "https://r.dev" ++ TerminalText.link_end ++ "LINK" ++ TerminalText.link_close ++ "\n" ++ TerminalText.user_message_off ++ code;
    try seedFeed(held.screen, source);
    try seedFeed(held.screen, "FOLLOW\n");
    try window.tools.set(key, .{ .open = true, .parts = .{ .output = true } });
    self.files.inspection = try held.tmp.dir.createFile(std.testing.io, "rows", .{ .read = true });
    defer self.files.inspection.close(std.testing.io);
    try self.files.inspection.writePositionalAll(std.testing.io, source ++ "FOLLOW\n", 0);
    held.screen.anchor.apply(.{ .pin = .{ .key = key } });
    _ = try held.draw();
    try std.testing.expect(self.rowRefresh() == null);
    for ([_]vaxis.gwidth.Method{ .unicode, .wcwidth, .unicode }) |method| {
        const previous = held.caps.width;
        held.caps.width = method;
        _ = try held.draw();
        self.job = .{ .request = .{ .read = readOf(self, .images), .width_method = previous } };
        const read = chat_core.Read.start(&self.chat, .images, null, null);
        const stale = read.complete(&self.chat, .{
            .report = .{ .end = .complete },
            .watch = self.watch(.complete),
            .presentation = .{ .asked = self.pageAsked(), .restoring = false, .landed = false },
        }).?;
        try std.testing.expect(stale.plan.retry and stale.applied == .none);
        const refresh = self.rowRefresh().?;
        try std.testing.expectEqual(key, refresh.key);
        const point: feed_window.Point = .{ .key = key, .offset = 0 };
        self.app_content.selection = .{ .press = .{ .row = 0, .col = 0 }, .pointer = .{ .row = 0, .col = 1 }, .size = held.size.size(), .anchor = .{ .start = point, .end = point }, .head = .{ .start = point, .end = point }, .phase = .dragging };
        const revision = window.revision;
        try self.showRefreshedRows(refresh);
        try std.testing.expectEqual(revision, window.revision);
        try std.testing.expect(self.rowRefresh() == null);
        self.app_content.selection = null;
        self.job.request.width_method = method;
        self.job.result.row_count = 1;
        previews.beginRead().add(key, 1, code);
        self.job.result.rows[0] = .{ .key = key, .offset = 0, .length = source.len, .tight = false };
        try self.showRefreshedRows(refresh);
        const next = self.rowRefresh().?;
        try std.testing.expectEqual(tail, next.key);
        self.job.result.rows[0] = .{ .key = tail, .offset = source.len, .length = "FOLLOW\n".len, .tight = false };
        try self.showRefreshedRows(next);
        const cold = try HeldFrontend.create();
        defer cold.destroy();
        cold.caps.width = method;
        _ = try cold.draw();
        try seedFeed(cold.screen, source);
        try seedFeed(cold.screen, "FOLLOW\n");
        try std.testing.expectEqualStrings(cold.screen.feed.document.text(), window.document.text());
        try std.testing.expectEqual(cold.screen.feed.retained(tail).?.offset, window.retained(tail).?.offset);
        try std.testing.expectEqual(key, held.screen.anchor.anchor.at.key);
        try std.testing.expect(window.expansions().shown(key).parts.output);
        const block = previews.retainedBlocks()[0];
        try std.testing.expectEqualStrings(code, window.document.text()[block.start..block.end]);
        const frame = try held.renderScreen(try held.draw());
        var links: usize = 0;
        var wide = false;
        for (frame.buf) |cell| {
            links += @intFromBool(std.mem.eql(u8, cell.link.uri, "https://r.dev"));
            wide = wide or std.mem.eql(u8, cell.char.grapheme, cluster);
        }
        try std.testing.expectEqual(4, links);
        try std.testing.expectEqual(method == .unicode, wide);
        try std.testing.expect(self.rowRefresh() == null);
    }
}

test "late width rejects a pending tool read and retries only the current expansion" {
    for ([_]bool{ false, true }) |superseded| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        const key: feed_window.Key = .{ .position = 1 };
        try seedFeed(held.screen, "Tool\n");
        _ = try held.draw();
        const request: Asks.Request = .{ .target = .{ .tool = .{ .key = key, .open = true } }, .asked = self.pageAsked() };
        self.chat.asks.reading = request;
        self.job = .{ .request = .{ .read = .{ .tool = request.target }, .width_method = .wcwidth } };
        try startReader(held, RowWorkers.ok);
        if (superseded) self.chat.update(.{ .open = .{ .target = .{ .tool = .{ .key = key, .open = false } }, .asked = self.pageAsked() } });
        held.caps.width = .unicode;
        _ = try held.draw();
        try self.settleReader();
        try std.testing.expect(!held.screen.feed.tools.isOpen(key));
        try std.testing.expectEqual(!superseded, (try self.nextRead(.allow_margin)).?.open.target.tool.open);
    }
}
