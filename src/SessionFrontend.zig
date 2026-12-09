const std = @import("std");
const Caps = @import("terminal.zig").Caps;
const activity_facts = @import("activity_facts.zig");
const connection_names = @import("connection_names.zig");
const provider_route = @import("provider_route.zig");
const host_endpoint = @import("host_endpoint.zig");
const utf8_validation = @import("utf8_validation.zig");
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
const read_diagnostic = @import("read_diagnostic.zig");
const chat_core = @import("chat_core.zig");
const feed_reads = @import("feed_reads.zig");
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
const QueueHorizon = @import("queue_horizon.zig");
const queue_lifecycle = @import("queue_lifecycle.zig");
const status_page = @import("status_page.zig");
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
/// The draft images' thumbnails the composer draws this frame.
thumbnails_shown: composer_thumbnails.Shown = @splat(null),
/// The images this frame's thumbnails were reconciled for: the draft's images, then the history images the feed showed.
held_thumbnails: composer_thumbnails.Holding = .{},
/// The place of the draft image opened big, while one is.
viewer: image_viewer.Viewer = .{},
/// The sent message's image opened big, by the tile it was clicked from, while one is. Opening a draft image clears it.
history_viewing: ?FeedView.Opened = null,
/// The draft image tile the keyboard has selected, while one is.
tiles: image_tiles.Selection = .{},
image_view: @import("ImageViewer.zig") = .{},
app_screen: AppScreen.Session = undefined,
app_preview: DocumentView = undefined,
app_consent: ActionConsent = .{},
app_card: PermissionCard = undefined,
app_palette: Palette = .{ .menu = undefined },
/// The list of running background tools opened from `& N`, its rows as last read, and the widget that draws them.
tools: background_list.State = .{},
tool_rows: background_list.Rows = .{},
app_tools: BackgroundTools = undefined,
app_info: ChatInfo = undefined,
/// The slash command and chat info save waiting for the reader to stop.
pending: pending_command.Pending = .{},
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
after_upgrade: session_upgrade.Chat = .{},
job: Job = .{},
pace: FeedPolicy.Pace = .{},
/// The ticket the scan under way answers when it ends. A scan started before host_link asked carries none.
answering_read: ?host_link.Ticket = null,
reading: struct {
    opening: feed_reads.Opening = .{},
    fills: FeedPolicy.Fills = .{},
    diagnostic: read_diagnostic.Owed(protocol_reply.ReadFailure) = .{},
} = .{},
inspection: chat_core.Inspecting(Inspection) = .{ .inspected = .requests },
panel: chat_panel.Panel = .{},
queue: QueueHorizon = .{},
live: struct {
    calls: protocol.CallActivity = .{},
    work: protocol.session_work.Work = .idle,
} = .{},
unseen: feed_reads.Unseen = .{},
open_group: @import("activity_group.zig").OpenGroup = .{},
asks: Asks = .{},
presence: departure.Presence = .here,
notice: session_chrome.Board(notice_capacity) = .{},
/// The last key was an Escape that asked once to clear the chat box; any other key disarms it.
clear_arm: session_keys.ClearArm = .{},
failures: held_failure.Hold(failure_capacity) = .{},
chrome: SessionChrome = undefined,
line: reads.Line = .{},
hint: session_line.Hint = .{},

const rejection_suffix = session_notice.rejection_suffix;
const too_large_advice = "\nUnset or shorten them in another shell, then run rui request recover there.";
const failure_capacity = @max(
    session_notice.max_line_bytes,
    "! ".len + client.Environment.too_large_bytes + too_large_advice.len,
);
const notice_capacity = 2048;

test "a read freezes its viewport width method for live and historical answers" {
    const screen = try std.testing.allocator.create(Screen);
    defer std.testing.allocator.destroy(screen);
    var environment = try std.testing.environ.createMap(std.testing.allocator);
    defer environment.deinit();
    try screen.init(std.testing.io, &environment, false);
    defer screen.deinit();
    var self: Self = .{ .init = undefined, .store = "unused", .session = "unused", .directory = "unused", .files = undefined, .command = undefined, .screen = screen };
    var caps: Caps = .{};
    self.app_hooks.caps = &caps;
    self.init.io = std.testing.io;
    self.app_content = .{ .window = &screen.feed, .anchor = &screen.anchor };
    self.submission = .{ .io = std.testing.io, .store = "unused", .directory = "unused", .input = &self.input, .environment = .empty, .core = .{ .destination = .{ .existing = "unused" } } };
    for (std.enums.values(@import("ConversationViewport.zig").Method)) |method| {
        screen.setWidth(method);
        for ([_]ReadPhase{ .activity, .message }) |phase| {
            const job = self.freeze(phase);
            try std.testing.expectEqual(method, job.request.width_method);
        }
    }
}

test "an opened chat of any tool profile in ask mode starts no Configure while its settings land and frames tick" {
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
    for (profiles) |profile| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        Configure.calls = 0;
        self.app_hooks.configure = Configure.run;
        const session = self.panel.status.taking().page;
        status_page.sample(session);
        session.permission = .ask;
        session.tools = try @import("command_input.zig").ToolsField.of(profile.allowed);
        session.loaded_tools = try @import("command_input.zig").ToolsField.of(profile.loaded);
        self.job.env.status_taken = session;
        self.job.result.status = true;
        try self.applyStatus();
        for (0..3) |_| try held.settle();
        try std.testing.expectEqual(@as(usize, 0), Configure.calls);
        try std.testing.expectEqual(.idle, self.panel.saveEffect());
        try std.testing.expect(self.pending.edit() == null);
        try std.testing.expect(!self.inspection.running());
    }
}

fn freeze(self: *Self, phase: ReadPhase) *Job {
    std.debug.assert(self.reader.thread == null);

    self.job = .{
        .env = .{ .init = self.init, .home = self.home, .store = self.store, .session = self.session, .files = self.files, .command = self.command, .configure = self.app_hooks.configure, .requests = self.requests, .status = self.status, .interrupted = self.interrupted, .images = if (self.lender.image_store) |get| get(self.lender.context) else null },
        .request = .{ .colour = self.screen.colour, .unicode_script = self.viewCaps().drawsUnicode(), .width_method = self.screen.vx.caps.unicode, .tiles = self.tilesAllowed(), .phase = phase, .cursor = self.scanCursor(), .opening = self.reading.opening.owing(), .queued_line = self.queue.lineAdmission(), .inspection_kind = self.inspection.kind(), .line_read = self.line.moment(), .provider = if (self.line.connectionName()) |name| name.* else null, .opened = self.screen.feed.openRows() },
    };

    const job = &self.job;
    job.request.local_message_key = self.submission.facts().message_key orelse self.submission.facts().last_key;
    if (self.reading.opening.feedRead(phase == .activity) == .opening) job.request.accepted = self.submission.facts().probe;
    if (phase == .inspection and self.inspection.kind() == .requests) if (self.lender.configure_keys) |keys| {
        job.request.configure_count = keys(self.lender.context, &job.request.configure_keys);
    };
    if (phase == .activity or phase == .permission) {
        const status = self.panel.statusRead();
        job.request.open_status = status.owed;
        job.request.watch_status = self.statusShown();
        job.request.read_tools = self.tools.shown();
        job.env.status_shown = status.shown;
        job.env.status_taken = status.taking;
        job.env.status_actions = self.files.actions[status.slot];
    }
    if (phase == .activity or phase == .permission) {
        job.request.feed_read = self.reading.opening.feedRead(phase == .activity);
        job.request.feed_page = FeedPolicy.request(job.request.feed_read, self.feedState());
    }
    // A catch-up page reads only up to the end frozen when its sweep began, so it cannot answer
    // news that came after; the owed read waits for the sweep to finish and starts a fresh one.
    if (phase == .activity and job.request.feed_read == .scan and !self.pace.sweeping()) {
        if (self.lender.take_chat_read) |take| self.answering_read = take(self.lender.context);
    }
    return job;
}

test "reader freezes borrowed HOME independently of process initialization" {
    const screen = try std.testing.allocator.create(Screen);
    defer std.testing.allocator.destroy(screen);
    var environment = try std.testing.environ.createMap(std.testing.allocator);
    defer environment.deinit();
    try screen.init(std.testing.io, &environment, false);
    defer screen.deinit();
    const self = try std.testing.allocator.create(Self);
    defer std.testing.allocator.destroy(self);
    var caps: Caps = .{};
    for ([_][]const u8{ "", "/home/a b" }) |home| {
        for (std.enums.values(ReadPhase)) |phase| {
            self.* = .{ .init = undefined, .home = home, .store = "unused", .session = "unused", .directory = "unused", .files = undefined, .command = undefined, .screen = screen };
            self.app_hooks.caps = &caps;
            self.init.io = std.testing.io;
            self.app_content = .{ .window = &screen.feed, .anchor = &screen.anchor };
            self.submission = .{ .io = std.testing.io, .store = "unused", .directory = "unused", .input = &self.input, .environment = .empty, .core = .{ .destination = .{ .existing = "unused" } } };
            const job = self.freeze(phase);
            self.home = "/changed-after-freeze";
            try std.testing.expectEqualStrings(home, job.env.home);
            try std.testing.expectEqual(home.ptr, job.env.home.ptr);
        }
    }
}

pub const SkillRead = *const fn (client.ReadContext, std.mem.Allocator, []const u8, []const u8, []const u8) anyerror!skill_suggestions.Page;

fn clientSkills(read: client.ReadContext, gpa: std.mem.Allocator, store: []const u8, session: []const u8, prefix: []const u8) !skill_suggestions.Page {
    return read.requests().skillSuggestions(gpa, store, .{ .session = session }, prefix);
}

const SkillJob = struct {
    run: SkillRead = clientSkills,
    gpa: std.mem.Allocator = undefined,
    store: []const u8 = "",
    session: []const u8 = "",
    ask: skill_completion.Ask = .{ .read = 0, .prefix = .{} },
    page: ?skill_suggestions.Page = null,

    fn work(raw: *anyopaque, task: *Task) !void {
        const job: *SkillJob = @ptrCast(@alignCast(raw));
        job.page = try job.run(task.readContext(), job.gpa, job.store, job.session, job.ask.name());
    }
};

fn serviceSkills(self: *Self) !bool {
    var changed = false;
    if (self.skill_task.thread != null) {
        if (!self.skill_task.completed()) return false;
        const outcome = self.skill_task.join();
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
        changed = true;
    }
    const draft = self.input.composition();
    const word = skill_completion.skillWordAt(draft.bytes, draft.cursor);
    const ask = self.skills.next(if (word) |at| at.name(draft.bytes) else null, self.upgradeHeld() or self.hostHeld()) orelse return changed;
    self.skill_job = .{ .run = self.skill_read, .gpa = self.init.gpa, .store = self.store, .session = self.session, .ask = ask };
    self.skill_task.start(self.init.io, &self.skill_job, SkillJob.work) catch |err| {
        _ = self.skills.end(ask, .{ .failed = .{} }, null);
        return err;
    };
    return changed;
}

fn dropSkills(self: *Self) ?anyerror {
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

fn launch(self: *Self, job: *const Job, worker: Task.Run) !void {
    std.debug.assert(self.reader.thread == null and job == &self.job);
    try self.reader.start(self.init.io, &self.job, worker);
}

/// The image digests of the history rows on screen, for the draft store's sweep to keep.
pub fn heldHistoryImages(self: *const Self) feed_window.Window.HeldImages {
    return self.screen.feed.heldImages();
}

pub const Lender = struct {
    context: *anyopaque,
    /// The folder where `AppHooks.keep_image` keeps each pasted image, in a file named by its digest.
    image_directory: []const u8 = "",
    step: *const fn (context: *anyopaque, work: protocol.session_work.Kind, input: overview_view.ConversationInput) anyerror!overview_view.IntentAdmission,
    service: *const fn (context: *anyopaque) anyerror!bool,
    line: *const fn (context: *anyopaque, can_stop: bool) Said,
    observed: *const fn (context: *anyopaque, snapshot: session_list.Snapshot, opening: bool) anyerror!void,

    upgrade: *const fn (context: *anyopaque) session_upgrade.Upgrade,
    archive_state: ?*const fn (*anyopaque) ChatInfo.SaveState = null,
    configure_keys: ?*const fn (*anyopaque, *[overview_view.max_requests]@import("configure_outcome.zig").Original) usize = null,
    configure_latest: ?*const fn (*anyopaque) ?@import("configure_outcome.zig").Original = null,
    models: ?*const fn (*anyopaque) ModelChoice.Snapshot = null,
    ask_models: ?*const fn (*anyopaque) void = null,
    /// Who paces this chat's scans now; null when nothing links it, so it paces them itself.
    chat_reads: ?*const fn (*anyopaque) overview_view.ChatReads = null,
    /// The draft image store that history reads write shown images into; null leaves tiles off.
    image_store: ?*const fn (*anyopaque) ?draft_image_store.Store = null,
    /// Takes the read host_link owes this chat, for the scan starting now to answer.
    take_chat_read: ?*const fn (*anyopaque) ?host_link.Ticket = null,

    pub const Said = overview_view.Said;
};

/// What the viewer shows: a draft image by its place in the draft, or a sent message's image by its feed tile.
const Viewing = union(enum) { draft: usize, history: FeedView.Opened };

pub const Outcome = departure.Outcome;

pub fn begin(self: *Self, init: std.process.Init, store: []const u8, session: []const u8, directory: []const u8, files: Files, command: Command, requests: Requests, status: Status, screen: *Screen, interrupted: *client.Cancellation, lender: Lender) void {
    self.* = .{ .init = init, .home = init.environ_map.get("HOME") orelse "", .store = store, .session = session, .directory = directory, .files = files, .command = command, .requests = requests, .status = status, .screen = screen, .interrupted = interrupted, .lender = lender };
    self.startInput();
    self.submission = .{ .io = init.io, .store = store, .directory = directory, .image_directory = lender.image_directory, .input = &self.input, .environment = .{ .map = init.environ_map }, .core = .{ .destination = if (session.len == 0) .prospective else .{ .existing = session }, .retain_message = true } };
    self.app_content = .{ .window = &screen.feed, .anchor = &screen.anchor, .handler = .{ .userdata = self, .on_open = appOpen, .on_external = appExternal, .on_notice = appNotice, .on_scroll = appDragScroll, .on_click = appClick, .on_fold = appFold, .on_retry = appRetry, .on_image = appImage, .quote = .{ .begin = appQuoteBegin, .insert = appQuoteInsert } } };
    self.app_input = .{ .composer = .{ .editor = self.input.editor() } };
    self.app_document = .{ .handler = .{ .userdata = self, .on_open = appOpen, .on_notice = appNotice, .on_scroll = appDragScroll } };
    self.app_body = .{ .shown = self.app_content.widget() };
    self.app_screen = .{ .content = &self.app_body, .input = self.app_input.widget(), .userdata = self, .on_event = appEvent };
}

/// Queue an exact public Activity target after this Session opens.
pub fn revealActivity(self: *Self, key: feed_window.Key) void {
    _ = self.asks.update(.{ .reveal = key });
}

pub fn openDraft(self: *Self, creation: FirstCreation, retained: ?session_drafts.Draft) void {
    std.debug.assert(self.session.len == 0);
    self.prospective = creation;
    self.reading.opening.on(.draft);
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
    /// Keeps a pasted image's bytes in the draft image store, named by its digest.
    keep_image: ?*const fn (*anyopaque, Input.Image, []const u8) anyerror!void = null,
    /// Brings the terminal's thumbnails in line with the held images and returns the draft's, in order.
    thumbnails: ?*const fn (*anyopaque, []const feed_window.Image) composer_thumbnails.Shown = null,
    /// Lets the thumbnails read again the held images whose bytes could not be read, once a feed read has ended.
    thumbnails_retry: ?*const fn (*anyopaque) void = null,
    /// The thumbnail the terminal holds for a history image by its digest, as the last reconcile left it.
    thumbnail_at: ?*const fn (*anyopaque, [32]u8) ?vaxis.Image = null,
    notice: ?Say = null,
};

fn viewCaps(self: *const Self) Caps {
    return self.app_hooks.caps.*;
}

/// Whether reads ask for history tiles: the terminal places images at a known cell size, as its owner reads it into the caps.
fn tilesAllowed(self: *const Self) bool {
    return self.viewCaps().placesImages();
}

/// Drops any pointer selection; true when one was dropped.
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

fn hiddenFrame(raw: *anyopaque) void {
    const self: *Self = @ptrCast(@alignCast(raw));
    self.app_content.retireFrame();
    _ = self.cancelSelections(.interaction);
}

fn focusChanged(raw: *anyopaque) void {
    const self: *Self = @ptrCast(@alignCast(raw));
    _ = self.cancelSelections(.selection);
    _ = self.footer.update(.drop);
    self.notice.update(.dismiss);
}

fn modalFocus(raw: *anyopaque) bool {
    const self: *Self = @ptrCast(@alignCast(raw));
    return self.panel.covers(self.app_info.standaloneOpen());
}

fn acceptsTab(raw: *anyopaque) bool {
    const self: *Self = @ptrCast(@alignCast(raw));
    const pick = self.menu.drawnPick() orelse return false;
    return !self.app_consent.asking() and self.input.composition().bytes.len != 0 and self.acceptingRow(self.menuSource(), .{ .pick = pick }) != null;
}

fn focusCandidates(raw: *anyopaque, items: *[std.enums.values(@import("app_input.zig").Target).len]Root.Candidate) Root.Projection {
    const self: *Self = @ptrCast(@alignCast(raw));
    const candidates = [_]Root.Candidate{
        .{ .target = .input, .widget = self.app_input.composer.widget() },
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
    return .{ .len = candidates.len, .modal = self.panel.covers(self.app_info.standaloneOpen()) };
}

pub fn attach(self: *Self, hooks: AppHooks) vxfw.Widget {
    self.app_hooks = hooks;
    if (hooks.notice) |said| self.notice.update(.{ .post = said }) else self.notice.update(.withdraw);
    hooks.root.ownSessionFocus(.{ .context = self, .changed = focusChanged, .hidden_frame = hiddenFrame, .cancel_pointer = cancelPointerSelection, .accepts_tab = acceptsTab, .modal = modalFocus, .cover = imageCover, .candidates = focusCandidates, .clipboard = .{ .target = clipboardTarget, .paste = pasteClipboard } });
    self.app_info = .{ .backend = self.infoBackend(), .home = self.home };
    if (self.prospective == null) if (hooks.drafts) |drafts| if (drafts.take(self.init.gpa, self.session)) |draft| {
        defer self.init.gpa.free(draft.snapshot.bytes);
        self.input.restoreWithImages(draft.snapshot, draft.images);
    };
    self.screen.setWidth(self.viewCaps().measure());
    self.app_preview = .{ .more = true, .handler = .{ .userdata = self, .on_notice = appNotice, .on_scroll = appDragScroll, .on_click = appPreviewClick } };
    self.app_card = .{ .consent = &self.app_consent, .body = self.app_preview.widget(), .userdata = self, .on_decision = appDecision };
    self.app_palette = .{ .menu = &self.menu, .userdata = self, .on_select = appSelectCommand };
    self.app_tools = .{ .state = &self.tools, .rows = &self.tool_rows, .userdata = self, .on_stop = toolStopClick };
    self.chrome = .init(.{ .userdata = self, .key = chromeClick(.needs), .stop = chromeClick(.{ .action = .stop }), .back = chromeClick(.{ .action = .close }), .latest = chromeClick(.{ .action = .latest }), .status_page = chromeClick(.status), .details = chromeClick(.details), .tools = chromeClick(.tools), .pick = chromeClick(.footer_pick), .close = chromeClick(.footer_close), .connection = chromeClick(.{ .footer = .connection }), .model = chromeClick(.{ .footer = .model }), .effort = chromeClick(.{ .footer = .effort }) });
    return self.widget();
}

/// Reports an event to the info panel, and runs the read it owes at once.
fn toPanel(self: *Self, event: chat_panel.Panel.Event) void {
    if (self.panel.update(event) == .poll_now) self.pace.update(.poll_now);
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
        if (self.footer.waitsForModels()) if (self.lender.ask_models) |ask| ask(self.lender.context);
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

/// The served connections, when the chat can tell.
fn knownServed(self: *const Self) ?@import("connection_names.zig").NameSet {
    const served = self.app_hooks.connections orelse return null;
    return served(self.app_hooks.context);
}

fn firstReady(self: *const Self) bool {
    const draft = self.prospective orelse return true;
    const served = self.knownServed();
    return draft.ready(if (served) |*names| names else null);
}

fn footerFacts(self: *const Self) ?@import("session_line.zig").Facts {
    const served = self.servedConnections();
    if (self.prospective) |*draft| {
        const known = self.knownServed();
        return self.line.footer(.{ .home = self.home, .served = &served, .updating = false, .draft = draft.footer(if (known) |*names| names else null, self.firstPending()) });
    }
    return self.line.footer(.{ .home = self.home, .served = &served, .updating = info_save.currentUnknown(self.panel.saveEffect()) });
}

fn configureIntent(buffer: []u8, edit: ChatInfo.Edit) []const u8 {
    var out = std.Io.Writer.fixed(buffer);
    const value: []const u8 = switch (edit) {
        .effort => |effort| if (effort) |value| @tagName(value) else "model default",
        .permission => |permission| @tagName(permission),
        .model, .label => |text| text,
        .tools => return "tools (see the saved request)",
    };
    out.print("{s}: ", .{@tagName(edit)}) catch return "configuration (see the saved request)";
    var safe: TerminalText = .{ .mode = .line };
    safe.feed(&out, value) catch return "configuration (see the saved request)";
    safe.finish(&out) catch return "configuration (see the saved request)";
    return out.buffered();
}

fn reserveConfigure(self: *Self, intent: []const u8, remember_chat: bool) !overview_view.IntentAdmission {
    var reservation: @import("configure_outcome.zig").Intent = .{ .text = intent };
    if (remember_chat and self.app_hooks.defaults_revision != null) if (self.line.connectionName()) |connection| {
        reservation.remember = .{ .connection = connection.*, .revision = self.preferencesRevision() };
    };
    return self.lender.step(self.lender.context, self.shownWork(), .{ .configure = .{ .reserve = reservation } });
}

fn finishConfigure(self: *Self, completion: @import("configure_outcome.zig").Completion) !void {
    if (self.panel.saveEffect() != .configure) return;
    _ = try self.lender.step(self.lender.context, self.shownWork(), .{ .configure = .{ .completed = completion } });
    self.toPanel(.{ .save = .{ .edit_done = completion.settled() } });
}

fn configureJob(self: *const Self) bool {
    return self.job.request.info != null or self.job.request.info_slash;
}

fn configuresLine(text: []const u8) bool {
    return switch (slash_commands.parse(text)) {
        .command => |command| command.name == .effort or command.name == .rename or command.name == .@"reload-skills",
        else => false,
    };
}

fn settleConfigure(self: *Self) !void {
    return self.finishConfigure(self.job.result.configure);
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
            frontend.toPanel(.{ .save = .{ .started = .edit } });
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
        fn copy(raw: *anyopaque, _: *vxfw.EventContext) !void {
            const frontend = owner(raw);
            try frontend.infoMaySave();
            try frontend.clickCommand("/copy");
            frontend.toPanel(.{ .save = .{ .started = .copy } });
        }
        fn models(raw: *anyopaque) ModelChoice.Snapshot {
            const frontend = owner(raw);
            return if (frontend.lender.models) |read_models| read_models(frontend.lender.context) else .{};
        }
        fn askModels(raw: *anyopaque) void {
            const frontend = owner(raw);
            if (frontend.lender.ask_models) |ask| ask(frontend.lender.context);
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
            break :draft creation.settings(if (known) |*names| names else null, self.servedConnections(), self.firstPending());
        } else null,
        .save = self.infoSaveState(),
        .configure_latest = if (self.lender.configure_latest) |latest| latest(self.lender.context) else null,
    };
}

fn infoSaveState(self: *Self) ChatInfo.SaveState {
    if (self.panel.saveEffect() == .archive) return if (self.lender.archive_state) |read_state| switch (read_state(self.lender.context)) {
        .idle, .pending => .pending,
        .saved => .saved,
        .failed, .unconfirmed => .failed,
    } else .pending;
    return info_save.saveState(self.panel.saveEffect());
}

pub fn archiveAnswered(self: *Self, result: overview_view.ArchiveResult) void {
    if (self.panel.saveEffect() != .archive or !std.mem.eql(u8, self.session, &result.request.reference)) return;
    self.toPanel(.{ .save = .{ .archive_answered = switch (result.outcome) {
        .requested => .requested,
        .failed, .unconfirmed => .failed,
    } } });
}

fn infoMaySave(self: *const Self) !void {
    return info_save.maySave(.{ .host = self.hostHeld(), .upgrade = self.upgradeHeld(), .opening = self.reading.opening.owing(), .command = self.commandActive(), .intent = self.submission.facts().view != null, .saving = info_save.saving(self.panel.saveEffect()) });
}

fn showSubmissionFailure(self: *Self) !void {
    self.dropMessageRequest();
    const file = self.files.details;
    try file.setLength(self.init.io, 0);
    try self.init.io.vtable.fileSeekTo(self.init.io.userdata, file, 0);
    var buffer: [4096]u8 = undefined;
    var output = file.writerStreaming(self.init.io, &buffer);
    try reads.writeSubmission(self.submission.facts().view, if (self.heldFailure()) |failure| failure.page else null, &output.interface);
    try output.flush();
    try self.screen.showFile(self.init.io, file, .details);
}

const Click = union(enum) {
    action: ConversationAction,
    status,
    footer: session_chrome.FooterField,
    footer_pick,
    footer_close,
    details,
    needs,
    tools,
};

fn chromeClick(comptime click: Click) *const fn (*anyopaque, *vxfw.EventContext) anyerror!void {
    return struct {
        fn run(raw: *anyopaque, ctx: *vxfw.EventContext) !void {
            const self: *Self = @ptrCast(@alignCast(raw));
            if (self.presence != .here) return;
            self.notice.update(.dismiss);
            switch (click) {
                .action => |action| try self.perform(action),
                .status => try self.openInfo(ctx),
                .footer => |field| try self.footerClick(ctx, field),
                .footer_close => try self.closeStandaloneChoice(ctx),
                .footer_pick => if (self.app_info.standaloneOpen()) {
                    self.app_info.present(self.infoProps(self.nowMs()));
                    try self.app_info.standaloneWidget().handleEvent(ctx, .{ .key_press = .{ .codepoint = vaxis.Key.enter } });
                },
                .tools => {
                    try self.toolsEvent(.open);
                    try self.app_hooks.root.focusInput(ctx);
                },
                .details => {
                    try self.showSubmissionFailure();
                    try self.app_hooks.root.focusInput(ctx);
                },
                .needs => if (self.heldOriginal()) |held| if (session_notice.key(held)) |key| switch (key) {
                    .retry => try self.perform(.recover),
                    .discard => try self.clickCommand("/discard"),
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

fn clickCommand(self: *Self, text: []const u8) !void {
    if (!self.pending.admitsCommand()) return self.sayBusy(null, false);
    try self.slashCommand(text);
}

/// A submit from the draft starts a slash command only while none waits for the reader.
fn admits(self: *const Self, message: bool) Input.Admits {
    return .{ .message = message, .command = self.pending.admitsCommand() };
}

fn sendFacts(self: *const Self) session_keys.Facts.Send {
    const held = self.heldOriginal();
    return .{
        .command_active = !self.pending.admitsCommand() or self.inspection.running(),
        .upgrade = self.upgradeHeld(),
        .saving = self.pending.edit() != null,
        .rejected = held != null and held.?.state == .rejected,
        .host_held = self.hostHeld(),
        .opening = self.reading.opening.owing() or !self.firstReady(),
        .preparing = self.app_consent.preparing() or (self.reader.thread != null and self.job.request.phase == .permission),
        .submitting = self.submission.facts().view != null or self.submission.facts().message_settled,
    };
}

fn sayBusy(self: *Self, action: ?session_notice.Action, letter: bool) void {
    const refusal = self.sendFacts().refusal();
    if (refusal == .submitting and self.submission.facts().message_settled and self.submission.facts().view == null) {
        self.refreshAcceptedMessage();
        return;
    }
    if (refusal == .opening and !self.firstReady()) {
        self.notice.update(.{ .post = Say.attention(missing: {
            const known = self.knownServed();
            break :missing self.prospective.?.missing(if (known) |*names| names else null);
        }) });
        return;
    }
    if (refusal == .host) _ = self.hostFailure();
    self.notice.update(.{ .post = if (refusal == .upgrade) session_upgrade.refusal(self.upgradePhase()) else session_notice.busy(.{ .refusal = refusal, .held = self.heldOriginal(), .action = action, .letter = letter }) });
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

fn selectionContextActive(self: *const Self) bool {
    const input = self.app_hooks.root.input();
    return self.bodyVisible() and self.screen.view == .feed and !self.app_consent.asking() and
        input.mainFocused() and !input.inPaste();
}

fn advanceViews(self: *Self, ctx: *vxfw.EventContext, now_ms: u64) !void {
    if (self.presence != .here) return;
    const visible = self.bodyVisible();
    const preview = visible and self.app_consent.asking() and self.app_input.permission != null;
    const document = visible and !self.app_consent.asking() and self.screen.view != .feed;
    if (!preview and self.app_preview.cancelSelection()) ctx.redraw = true;
    if (!document and self.app_document.cancelSelection()) ctx.redraw = true;
    try self.app_content.expireReveal(ctx, now_ms);
    if (self.selectionContextActive()) return self.app_content.advanceDrag(ctx, now_ms);
    if (self.app_content.cancelSelection()) ctx.redraw = true;
    if (preview) {
        try self.app_preview.advance(ctx, now_ms, self.screen.frame().preview);
    } else if (document) {
        try self.app_document.advance(ctx, now_ms, self.screen.frame().page);
    }
}

fn appCapture(raw: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (event == .focus_out) {
        if (self.cancelSelections(.interaction)) ctx.redraw = true;
        return;
    }
    const mouse = if (event == .mouse) event.mouse else return;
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

fn appNotice(raw: *anyopaque, ctx: *vxfw.EventContext, text: []const u8) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    self.notice.update(.{ .show = .{ .say = Say.quiet(text), .now_ms = self.nowMs() } });
    ctx.redraw = true;
}

fn quoteReady(self: *const Self) bool {
    return self.presence == .here and self.screen.view == .feed and !self.panel.covers(self.app_info.standaloneOpen()) and !self.app_consent.asking() and !self.app_hooks.root.input().inPaste();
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
    try self.follow(ctx, id);
    try self.depart(ctx);
}

fn follow(self: *Self, ctx: *vxfw.EventContext, id: []const u8) !void {
    if (self.presence != .here or id.len != session_id.bytes or !session_id.valid(id) or std.mem.eql(u8, id, self.session)) return;
    if (!(try self.requestLeave(ctx, .follow, id))) ctx.redraw = true;
}

fn leaveFacts(self: *const Self) departure.Presence.Facts {
    const action = self.screen.action_view != null or self.live.work.awaited() != null or self.app_consent.preparing();
    return .{
        .held = if (self.submission.facts().view) |submission| submission.state else null,
        .published = !self.firstPending() and self.submission.facts().published,
        .draft_empty = self.draftSafeToLeave(),
        .action = action,
        .command = self.commandActive(),
    };
}

/// Asks to leave and returns whether the Session is now leaving. `peer` is the followed Session for `.follow`.
fn requestLeave(self: *Self, ctx: ?*vxfw.EventContext, ask: departure.Presence.Ask, peer: ?[]const u8) !bool {
    switch (self.presence.update(ask, self.leaveFacts())) {
        .ignored => return false,
        .stay => |why| {
            self.notice.update(.{ .post = Say.quiet(why) });
            return false;
        },
        .leave => {
            if (ask == .follow) try self.app_hooks.on_open(self.app_hooks.context, ctx.?, peer.?[0..session_id.bytes]);
            return true;
        },
    }
}

fn appClick(raw: *anyopaque, ctx: *vxfw.EventContext, at: feed_window.Point) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (self.presence != .here or self.pagePlace() == .elsewhere) return;
    const tool = self.app_content.toolAt(at);
    const message = self.app_content.messageAt(at);
    if (tool == null and message == null) return;
    self.notice.update(.dismiss);
    if (self.upgradeHeld()) {
        self.notice.update(.{ .post = session_upgrade.refusal(self.upgradePhase()) });
    } else {
        self.dropMessageRequest();
        if (tool) |key| self.toggleTool(key) else self.openCollapsed(message.?);
    }
    ctx.redraw = true;
    try self.afterInput(ctx);
}

fn appFold(raw: *anyopaque, ctx: *vxfw.EventContext, hit: feed_window.FoldHit) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (self.presence != .here or self.pagePlace() == .elsewhere) return;
    self.notice.update(.dismiss);
    if (self.upgradeHeld()) {
        self.notice.update(.{ .post = session_upgrade.refusal(self.upgradePhase()) });
    } else {
        self.dropMessageRequest();
        self.foldOpen(hit);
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
    try self.retrySession(offer);
    ctx.redraw = true;
    try self.afterInput(ctx);
}

fn appPreviewClick(raw: *anyopaque, ctx: *vxfw.EventContext, at: viewport.Position) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    const next = self.app_preview.continuation() orelse return;
    if (!std.meta.eql(at, next) or self.presence != .here) return;
    self.dropMessageRequest();
    _ = try self.expand();
    ctx.redraw = true;
    try self.afterInput(ctx);
}

fn appDragScroll(raw: *anyopaque, ctx: *vxfw.EventContext, up: bool) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    try self.scroll(!up, 1);
    ctx.redraw = true;
}

fn appDecision(raw: *anyopaque, ctx: *vxfw.EventContext, decision: ConsentPolicy.Decision) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (self.hostHeld()) return;
    self.screen.releaseAction();
    self.app_input.permission = null;
    _ = try self.beginSubmission(.{ .decision = decision });
    ctx.redraw = true;
    try self.app_hooks.root.focusInput(ctx);
}

pub fn hostStartKey(key: vaxis.Key) bool {
    return key.matchExact(keymap.letter(.start_host), .{});
}

test "the Host start key is the letter the Keys page shows for Chat with Host stopped" {
    try std.testing.expect(hostStartKey(.{ .codepoint = keymap.letter(.start_host) }));
    try std.testing.expect(!hostStartKey(.{ .codepoint = 'R' }));
    try std.testing.expect(!hostStartKey(.{ .codepoint = keymap.letter(.check) }));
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

fn appSelectCommand(raw: *anyopaque, ctx: *vxfw.EventContext, pressed: slash_commands_shared.Shown.Pick) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (self.app_consent.asking()) return;
    const source = self.menuSource();
    const taken = self.menu.accepting(source, .{ .pick = pressed }) orelse return;
    _ = self.menu.accept(source, taken);
    try appKey(raw, ctx, .{ .key_press = .{ .codepoint = vaxis.Key.enter } }, .{ .under = .main, .pasted = false });
}

pub fn keyOwner(self: *Self) Root.Keys {
    return .{ .context = self, .take = appKey };
}

fn appKey(raw: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event, delivery: @import("app_input.zig").Effects.Delivery) anyerror!void {
    const self: *Self = @ptrCast(@alignCast(raw));
    const clear_armed = self.clear_arm.take();
    if (self.presence != .here) return;
    if (self.keptViewing()) |viewing| return self.viewerKey(ctx, event, viewing);
    const quote_held = self.app_content.cancelQuote();
    if (quote_held) ctx.redraw = true;
    var input = sessionKey(event);
    input.pasted = delivery.pasted;
    input.finishes_paste = event == .paste_end and self.input.isPasting();
    const tab = input.key == .intent and input.key.intent == .next;
    const how: ?slash_menu.How = if (input.pasted)
        null
    else if (tab)
        (if (self.menu.drawnPick()) |pick| .{ .pick = pick } else null)
    else if (input.key == .enter)
        .enter
    else
        null;
    const source: slash_menu.Source = if (how != null) self.menuSource() else .none;
    const accepted = if (how) |intent| self.acceptingRow(source, intent) else null;
    const previous = self.app_consent.focus();
    const consent: ?*ActionConsent = if (self.app_consent.asking()) &self.app_consent else null;
    const tiles_shown = self.app_input.composer.tilesDrawn();
    const facts: session_keys.Facts = .{
        .quote_held = quote_held,
        .tools_open = self.tools.shown(),
        .info_open = self.panel.shown(),
        .info_choice = self.app_info.hasChoice(),
        .choice = if (self.app_info.standaloneField() == null) .closed else if (self.app_info.standaloneOpen()) .shown else .pending,
        .has_effort = self.hasEffort(),
        .saving = self.app_info.saving(),
        .draft_empty = self.input.draftEmpty(),
        .recalled = self.input.recalled(),
        .browsing = self.input.browsing(),
        .settled = self.settledView(),
        .clear_armed = clear_armed,
        .menu_open = self.menu.drawnPick() != null,
        .pasting = self.input.isPasting(),
        .host_startable = if (self.app_hooks.host) |host| host.startable(host.context) else false,
        .shown_row = accepted != null,
        .first_pending = self.firstPending(),
        .image_attached = self.input.images().len != 0,
        .caret_at_start = self.input.composition().cursor == 0,
        .insertable = self.input.insertionTarget() != null,
        .send = self.sendFacts(),
        .tiles = .{
            .shown = tiles_shown,
            .selected = self.tiles.selected(tiles_shown),
            // Finding the caret's row lays the draft out up to the caret, so it is asked only when tiles
            // show, the one case the step reads it; asked on every key it made typing quadratic (#3398).
            .first_line = tiles_shown != 0 and self.input.editor().onFirstLine(),
            .menu_pick = self.menu.drawnPick() != null,
        },
    };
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
            // Any key the tiles do not take returns the caret to the draft, which clears the selection.
            self.tiles.leave();
            if (take != .quote_ended) self.notice.update(.dismiss);
        },
    }
    switch (take) {
        .tile_enter, .tile => unreachable,
        .quote_ended => {
            ctx.consumeEvent();
            return;
        },
        .list => |key| {
            try self.runToolsEffect(background_list.press(&self.tools, self.tool_rows.listed(), key) orelse .none);
            ctx.consumeAndRedraw();
            return;
        },
        .busy => {
            self.sayBusy(null, false);
            ctx.consumeAndRedraw();
            try self.afterInput(ctx);
            return;
        },
        .ignored => {
            ctx.consumeEvent();
            return;
        },
        .taken => {},
        .close_choice => try self.closeStandaloneChoice(ctx),
        .panel => {
            self.app_info.present(self.infoProps(self.nowMs()));
            try self.app_info.widget().handleEvent(ctx, event);
        },
        .cancel_panel_choice => self.app_info.cancelChoice(),
        .close_info => {
            self.closePresentation();
            try ctx.requestFocus(self.app_input.composer.widget());
        },
        .perform => |action| try self.perform(action),
        .back_to_list => if (!try self.app_hooks.root.focusList(ctx)) try self.perform(.close),
        .open_choice => try self.startFooterChoice(ctx),
        .start_host => {
            const host = self.app_hooks.host.?;
            _ = try host.start(host.context, ctx);
            ctx.consumeEvent();
            ctx.redraw = true;
            return;
        },
        .card => |choice| try self.app_card.take(ctx, choice, delivery.pasted),
        .needs_decision => self.notice.update(.{ .post = Say.quiet("Not sent: this Action needs a decision") }),
        .consent_draft => switch (self.input.appEvent(conversation_keys, event, delivery.pasted, self.admits(false))) {
            .busy => self.notice.update(.{ .post = Say.quiet("Not sent: this Action needs a decision") }),
            .editor => |outcome| try self.editorOutcome(outcome, facts),
            .message, .command => unreachable,
        },
        .paste_image => {
            self.notice.update(.withdraw);
            if (self.input.insertionTarget() != null and delivery.under == .main and self.app_hooks.root.input().mainFocused()) try self.pasteLocalImage();
        },
        .take_row => {
            self.notice.update(.withdraw);
            try self.takeRow(self.menu.accept(source, accepted.?));
        },
        .drop_image => {
            self.notice.update(.withdraw);
            self.input.dropImage(self.input.images().len -| 1);
        },
        .edit => |edit| {
            self.notice.update(.withdraw);
            switch (self.input.appEvent(conversation_keys, event, delivery.pasted, self.admits(edit.send))) {
                .message => |ticket| try self.beginMessage(.{ .message = ticket }),
                .command => try self.runLine(),
                .busy => self.sayBusy(null, false),
                .editor => |outcome| try self.editorOutcome(outcome, facts),
            }
        },
    }
    if (self.app_consent.asking() and previous != self.app_consent.focus()) {
        try ctx.requestFocus(if (self.app_consent.focus() == .selector) self.app_card.widget() else self.app_input.composer.widget());
    }
    ctx.consumeEvent();
    ctx.redraw = true;
    try self.afterInput(ctx);
    try self.openFooterChoice(ctx);
}

/// Alt-V reaches Rui where the terminal keeps Ctrl-V for its own text paste, as Windows Terminal does. macOS has
/// Cmd-V instead, and its Option-V types a character.
fn imagePasteKey(key: vaxis.Key) bool {
    return key.matchExact('v', .{ .ctrl = true }) or key.matchExact(0x16, .{}) or
        (clipboard_image.command_key and key.matchExact('v', .{ .super = true })) or
        (!clipboard_image.command_key and key.matchExact('v', .{ .alt = true }));
}

/// The image bytes one Message may carry, which the Host enforces; a clipboard image past it could never be sent.
const image_limit = (@import("input_media.zig").Limits{}).max_bytes;

pub const clipboard_choices: []const vxfw.clipboard.Choice = &.{
    .{ .read = .{ .mime = .png, .max_bytes = image_limit } },
    .{ .read = .{ .mime = .jpeg, .max_bytes = image_limit } },
    .{ .read = .{ .mime = .text, .max_bytes = Input.capacity + 1 } },
    .{ .delegate = .tiff },
};

fn clipboardTarget(raw: *anyopaque) ?Input.Insertion {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (self.presence != .here or self.app_consent.asking() or modalFocus(self) or self.firstPending()) return null;
    return self.input.insertionTarget();
}

fn pasteClipboard(raw: *anyopaque, ctx: *vxfw.EventContext, result: *vxfw.clipboard.Result) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    // The draft is hidden under the open background list and comes back as it was.
    if (self.tools.shown()) return;
    self.notice.update(.dismiss);
    self.notice.update(.withdraw);
    _ = self.app_content.cancelQuote();
    switch (result.outcome) {
        .image => try self.attachImage(result.takeImage().?),
        .delegated => try self.pasteLocalImage(),
        .failure => |reason| self.notice.update(.{ .post = switch (reason) {
            .text_too_long => refusedNotice(.paste_overflow),
            .image_too_large => .attention(std.fmt.comptimePrint("Clipboard image exceeds the {d} MB a message carries", .{image_limit / 1_000_000})),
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
        self.notice.update(.{ .post = Say.attention("Could not read a clipboard image") });
        return;
    } orelse {
        self.notice.update(.{ .post = Say.attention("No supported clipboard image") });
        return;
    };
    try self.attachImage(bytes);
}

/// Keeps a pasted image's bytes in the draft image store and adds the image to the draft; the bytes are freed here.
fn attachImage(self: *Self, bytes: []u8) !void {
    defer std.heap.page_allocator.free(bytes);
    // A paste never opens the viewer: a place left from images since removed is gone before the count grows again.
    self.viewer.settle(self.input.images().len);
    const attachment = Input.Image.validate(bytes) catch {
        self.notice.update(.{ .post = Say.attention("Clipboard image is invalid or too large") });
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
    try self.runToolsEffect(background_list.update(&self.tools, self.tool_rows.listed(), event));
}

/// The draft swap needs nothing more: the composer draws the list while it is open and the draft again after.
fn runToolsEffect(self: *Self, effect: background_list.Effect) !void {
    switch (effect) {
        // Opening reads the rows again at once, so the list starts from the Host's newest values.
        .take_keys => self.pace.update(.poll_now),
        .none, .restore_draft => {},
        // The overview owns the request: its row says stopping while it is out, and a second ask sends nothing.
        .stop => |action| _ = try self.converseAdmission(.{ .stop_action = action }),
    }
}

/// The chat box's input for an event: what the key means, and the action the session table binds it to.
fn sessionKey(event: vxfw.Event) session_keys.Input {
    return switch (event) {
        .paste_start => .{ .key = .paste_start },
        .paste_end => .{ .key = .paste_end },
        .key_press => |key| if (imagePasteKey(key)) .{ .key = .paste_image } else if (keypress.named(key)) |name| tui_keys.sessionInput(name) else if (keypress.isEnter(key)) .{ .key = .enter } else if (hostStartKey(key)) .{ .key = .host_start } else if (key.matchExact(vaxis.Key.backspace, .{})) .{ .key = .backspace } else if (keypress.isDelete(key)) .{ .key = .delete } else switch (keypress.selectKey(conversation_keys, key)) {
            .text => .{ .key = .text },
            else => .{ .key = .other },
        },
        else => unreachable,
    };
}

fn appEvent(raw: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (self.presence != .here) return;
    switch (event) {
        .init, .focus_in => try ctx.requestFocus(if (self.app_input.permission != null and self.app_consent.focus() == .selector) self.app_card.widget() else self.app_input.composer.widget()),
        .tick => {
            try self.updateReaderPresentation(ctx, .allow_margin);
            try self.app_card.widget().handleEvent(ctx, .tick);
            const choice_was_open = self.app_info.standaloneOpen();
            self.app_info.present(self.infoProps(self.nowMs()));
            try self.app_info.widget().handleEvent(ctx, .tick);
            if (!choice_was_open and self.app_info.standaloneOpen()) self.app_hooks.root.input().invalidateClipboardDestination();
            try self.openFooterChoice(ctx);
            if (self.asks.update(.frame_drawn) == .expand_in_view) {
                ctx.redraw = true;
                if (try self.expand()) |peer| try self.follow(ctx, &peer);
            }
            if (self.notice.expire(self.nowMs())) ctx.redraw = true;
            try self.advanceViews(ctx, @intCast(@max(std.Io.Clock.awake.now(ctx.io).toMilliseconds(), 0)));
        },
        .key_press, .paste_start, .paste_end => return appKey(raw, ctx, event, .{ .under = .main, .pasted = false }),
        .mouse => |mouse| switch (mouse.button) {
            .wheel_up, .wheel_down => {
                try self.scroll(mouse.button == .wheel_down, 1);
                ctx.consumeEvent();
                ctx.redraw = true;
            },
            else => {},
        },
        else => {},
    }
    try self.afterInput(ctx);
}

/// A tile's ✕ removes that image from the draft.
fn imageRemoved(raw: *anyopaque, ctx: *vxfw.EventContext, index: usize) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    self.removeImage(index);
    self.tiles.leave();
    ctx.consumeAndRedraw();
}

fn removeImage(self: *Self, index: usize) void {
    self.notice.update(.withdraw);
    self.input.dropImage(index);
    _ = self.viewer.update(self.input.images().len, .close);
}

/// Brings the terminal's thumbnails in line with the held images: the draft's, then the history images the last feed draw
/// showed that the draft does not hold. Reads the last draw's images, so a draw that shows new ones calls this again.
fn reconcileThumbnails(self: *Self) void {
    self.held_thumbnails = .{};
    for (self.input.images()) |image| self.held_thumbnails.add(.{ .digest = image.digest(), .media = image.identity.kind.image.media }, .any);
    for (self.app_content.tileImages()) |image| self.held_thumbnails.add(image, .distinct);
    self.thumbnails_shown = if (self.app_hooks.thumbnails) |reconcile| reconcile(self.app_hooks.context, self.held_thumbnails.slice()) else @splat(null);
}

/// The thumbnail the terminal holds for a history image, found by its digest; the feed draws it.
fn thumbnailAt(raw: *anyopaque, digest: [32]u8) ?vaxis.Image {
    const self: *Self = @ptrCast(@alignCast(raw));
    const at = self.app_hooks.thumbnail_at orelse return null;
    return at(self.app_hooks.context, digest);
}

/// A click on a draft thumbnail opens that draft image big.
fn imageOpened(raw: *anyopaque, ctx: *vxfw.EventContext, index: usize) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    self.history_viewing = null;
    _ = self.viewer.update(self.input.images().len, .{ .open = index });
    self.tiles.leave();
    ctx.consumeAndRedraw();
}

/// A click on a sent message's image tile opens that image big; the feed names it by digest, place and total.
fn appImage(raw: *anyopaque, ctx: *vxfw.EventContext, opened: FeedView.Opened) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    _ = self.viewer.update(self.input.images().len, .close);
    self.history_viewing = opened;
    ctx.consumeAndRedraw();
}

/// What the viewer shows now: a draft place while the draft still holds it, and a sent message's image until it closes.
fn keptViewing(self: *Self) ?Viewing {
    if (self.viewer.shown(self.input.images().len)) |at| return .{ .draft = at };
    const opened = self.history_viewing orelse return null;
    return .{ .history = opened };
}

/// The opened image over the whole screen, while the draft still holds it or the feed still has it.
fn imageCover(raw: *anyopaque) ?vxfw.Widget {
    const self: *Self = @ptrCast(@alignCast(raw));
    const viewing = self.keptViewing() orelse return null;
    switch (viewing) {
        .draft => |at| {
            const held = self.input.images().len;
            self.image_view.present(.{ .image = if (at < self.thumbnails_shown.len) self.thumbnails_shown[at] else null, .at = at, .count = held, .caps = self.app_hooks.caps.* });
        },
        .history => |opened| self.image_view.present(.{ .image = thumbnailAt(self, opened.digest), .at = opened.at, .count = opened.count, .caps = self.app_hooks.caps.*, .keys = .history }),
    }
    return self.image_view.widget();
}

/// While a draft image is open its keys move between the held images, remove the shown one or close; every other key waits.
/// A sent message's image takes only escape, which closes it.
fn viewerKey(self: *Self, ctx: *vxfw.EventContext, event: vxfw.Event, viewing: Viewing) void {
    ctx.consumeEvent();
    const press = switch (event) {
        .key_press => |press| press,
        else => return,
    };
    switch (viewing) {
        .draft => {
            const key: image_viewer.Key = switch (press.codepoint) {
                vaxis.Key.left => .previous,
                vaxis.Key.right => .next,
                vaxis.Key.backspace, vaxis.Key.delete => .remove,
                vaxis.Key.escape => .close,
                else => return,
            };
            if (self.viewer.update(self.input.images().len, .{ .key = key })) |index| {
                self.notice.update(.withdraw);
                self.input.dropImage(index);
            }
        },
        .history => {
            if (press.codepoint != vaxis.Key.escape) return;
            self.history_viewing = null;
        },
    }
    ctx.redraw = true;
}

/// The draft's tile route has already chosen the key; this applies it to the selected tile and sets the selection it leaves.
fn tileKey(self: *Self, ctx: *vxfw.EventContext, shown: usize, tile: session_keys.Tile) !void {
    const outcome = self.tiles.press(tile.at, shown, tile.key);
    if (outcome.opened) |index| {
        _ = self.viewer.update(self.input.images().len, .{ .open = index });
    } else if (outcome.removed) |index| {
        self.removeImage(index);
    }
    ctx.consumeAndRedraw();
}

/// A notification may have been made by a reader already settled by a tick or departure.
pub fn readerWake(self: *Self, ctx: *vxfw.EventContext) !void {
    if (self.presence != .here or self.reader.thread == null or !self.reader.completed()) return;
    self.updateReaderPresentation(ctx, .defer_margin) catch |err| switch (err) {
        // Root's timer handles the interrupt. Departure then joins the reader after restoration.
        error.InteractiveInterrupted => return,
        else => return err,
    };
    self.presentState(ctx);
    try self.screen.prepare();
}

fn updateReaderPresentation(self: *Self, ctx: *vxfw.EventContext, prefetch: feed_reads.Prefetch) !void {
    const updated = try self.update(prefetch);
    if (updated.changed) ctx.redraw = true;
    const held = self.upgradeHeld() or self.hostHeld();
    if (self.app_consent.observe(.{ .held = held, .awaited = self.live.work.awaited() })) {
        self.screen.withdrawAction();
        self.app_input.permission = null;
        try ctx.requestFocus(self.app_input.composer.widget());
        ctx.redraw = true;
    }
    if (self.reader.thread == null) if (self.app_consent.ready()) |request| {
        const blurred = self.input.appEvent(conversation_keys, .focus_out, self.app_hooks.root.input().inPaste(), self.admits(false));
        if (blurred == .editor and blurred.editor == .refused) self.notice.update(.{ .post = refusedNotice(blurred.editor.refused) });
        try self.screen.showFile(self.init.io, self.files.action, .action);
        self.app_consent.apply(.{ .adopt = request });
        self.app_hooks.root.input().invalidateClipboardDestination();
        self.app_input.permission = &self.app_card;
        if (!self.panel.covers(self.app_info.standaloneOpen()) and !self.app_hooks.root.input().settingsOpen())
            try ctx.requestFocus(self.app_card.widget());
        ctx.redraw = true;
    };
}

fn presentState(self: *Self, ctx: *vxfw.EventContext) void {
    self.observeFeed();
    if (self.notice.present(self.nowMs())) ctx.redraw = true;
}

fn afterInput(self: *Self, ctx: *vxfw.EventContext) !void {
    self.presentState(ctx);
    if (self.presence == .here and self.prospective == null) {
        if (try self.serviceSkills()) ctx.redraw = true;
    }
    try self.screen.prepare();
    try self.depart(ctx);
}

pub fn deinit(self: *Self) void {
    self.input.deinit();
}

pub fn keepDraft(self: *Self) !void {
    if (self.prospective) |*draft| {
        const kept = self.input.kept();
        if (self.app_hooks.keep_prospect) |save| try save(self.app_hooks.context, draft, kept.snapshot, kept.images);
        return;
    }
    const kept = self.input.kept();
    if (self.app_hooks.drafts) |drafts| try drafts.putDraft(self.init.gpa, self.session, kept.snapshot, kept.images);
}

fn depart(self: *Self, ctx: *vxfw.EventContext) !void {
    if (self.presence == .leaving) {
        const outcome = self.presence.leaving;
        self.closePresentation();
        const blurred = self.input.appEvent(conversation_keys, .focus_out, self.app_hooks.root.input().inPaste(), self.admits(false));
        if (blurred == .editor and blurred.editor == .refused) self.notice.update(.{ .post = refusedNotice(blurred.editor.refused) });
        try self.keepDraft();
        self.app_card.withdraw();
        self.stop();
        try self.app_hooks.leave(self.app_hooks.context, ctx, outcome);
    }
}

fn appDraw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *Self = @ptrCast(@alignCast(raw));
    const caps = self.viewCaps();
    self.screen.setWidth(caps.measure());
    const screen = self.screen;
    if (!self.selectionContextActive()) _ = self.app_content.cancelInteraction();
    if (!self.quoteReady()) _ = self.app_content.cancelQuote();
    const normal = style.of(caps, .{});
    const quiet = style.of(caps, .{ .colour = .quiet });
    const attention = style.of(caps, .{ .colour = .attention });
    const failure = style.of(caps, .{ .colour = .failure });
    self.app_screen.style = normal;
    const pages = screen.frame();
    self.app_preview.present(.{ .caps = caps, .document = pages.preview, .colour = self.screen.colour });
    const original_presentation = session_notice.presentation(self.reading.opening.owing(), self.app_consent.asking(), self.heldOriginal());
    const message_note = original_presentation.note;
    const at_latest = screen.feed.at_end or (self.reading.opening.owing() and screen.anchor.following());
    const presentation = self.submission.facts().queueView(self.queue.facts(), at_latest);
    const held_preview = presentation.held;
    const local_preview = held_preview and at_latest;
    const queued_note: ?Say = if (message_note) |note| note: {
        if (local_preview) break :note null;
        const key = self.submission.facts().message_key orelse break :note null;
        break :note if (screen.feed.holdsPlaceholder(key)) note else null;
    } else null;
    self.app_document.present(.{ .caps = caps, .document = pages.page, .colour = self.screen.colour });
    self.app_body.shown = if (screen.view == .feed) self.app_content.widget() else self.app_document.widget();
    const menu_frame = self.menu.frame(if (!self.app_consent.asking()) self.menuSource() else .none);
    const list_visible = self.app_hooks.root.listVisible();
    const keyboard = self.app_hooks.root.input().draftFocused() and !self.panel.covers(self.app_info.standaloneOpen());
    self.app_card.present(caps, keyboard);
    var name_buffer: [session_chrome.name_bytes]u8 = undefined;
    self.reconcileThumbnails();
    // A place the draft no longer holds closes the viewer for good, so a later paste cannot reopen it without a click.
    self.viewer.settle(self.input.images().len);
    self.tiles.settle(self.app_input.composer.tilesDrawn());
    self.app_input.composer.present(.{
        .caps = caps,
        .images = self.input.images().len,
        // Only the first images get thumbnails; the composer shows the rest as labels.
        .thumbnails = self.thumbnails_shown[0..@min(self.input.images().len, self.thumbnails_shown.len)],
        .on_images = .{ .userdata = self, .removed = imageRemoved, .opened = imageOpened },
        .selected = self.tiles.selected(self.app_input.composer.tilesDrawn()),
        .caret = keyboard,
        .title = session_chrome.name(&name_buffer, self.titleName()),
        .placeholder = if (self.prospective != null or self.line.empty()) "What shall we work on?" else "",
        .editor = self.input.editor(),
        .known_word = self.skills.knownWord(self.input.composition().bytes, self.menu.listed()),
    });
    var palette: ?vxfw.Widget = null;
    if (menu_frame) |frame| {
        self.app_palette.present(.{ .caps = caps, .max_height = @max(1, ctx.max.height.? / 3 -| 1), .frame = frame });
        palette = self.app_palette.widget();
    }
    const now_ms = self.nowMs();
    self.app_info.present(self.infoProps(now_ms));
    const said = self.lender.line(self.lender.context, self.live.work.stoppable());
    const browsing = screen.view != .feed or !screen.anchor.following();
    self.unseen.update(.{ .viewed = .{ .following = screen.anchor.following() } });
    const chrome = &self.chrome;
    const local_waiting: ?queued_line.Waiting = if (presentation.local) preview: {
        const line = try ctx.arena.create(queued_line.Line);
        const message = self.submission.message().?;
        line.* = queued_line.local(message.text, message.has_image);
        break :preview .{ .line = line.slice(), .count = 1 };
    } else null;
    self.app_content.present(.{
        .caps = caps,
        .thumbnails = .{ .userdata = self, .at = thumbnailAt },
        .welcome = (self.prospective != null or (self.line.empty() and self.line.firstMessage() == null)) and self.submission.message() == null,
        .message_note = if (message_note) |note| .{ .key = self.submission.facts().message_key.?, .say = note } else null,
        .tail = chrome.activityWidget(),
        .retry = if (self.canSubmitRetry()) self.live.work.retry() else null,
        .colour = self.screen.colour,
    });
    const send = session_chrome.send(original_presentation.status, original_presentation.in_flight);
    var chrome_view: SessionChrome.View = .{
        .caps = caps,
        .footer_focus = self.app_hooks.root.input().mainField(),
        .focused = @import("app_input.zig").currentFocus(self.app_hooks.root.input().*),
        .activity = .{
            .live = View.Live.init(self.live.calls),
            .work = if (self.app_consent.asking()) null else work_line.ofWork(try ctx.arena.create([work_line.max_words_bytes]u8), &self.live.work, now_ms),
            .queued = self.queue.waiting(presentation.durable),
            .local_queued = local_waiting,
            .queued_note = if (local_preview) message_note else null,
            .open_group = self.open_group,
            .on_group = .{ .userdata = self, .on_group = appGroup },
            .method = caps.measure(),
            .styles = .{ .ink = style.of(caps, .{ .colour = .ink }), .normal = normal, .quiet = quiet, .attention = attention, .failure = failure, .colour = self.screen.colour, .colours = style.colours(caps) },
        },
        .list_visible = list_visible,
        .keyboard = keyboard,
        .choice = if (!self.app_info.standaloneOpen()) .closed else if (self.app_info.hasChoice()) .pick else if (self.app_info.standaloneUnconfirmed()) .edit else .retry,
        .browsing = browsing,
        .new_entries = self.unseen.rows(),
        .needs = send.needs,
        .needs_key = original_presentation.action_words,
        .progress = if (self.upgradePhase() == .reobserving) Say.quiet(session_upgrade.rereading) else send.progress,
        .stoppable = said.stoppable,
        .details = original_presentation.details,
        .repair_details = original_presentation.repair_details,
        .facts = .{ .current = self.footerFacts(), .archive = self.line.archive() },
        .notice = self.notice.current(now_ms) orelse queued_note orelse said.notice,
        .info_footer = if (self.panel.shown()) self.app_info.footerWidget() else null,

        .overlay = if (self.panel.shown())
            .{ .full = self.app_info.bodyWidget() }
        else if (self.app_info.standaloneOpen())
            .{ .full = self.app_info.standaloneWidget() }
        else if (self.tools.shown())
            .{ .instead = self.app_tools.frame(caps, now_ms / std.time.ms_per_s, said.stopping) }
        else if (palette) |widget_|
            .{ .inline_panel = widget_ }
        else
            null,

        .width = ctx.max.width.?,
    };
    chrome.place(&self.app_screen, &self.app_input, chrome_view);
    self.app_screen.host = if (self.app_hooks.host) |host| host.notice(host.context) else null;
    var surface = try self.app_screen.widget().draw(ctx);
    if (self.held_thumbnails.misses(self.app_content.tileImages())) {
        self.reconcileThumbnails();
        surface = try self.app_screen.widget().draw(ctx);
    }
    if (held_preview and message_note != null and screen.view == .feed and (!local_preview or !chrome.noteVisible() or browsing)) {
        if (self.heldOriginal()) |original| if (session_notice.key(original) != null) {
            chrome_view.notice_priority = .recovery;
            chrome_view.notice = Say.quiet(session_notice.presentation(false, false, original).recovery_notice);
            chrome.place(&self.app_screen, &self.app_input, chrome_view);
            surface = try self.app_screen.widget().draw(ctx);
        };
    }
    if (screen.view == .feed) self.app_content.findOnScreen(surface);
    const size = if (self.app_consent.asking()) self.app_preview.size else if (screen.view == .feed) self.app_content.size else self.app_document.size;
    screen.measured(size, if (screen.view == .feed) null else if (self.app_consent.asking()) self.app_preview.first else self.app_document.first);
    self.observeFeed();
    surface.widget = self.widget();
    return surface;
}

test "App Session retains the draft across a permission card arriving during paste" {
    var environ = try std.testing.environ.createMap(std.testing.allocator);
    defer environ.deinit();
    const screen = try std.testing.allocator.create(Screen);
    defer std.testing.allocator.destroy(screen);
    try screen.init(std.testing.io, &environ, false);
    defer screen.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const page = try tmp.dir.createFile(std.testing.io, "page", .{ .read = true });
    defer page.close(std.testing.io);
    try page.writeStreamingAll(std.testing.io, "$ echo safe\n");
    for (0..60) |_| try page.writeStreamingAll(std.testing.io, "preview row\n");
    var init: std.process.Init = undefined;
    init.io = std.testing.io;
    init.gpa = std.testing.allocator;
    init.environ_map = &environ;
    var interrupted: client.Cancellation = .{};
    const self = try std.testing.allocator.create(Self);
    defer std.testing.allocator.destroy(self);
    self.begin(init, "unused", "k7m2qx", "unused", .{ .scratch = page, .action = page, .inspection = page, .details = page, .actions = .{ page, page }, .parts = page }, undefined, undefined, undefined, screen, &interrupted, quiet_overview);
    const Hooks = struct {
        fn leave(_: *anyopaque, _: *vxfw.EventContext, _: Outcome) !void {
            return error.UnexpectedLeave;
        }
        fn copy(_: *anyopaque, _: std.Io.File, _: u64, _: u64) !void {
            return error.UnexpectedCopy;
        }
        fn open(_: *anyopaque, _: *vxfw.EventContext, _: *const [session_id.bytes]u8) !void {
            return error.UnexpectedOpen;
        }
    };
    var root: Root = .{ .overview = empty_app_text.widget(), .list = empty_app_text.widget() };
    var caps: Caps = .{ .depth = .none };
    const widget_ = self.attach(.{ .root = .of(&root), .context = self, .leave = Hooks.leave, .copy = Hooks.copy, .on_open = Hooks.open, .caps = &caps });
    self.reading.opening.on(.{ .landed = .opening });
    self.screen.feed.at_end = true;
    self.screen.feed.at_start = true;
    self.pace.update(.hold);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    const draw_context: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 24 }, .cell_size = .{} };
    try seedFeed(screen, "\x1b[2mtheme witness\x1b[0m");
    for ([_]struct { caps: Caps, ground: vaxis.Color, band: vaxis.Color }{
        .{ .caps = .{}, .ground = .{ .rgb = .{ 0x1b, 0x21, 0x36 } }, .band = .{ .rgb = .{ 0x24, 0x2b, 0x45 } } },
        .{ .caps = .{ .background = .{ 255, 255, 255 } }, .ground = .{ .rgb = .{ 0xf3, 0xee, 0xe2 } }, .band = .{ .rgb = .{ 0xea, 0xe2, 0xcf } } },
        .{ .caps = .{ .depth = .indexed }, .ground = .{ .index = 235 }, .band = .{ .index = 236 } },
        .{ .caps = .{ .depth = .none }, .ground = .default, .band = .default },
    }) |case| {
        caps = case.caps;
        self.screen.colour = case.caps.depth != .none;
        const surface = try widget_.draw(draw_context);
        var rendered: vaxis.Screen = try .init(arena.allocator(), .{ .rows = 24, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
        const window: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 80, .height = 24, .screen = &rendered };
        try surface.render(window, self.app_input.composer.widget());
        const user = rendered.readCell(1, @intCast(self.app_content.drawn.pad)).?;
        try std.testing.expectEqualStrings("t", user.char.grapheme);
        try std.testing.expectEqual(style.of(case.caps, .{ .colour = .quiet }).fg, user.style.fg);
        try std.testing.expect(!user.style.dim);
        try std.testing.expectEqual(case.ground, rendered.readCell(79, 10).?.style.bg);
        try std.testing.expectEqual(case.ground, rendered.readCell(79, 22).?.style.bg);
        try std.testing.expectEqual(case.ground, rendered.readCell(79, 23).?.style.bg);
    }
    caps = .{ .depth = .none };
    _ = self.input.append("headTAIL");
    self.input.editor().setCursor(4);
    const pasted: @import("app_input.zig").Effects.Delivery = .{ .under = .main, .pasted = true };
    const typed: @import("app_input.zig").Effects.Delivery = .{ .under = .main, .pasted = false };
    root.input.pasting = true;
    try appKey(self, &ctx, .paste_start, pasted);
    try appKey(self, &ctx, .{ .key_press = .{ .codepoint = 0, .text = "12" } }, pasted);
    self.app_consent.apply(.{ .prepared = 17 });
    self.live.work.first_action = 17;
    try widget_.handleEvent(&ctx, .tick);
    _ = try widget_.draw(draw_context);
    try std.testing.expectEqual(@as(?u64, 17), self.app_consent.drawn);
    try self.app_card.take(&ctx, .enter, true);
    try std.testing.expectEqual(@as(?u64, 17), self.app_consent.request);
    root.input.pasting = false;
    const before_scroll = self.app_preview.first;
    try std.testing.expect(screen.height > 0);
    try appKey(self, &ctx, .{ .key_press = .{ .codepoint = vaxis.Key.page_down } }, typed);
    _ = try widget_.draw(draw_context);
    try std.testing.expect(self.app_preview.first.order(before_scroll) == .gt);
    try std.testing.expectEqualStrings("head12TAIL", self.input.composition().bytes);
    root.input.pasting = true;
    self.live.work.first_action = null;
    try widget_.handleEvent(&ctx, .tick);
    try appKey(self, &ctx, .{ .key_press = .{ .codepoint = 0, .text = "discarded" } }, pasted);
    root.input.pasting = false;
    try appKey(self, &ctx, .paste_end, typed);
    try std.testing.expectEqualStrings("head12TAIL", self.input.composition().bytes);
    try std.testing.expectEqual(@as(usize, 6), self.input.composition().cursor);
    _ = try widget_.draw(draw_context);
    try std.testing.expectEqual(null, self.app_input.permission);
    try std.testing.expectEqual(null, self.submission.task.thread);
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
        try std.testing.expectEqual(@as(?u64, 0xa), self.app_consent.request);
        try say_text.expect("Not sent: this Action needs a decision", self.notice.current(self.nowMs()).?);
        try held.keys("\x1b");
        try std.testing.expectEqual(ConsentPolicy.Row.selector, self.app_consent.row);
        try std.testing.expect(std.mem.indexOf(u8, try held.shown(), "Allow once") != null);
        try held.keys("\r");
        try std.testing.expect(self.app_input.permission == null);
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
        const fills = self.reading.fills;
        const request = self.app_consent.request;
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
        try std.testing.expectEqualDeep(fills, self.reading.fills);
        try std.testing.expectEqual(ConsentPolicy.Row.selector, self.app_consent.row);
        try std.testing.expectEqual(request, self.app_consent.request);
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
    for ([_]Draft{
        .{ .text = "alpha\nbravo\ncharlie", .cursor = 8, .carets = .{ 2, 14, 6, 11, 7, 9, 8 }, .deleted = "alpha\nbrvo\ncharlie", .multiline = true },
        .{ .text = "alphabet", .cursor = 3, .carets = .{ 3, 3, 0, 8, 2, 4, 3 }, .deleted = "alpabet", .multiline = false },
    }) |draft| for ([_]ConsentPolicy.Row{ .selector, .draft }) |row| for (cases, 0..) |case, index| {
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
            // Up on the first drawn row browses to an older sent message: the typed draft is stashed
            // and stays in the box until the recall lands, so a pending recall never empties the box.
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
            if (case.key == .delete_next) {
                try std.testing.expectEqual(@as(?Outcome, .detached), held.left);
                continue;
            }
            const highlight: ConsentPolicy.Choice = if (case.key == .right) .deny else .allow_once;
            try std.testing.expectEqual(highlight, self.app_consent.highlight);
        }
        _ = try held.draw();
        const latest = row == .selector and case.key == .end;
        // Arrows scroll only where the consent selector has the key; on the draft row they edit or browse.
        const scroll_order: std.math.Order = if (latest) .lt else if (vertical and row == .selector) if (case.key == .up) .lt else .gt else .eq;
        try std.testing.expectEqual(scroll_order, self.app_preview.first.order(before));
        if (latest) try std.testing.expectEqualDeep(@as(viewport.Position, .{}), self.app_preview.first);
        try std.testing.expect(self.submission.core.intent == null);
        try std.testing.expectEqual(@as(?u64, 0xa), self.app_consent.request);
    };
}

test "App Session Up on a waiting Action's draft asks for a recall from an empty or recalled draft" {
    const Draft = enum { empty, recalled };
    for (std.enums.values(Draft)) |draft| {
        errdefer std.debug.print("draft={s}\n", .{@tagName(draft)});
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        const file = try held.adopt(3);
        defer file.close(std.testing.io);
        try held.keys("x\x7f");
        try std.testing.expectEqual(ConsentPolicy.Row.draft, self.app_consent.row);
        if (draft == .recalled) self.input.restore(.{ .bytes = "original", .cursor = 4, .anchor = .{ .position = 7, .end = 9 } });
        try std.testing.expectEqual(draft == .recalled, self.input.recalled());
        try std.testing.expectEqual(draft == .empty, self.input.draftEmpty());
        try held.keys("\x1b[A");
        try std.testing.expect(self.input.nextStep() != null);
        try std.testing.expect(self.submission.facts().view == null);
    }
}

test "App Session leaves from a permission card on Ctrl-C or Ctrl-D and keeps the hidden draft" {
    for ([_][]const u8{ "\x03", "\x04", "\x1b[99;5u", "\x1b[100;5u" }) |bytes| {
        errdefer std.debug.print("bytes={x}\n", .{bytes});
        var environ = try std.testing.environ.createMap(std.testing.allocator);
        defer environ.deinit();
        const screen = try std.testing.allocator.create(Screen);
        defer std.testing.allocator.destroy(screen);
        try screen.init(std.testing.io, &environ, false);
        defer screen.deinit();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const page = try tmp.dir.createFile(std.testing.io, "page", .{ .read = true });
        defer page.close(std.testing.io);
        try page.writeStreamingAll(std.testing.io, "$ echo safe\n");
        var init: std.process.Init = undefined;
        init.io = std.testing.io;
        init.gpa = std.testing.allocator;
        init.environ_map = &environ;
        var interrupted: client.Cancellation = .{};
        const self = try std.testing.allocator.create(Self);
        defer std.testing.allocator.destroy(self);
        self.begin(init, "unused", "k7m2qx", "unused", .{ .scratch = page, .action = page, .inspection = page, .details = page, .actions = .{ page, page }, .parts = page }, undefined, undefined, undefined, screen, &interrupted, quiet_overview);
        const Hooks = struct {
            var left: ?Outcome = null;
            fn leave(_: *anyopaque, _: *vxfw.EventContext, outcome: Outcome) !void {
                left = outcome;
            }
            fn copy(_: *anyopaque, _: std.Io.File, _: u64, _: u64) !void {
                return error.UnexpectedCopy;
            }
            fn open(_: *anyopaque, _: *vxfw.EventContext, _: *const [session_id.bytes]u8) !void {
                return error.UnexpectedOpen;
            }
        };
        Hooks.left = null;
        var root: Root = .{ .overview = empty_app_text.widget(), .list = empty_app_text.widget() };
        var caps: Caps = .{ .depth = .none };
        const widget_ = self.attach(.{ .root = .of(&root), .context = self, .leave = Hooks.leave, .copy = Hooks.copy, .on_open = Hooks.open, .caps = &caps });
        self.reading.opening.on(.{ .landed = .opening });
        self.screen.feed.at_end = true;
        self.screen.feed.at_start = true;
        self.pace.update(.hold);
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        _ = self.input.append("kept");
        self.input.editor().setCursor(0);
        self.app_consent.apply(.{ .prepared = 17 });
        self.live.work.first_action = 17;
        try widget_.handleEvent(&ctx, .tick);
        _ = try widget_.draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 24 }, .cell_size = .{} });
        try std.testing.expectEqual(@as(?u64, 17), self.app_consent.request);
        var parser: vaxis.Parser = .{};
        const key = (try parser.parse(bytes, null)).event.?.key_press;
        ctx.consume_event = false;
        try self.app_card.widget().handleEvent(&ctx, .{ .key_press = key });
        if (!ctx.consume_event) try widget_.handleEvent(&ctx, .{ .key_press = key });
        try std.testing.expectEqual(@as(?Outcome, .detached), Hooks.left);
        try std.testing.expect(!self.app_consent.asking());
        try std.testing.expectEqualStrings("kept", self.input.composition().bytes);
        _ = self.submission.join();
        self.submission.close();
    }
}

test "App Session link click leaves for the peer only where Esc would leave" {
    var environ = try std.testing.environ.createMap(std.testing.allocator);
    defer environ.deinit();
    const screen = try std.testing.allocator.create(Screen);
    defer std.testing.allocator.destroy(screen);
    try screen.init(std.testing.io, &environ, false);
    defer screen.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const page = try tmp.dir.createFile(std.testing.io, "page", .{ .read = true });
    defer page.close(std.testing.io);
    var init: std.process.Init = undefined;
    init.io = std.testing.io;
    init.gpa = std.testing.allocator;
    init.environ_map = &environ;
    var interrupted: client.Cancellation = .{};
    const self = try std.testing.allocator.create(Self);
    defer std.testing.allocator.destroy(self);
    self.begin(init, "unused", "k7m2qx", "unused", .{ .scratch = page, .action = page, .inspection = page, .details = page, .actions = .{ page, page }, .parts = page }, undefined, undefined, undefined, screen, &interrupted, quiet_overview);
    const Hooks = struct {
        var opened: ?[session_id.bytes]u8 = null;
        var left: ?Outcome = null;
        fn leave(_: *anyopaque, _: *vxfw.EventContext, outcome: Outcome) !void {
            std.debug.assert(opened != null);
            left = outcome;
        }
        fn copy(_: *anyopaque, _: std.Io.File, _: u64, _: u64) !void {
            return error.UnexpectedCopy;
        }
        fn open(_: *anyopaque, _: *vxfw.EventContext, id: *const [session_id.bytes]u8) !void {
            opened = id.*;
        }
    };
    Hooks.opened = null;
    Hooks.left = null;
    var root: Root = .{ .overview = empty_app_text.widget(), .list = empty_app_text.widget() };
    var caps: Caps = .{ .depth = .none };
    const widget_ = self.attach(.{ .root = .of(&root), .context = self, .leave = Hooks.leave, .copy = Hooks.copy, .on_open = Hooks.open, .caps = &caps });
    self.reading.opening.on(.{ .landed = .opening });
    self.screen.feed.at_end = true;
    self.screen.feed.at_start = true;
    self.pace.update(.hold);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = std.testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(std.testing.allocator);
    const draw_context: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 24 }, .cell_size = .{} };
    try seedFeed(screen, "\x1b[2;8m← Received message from " ++ TerminalText.link_open ++ TerminalText.session_link ++ "m3n4p5" ++ TerminalText.link_end ++ "\x1b[4mPlan" ++ TerminalText.link_close ++ "\x1b[0m\x1b[2;8m\x1b[0m\n");
    _ = try widget_.draw(draw_context);
    const content = self.app_content.widget();
    const click = struct {
        fn on(context: *vxfw.EventContext, target: vxfw.Widget, row: i16, col: i16) !void {
            for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| try target.handleEvent(context, .{ .mouse = .{ .col = col, .row = row, .button = .left, .mods = .{}, .type = kind } });
        }
    }.on;
    _ = self.input.append("keep me");
    try click(&ctx, content, @intCast(self.app_content.drawn.pad), 25);
    try say_text.expect("Esc returns to the overview once the draft is empty.", self.notice.pending().?);
    try std.testing.expectEqual(@as(?[session_id.bytes]u8, null), Hooks.opened);
    try std.testing.expectEqual(departure.Presence.here, self.presence);
    try std.testing.expectEqualStrings("keep me", self.input.composition().bytes);
    self.input.init();
    self.notice.update(.withdraw);
    try click(&ctx, content, @intCast(self.app_content.drawn.pad), 10);
    try std.testing.expectEqual(@as(?[session_id.bytes]u8, null), Hooks.opened);
    try click(&ctx, content, @intCast(self.app_content.drawn.pad), 25);
    try std.testing.expectEqualStrings("m3n4p5", &Hooks.opened.?);
    try std.testing.expectEqual(Outcome.returned, Hooks.left.?);
}

fn draftSafeToLeave(self: *const Self) bool {
    if (self.firstPending()) return false;
    return self.input.draftEmpty() or if (self.prospective != null) self.app_hooks.keep_prospect != null else self.app_hooks.drafts != null;
}

fn firstPending(self: *const Self) bool {
    return self.prospective != null and self.submission.facts().view != null;
}

fn startInput(self: *Self) void {
    self.footer = .{};
    self.input.init();
    self.menu = .{};
}

pub const Back = union(enum) {
    overview: original_state.Recovery,
    ended: anyerror!Outcome,
};

pub fn back(self: *Self, room: bool) Back {
    std.debug.assert(self.presence == .leaving and (self.presence.leaving == .returned or self.presence.leaving == .new_session));
    const plan = departure.exit(self.settle({}), .detached, .{});
    if (plan.failure) |err| return .{ .ended = err };
    if (self.reading.diagnostic.owing() != null) return .{ .ended = .detached };
    if (self.submission.facts().view) |held| {
        if (held.state == .rejected) _ = self.submission.send(.discard) catch unreachable;
    }
    const recovery: original_state.Recovery = if (self.submission.facts().view != null) self.submission.facts().recovery else .none;
    if (recovery != .none and !room) return .{ .ended = .detached };
    self.submission.close();
    _ = self.submission.send(.dispose) catch unreachable;
    return .{ .overview = recovery };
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
    return departure.exit(settled, ended, self.leaving());
}

pub fn hasDepartureGuidance(self: *const Self) bool {
    return self.leaving().guides();
}

fn leaving(self: *const Self) departure.Leaving {
    return .{
        .unresolved = self.submission.facts().view != null,
        .action_view = self.screen.action_view != null,
        .first_action = self.live.work.awaited(),
        .guidance = self.reading.diagnostic.owing() != null or self.inspection.running(),
    };
}

pub fn writeDeparture(self: *Self, result: Departure) void {
    var bytes: [1024]u8 = undefined;
    var out = std.Io.Writer.fixed(&bytes);
    if (self.reading.diagnostic.writeFailure(&out) catch unreachable) stderr.diagnostic("rui: Read failed: {s}\n", .{out.buffered()});
    if (result.recovery_before_notice) self.recoveryGuide();
    if (self.inspection.running() and self.inspection.kind() == .command) self.commandOutputGuide();
    if (result.failure) |err| switch (err) {
        error.TerminalTooSmall => stderr.diagnostic("rui: Enlarge the terminal and resume this Session. Required instructions do not fit; nothing was authorized by the clipped view.\n", .{}),
        error.TerminalTooLarge => stderr.diagnostic("rui: Rui supports at most 49,152 terminal cells (for example 256 × 192). Shrink the terminal and resume; saved content is unchanged.\n", .{}),
        error.OutOfMemory, error.UnrepresentableTerminalGrapheme, error.DisplayGraphemeTooLarge => stderr.diagnostic("rui: This frame exceeds Rui's bounded display. Shrink the terminal and resume; saved content is unchanged. One-shot session, request and action commands remain available.\n", .{}),
        else => {},
    };
}

pub fn stop(self: *Self) void {
    if (self.inspection.running()) self.interrupted.requestStop();
    self.reader.cancel();
    self.skill_task.cancel();
    _ = self.submission.send(.cancel) catch unreachable;
}

fn settle(self: *Self, restored: anyerror!void) Settled {
    var skills_error = self.dropSkills();
    const reader = self.joinReader();
    // The departing chat leaves host_link's interest, which drops its read; answering it here
    // would step the Overview, and start its jobs, while the chat is going away.
    self.answering_read = null;
    if (self.panel.saveEffect() == .configure) {
        if (reader != .absent and self.job.request.phase == .inspection and self.configureJob()) {
            self.settleConfigure() catch |err| {
                if (skills_error == null) skills_error = err;
            };
        } else {
            self.finishConfigure(.{}) catch |err| {
                if (skills_error == null) skills_error = err;
            };
        }
    }
    self.settleConfigureObservations(reader) catch |err| {
        if (skills_error == null) skills_error = err;
    };
    var admission = self.submission.join();
    self.followAdmission(admission) catch |err| {
        admission = .{ .failed = .{ .err = err } };
    };
    if (self.submission.facts().running) admission = self.joinAdmission();
    return .{ .restored = restored, .reader = reader, .admission_error = admission.failure(), .skills_error = skills_error };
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
            .outcome = .{ .image = .{ .mime = .png, .bytes = try std.heap.page_allocator.dupe(u8, png) } },
        };
        defer if (result.takeImage()) |bytes| std.heap.page_allocator.free(bytes);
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
    // Each later paste adds the next image, past the old limit of five; every one is held in paste order.
    for (2..8) |number| {
        try held.self.attachImage(try std.heap.page_allocator.dupe(u8, png));
        try std.testing.expectEqual(number, held.self.input.images().len);
    }
    try std.testing.expect((try rowWith(held, "[Image 1]")) != null);
    // Fill the draft to its limit directly; one paste more is refused with the notice naming that limit and the held images stay.
    const fill = try Input.Image.validate(png);
    while (held.self.input.images().len < Input.max_images) try held.self.input.addImage(fill);
    try std.testing.expectError(error.TooManyImages, held.self.input.addImage(fill));
    try held.self.attachImage(try std.heap.page_allocator.dupe(u8, png));
    try std.testing.expectEqual(Input.max_images, held.self.input.images().len);
    try say_text.expect("! A message holds at most 1499 images", held.self.notice.pending().?);
    // Backspace at the start of the caption drops the newest image only.
    try held.keys("\x1b[H\x7f");
    try std.testing.expectEqual(Input.max_images - 1, held.self.input.images().len);
    for (1..Input.max_images) |_| try held.keys("\x7f");
    try std.testing.expectEqual(0, held.self.input.images().len);
    try std.testing.expectEqualStrings("caption!", held.self.input.composition().bytes);
    try std.testing.expect(imagePasteKey(.{ .codepoint = 'v', .mods = .{ .ctrl = true } }));
    try std.testing.expectEqual(!clipboard_image.command_key, imagePasteKey(.{ .codepoint = 'v', .mods = .{ .alt = true } }));
    try std.testing.expect(!imagePasteKey(.{ .codepoint = 'v', .mods = .{ .ctrl = true, .shift = true } }));
    try std.testing.expect(!imagePasteKey(.{ .codepoint = 'v', .mods = .{ .alt = true, .shift = true } }));
    try std.testing.expect(!imagePasteKey(.{ .codepoint = 'v', .text = "v" }));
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
        try imageOpened(&held.self, &ctx, count - 1);
        try std.testing.expect((try rowWith(held, "Image")) != null);
        try std.testing.expectEqual(@as(?usize, count - 1), held.self.viewer.at);
    }
}

test "an opened draft image takes the viewer's keys, and a place left by removals elsewhere never reopens it" {
    const png = @embedFile("codecs/fixtures/image-input/pixel.png");
    const held = try HeldFrontend.create();
    defer held.destroy();
    try held.settle();
    var ctx = held.context();
    for (0..3) |_| try held.self.attachImage(try std.heap.page_allocator.dupe(u8, png));
    try imageOpened(&held.self, &ctx, 1);
    // Right moves on and stops at the end; typing waits; backspace removes the shown image and shows the one before it.
    try held.keys("\x1b[C\x1b[Cx");
    try std.testing.expectEqual(@as(?usize, 2), held.self.viewer.at);
    try std.testing.expectEqualStrings("", held.self.input.composition().bytes);
    try held.keys("\x7f");
    try std.testing.expectEqual(2, held.self.input.images().len);
    try std.testing.expectEqual(@as(?usize, 1), held.self.viewer.at);
    try held.keys("\x1b");
    try std.testing.expectEqual(@as(?usize, null), held.self.viewer.at);
    try held.keys("y");
    try std.testing.expectEqualStrings("y", held.self.input.composition().bytes);
    // Removing the images from their tiles while a place is stored, then pasting again, leaves the viewer closed.
    held.self.viewer.at = 1;
    try imageRemoved(&held.self, &ctx, 1);
    try imageRemoved(&held.self, &ctx, 0);
    for (0..2) |_| try held.self.attachImage(try std.heap.page_allocator.dupe(u8, png));
    try std.testing.expectEqual(@as(?usize, null), held.self.viewer.at);
    try held.keys("z");
    try std.testing.expectEqualStrings("yz", held.self.input.composition().bytes);
}

test "a sent message's image opens over the screen with esc alone, and only escape closes it" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    try held.settle();
    var ctx = held.context();
    const digest: [32]u8 = @splat(7);
    try appImage(&held.self, &ctx, .{ .digest = digest, .at = 1, .count = 2 });
    // The viewer is Root's cover, so the frame is read through Root.
    const cover = try held.shownThroughRoot();
    try std.testing.expect(std.mem.indexOf(u8, cover, "Image 2 of 2") != null);
    try std.testing.expect(std.mem.indexOf(u8, cover, "esc") != null);
    try std.testing.expect(std.mem.indexOf(u8, cover, "⌫") == null);
    try std.testing.expect(std.mem.indexOf(u8, cover, "← →") == null);
    // Arrows and typing wait while it is open; the draft is untouched.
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

/// Draws the session with a cell size, so the composer pictures its images as tiles.
fn drawPictured(held: *HeldFrontend) !vxfw.Surface {
    testEnsureQueue(&held.self);
    return held.self.widget().draw(.{ .arena = held.arena.allocator(), .cell_arena = held.arena.allocator(), .min = .{}, .max = held.size, .cell_size = .{ .width = 10, .height = 20 } });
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
    // With no images, up is the draft's own key and no tile is selected.
    try held.keys("\x1b[A");
    try std.testing.expectEqual(@as(?usize, null), held.self.tiles.at);
    held.self.input.restore(.{ .bytes = "one\ntwo", .cursor = 1 });
    for (0..3) |_| try held.self.input.addImage(image);
    // Without a cell size the composer draws no tiles, so up has no tile to select.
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
    // The caret is on the second line, so the first up moves it to the first line and selects nothing.
    try held.keys("\x1b[A");
    try std.testing.expectEqual(@as(?usize, null), held.self.tiles.at);
    try std.testing.expectEqual(@as(usize, 3), held.self.input.editor().cursor());
    try held.keys("\x1b[A");
    try std.testing.expectEqual(@as(?usize, 2), held.self.tiles.at);
    // A second up while the tile is selected is the draft's key again, not a reselection of the tile.
    try held.keys("\x1b[A");
    try std.testing.expectEqual(@as(?usize, null), held.self.tiles.at);
}

test "image tile keys move between tiles and stop at the ends, then open, remove or leave" {
    const image = try Input.Image.validate(@embedFile("codecs/fixtures/image-input/pixel.png"));
    const held = try HeldFrontend.create();
    defer held.destroy();
    try held.settle();
    held.self.app_hooks.thumbnails = fakeThumbnails;
    held.self.input.restore(.{ .bytes = "one\ntwo", .cursor = 1 });
    for (0..3) |_| try held.self.input.addImage(image);
    _ = try drawPictured(held);
    try held.keys("\x1b[A");
    try std.testing.expectEqual(@as(?usize, 2), held.self.tiles.at);
    // Left and right stop at the first and last tile.
    try held.keys("\x1b[D");
    try std.testing.expectEqual(@as(?usize, 1), held.self.tiles.at);
    try held.keys("\x1b[D\x1b[D");
    try std.testing.expectEqual(@as(?usize, 0), held.self.tiles.at);
    try held.keys("\x1b[C");
    try std.testing.expectEqual(@as(?usize, 1), held.self.tiles.at);
    try held.keys("\x1b[C\x1b[C");
    try std.testing.expectEqual(@as(?usize, 2), held.self.tiles.at);
    // Enter opens the selected image and clears the selection.
    try held.keys("\r");
    try std.testing.expectEqual(@as(?usize, 2), held.self.viewer.at);
    try std.testing.expectEqual(@as(?usize, null), held.self.tiles.at);
    try held.keys("\x1b");
    try std.testing.expectEqual(@as(?usize, null), held.self.viewer.at);
    // Down returns to the draft with the caret where it was.
    _ = try drawPictured(held);
    try held.keys("\x1b[A");
    try std.testing.expectEqual(@as(?usize, 2), held.self.tiles.at);
    try held.keys("\x1b[B");
    try std.testing.expectEqual(@as(?usize, null), held.self.tiles.at);
    try std.testing.expectEqual(@as(usize, 1), held.self.input.editor().cursor());
    // Escape returns to the draft too.
    try held.keys("\x1b[A");
    try std.testing.expectEqual(@as(?usize, 2), held.self.tiles.at);
    try held.keys("\x1b");
    try std.testing.expectEqual(@as(?usize, null), held.self.tiles.at);
    // Backspace removes the selected tile and selects the one now in its place.
    try held.keys("\x1b[A");
    try std.testing.expectEqual(@as(?usize, 2), held.self.tiles.at);
    try held.keys("\x7f");
    try std.testing.expectEqual(@as(usize, 2), held.self.input.images().len);
    try std.testing.expectEqual(@as(?usize, 1), held.self.tiles.at);
    // Delete removes the tile at the selection, and the last tile left takes the selection at the end.
    _ = try drawPictured(held);
    try held.keys("\x1b[3~");
    try std.testing.expectEqual(@as(usize, 1), held.self.input.images().len);
    try std.testing.expectEqual(@as(?usize, 0), held.self.tiles.at);
    // Removing the last image returns to the draft.
    _ = try drawPictured(held);
    try held.keys("\x7f");
    try std.testing.expectEqual(@as(usize, 0), held.self.input.images().len);
    try std.testing.expectEqual(@as(?usize, null), held.self.tiles.at);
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
    const found: Input.Found = .{ .at = .{ .position = 7, .end = 9 }, .length = 6, .slash = false };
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
    for ([_][]const u8{ "\x04", "\x1b[100;5u", "\x1b[100;5;100u", "\x1b[27;5;100~" }) |key| {
        for ([_]bool{ false, true }) |attached| for ([_]bool{ false, true }) |captioned| {
            const held = try HeldFrontend.create();
            defer held.destroy();
            try held.settle();
            const input = &held.self.input;
            if (attached) try input.addImage(image);
            if (captioned) try held.keys("abc\x1b[D");
            try held.keys(key);
            try std.testing.expectEqual(if (attached or captioned) null else @as(?Outcome, .detached), held.left);
            try std.testing.expectEqualStrings(if (captioned) "ab" else "", input.composition().bytes);
            try std.testing.expectEqual(@intFromBool(attached), input.images().len);
            try std.testing.expect(held.self.notice.pending() == null);
        };
    }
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

test "frontend exit guidance preserves accepted identity and never substitutes it for current intent" {
    const key = "01234567-89ab-4cde-8012-0123456789ab";
    const cases = .{
        .{ Submission.Kind.message, "rui: Message accepted; do not resubmit it. Use rui request read-result " ++ key ++ " for the same Message's answer.\n" },
        .{ Submission.Kind.session_retry, "rui: Session retry accepted; do not repeat it. Use rui request inspect " ++ key ++ " to inspect the same saved admission.\n" },
        .{ Submission.Kind.decision, "rui: Decision accepted; do not repeat it. Use rui request inspect " ++ key ++ " to inspect the same saved admission.\n" },
    };
    inline for (cases) |case| {
        var self: Self = .{ .init = undefined, .store = "unused", .session = "unused", .directory = "unused", .files = undefined, .command = undefined };
        self.input.init();
        self.submission = .{ .io = std.testing.io, .store = self.store, .directory = self.directory, .input = &self.input, .environment = .empty, .core = .{ .destination = .{ .existing = self.session }, .accepted = .{ .kind = case[0], .key = key.* } } };
        self.submission.close();
        var bytes: [512]u8 = undefined;
        var out = std.Io.Writer.fixed(&bytes);
        try self.writeRecoveryGuide(&out);
        try std.testing.expectEqualStrings(case[1], out.buffered());
        self.submission.core.intent = .{ .message = self.input.submitText("new original") };
        out = .fixed(&bytes);
        try self.writeRecoveryGuide(&out);
        try std.testing.expectEqualStrings("rui: Message was not sent: capture did not begin. You may submit it again; no recovery record was published for this attempt.\n", out.buffered());
    }
}

fn slashCommand(self: *Self, text: []const u8) !void {
    switch (slash_route.route(text, .{
        .upgrade = self.upgradePhase(),
        .first_pending = self.prospective != null,
        .archive_state = self.commandArchiveState(),
        .held_submission = self.submission.facts().view != null,
    })) {
        .say => |said| self.notice.update(.{ .post = said }),
        .new_session => try self.newChat(),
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
            if (self.submission.facts().view == null) self.pace.update(.poll_now);
        },
        .recover => |key| self.recover(key) catch {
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
    // What each command does is slash_route's table; this checks the shell says it or queues it.
    const cases = .{
        .{ "/foo bar", "! Unknown command /foo" },
        .{ "/result", "! Usage: /result KEY" },
        .{ "/rename lane four", "" },
    };
    inline for (cases) |case| {
        self.notice.update(.withdraw);
        try self.slashCommand(case[0]);
        if (case[1].len != 0) {
            try say_text.expect(case[1], self.notice.pending().?);
            try std.testing.expect(self.pending.command() == null);
        } else {
            try std.testing.expect(self.notice.pending() == null);
            try std.testing.expectEqualStrings(case[0], self.pending.takeCommand().?);
        }
    }
}

test "a Session lists the skills it saved for the caret's /word, and Tab or Enter on a drawn row replaces the name" {
    const Fake = struct {
        var calls: usize = 0;
        var session: [6]u8 = undefined;
        fn read(_: client.ReadContext, gpa: std.mem.Allocator, _: []const u8, reference: []const u8, prefix: []const u8) !skill_suggestions.Page {
            calls += 1;
            @memcpy(&session, reference);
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
    try std.testing.expectEqual(@as(usize, 15), held.self.menu.shown.?.list.count);
    try held.keys("re\x1b[B\x1b[B\x1b[B\x1b[B\x1b[B\r");
    try std.testing.expectEqualStrings("/recap ", held.self.input.composition().bytes);
    try std.testing.expect(held.self.submission.facts().view == null);
    try held.keys("\x15");
    try held.keys("please /re");
    try Fake.answered(held);
    try held.keys(" now\x1b[D\x1b[D\x1b[D\x1b[D");
    try held.settle();
    try std.testing.expectEqual(@as(usize, 1), Fake.calls);
    try std.testing.expectEqualStrings("k7m2qx", &Fake.session);
    var shown = try held.shown();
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
    try std.testing.expectEqual("please /review".len, held.self.input.composition().cursor);
    try held.keys("\x1b[F and /");
    try held.settle();
    try held.keys("\r");
    try std.testing.expectEqualStrings("please /review now and /recap ", held.self.input.composition().bytes);
    try std.testing.expect(held.self.submission.facts().view == null);
    try std.testing.expectEqual(@as(usize, 1), Fake.calls);
    try held.keys("\x15/review this change\r");
    try std.testing.expect(held.self.submission.core.intent.? == .message);
    try std.testing.expectEqualStrings("/review this change", try held.self.input.message(held.self.submission.core.intent.?.message));
    try held.keys("/review another change\r");
    try std.testing.expectEqualStrings("/review another change", held.self.input.composition().bytes);
    try std.testing.expectEqualStrings("/review this change", try held.self.input.message(held.self.submission.core.intent.?.message));
}

test "slash preview keeps its height and exposes no picks while a capped page cannot answer" {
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
        const stale = self.menu.drawnPick().?;
        stage = "edited draft";
        _ = self.input.append("c");
        const read = self.skills.next("arc", false).?;
        try std.testing.expect(self.menu.accepting(self.menuSource(), .enter) == null);
        try std.testing.expect(self.menu.accepting(self.menuSource(), .{ .pick = stale }) == null);
        stage = "waiting frame";
        const waiting = try held.draw();
        try std.testing.expectEqual(origin, FeedView.originIn(waiting, self.app_input.widget(), 0, 0).?);
        const text = try held.rendered(waiting);
        errdefer std.debug.print("waiting frame:\n{s}\n", .{text});
        try std.testing.expect(std.mem.indexOf(u8, text, "use /arc") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, if (unicode) "Loading skills…" else "Loading skills...") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "First capture") == null);
        try std.testing.expect(self.menu.drawnPick() == null);
        stage = "settled reply";
        try std.testing.expect(self.skills.end(read, .{ .answered = .{ .entries = &answer, .total = answer.len } }, "arc") != .none);
        try std.testing.expect(self.menu.accepting(self.menuSource(), .enter) == null);
        stage = "settled frame";
        const settled = try held.shown();
        errdefer std.debug.print("settled frame:\n{s}\n", .{settled});
        try std.testing.expect(std.mem.indexOf(u8, settled, "/arc-new") != null);
        try std.testing.expect(std.mem.indexOf(u8, settled, "Loading skills") == null);
        try std.testing.expect(self.menu.accepting(self.menuSource(), .enter) != null);
        try std.testing.expect(self.menu.accepting(self.menuSource(), .{ .pick = stale }) == null);
    };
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
        .{ .text = "/new extra", .plain = .command },
        .{ .text = "/re", .list = true, .cancel_takes = true, .plain = .{ .message = "/re" }, .row = .command },
        .{ .text = "/review", .list = true, .cancel_takes = true, .plain = .{ .message = "/review" }, .row = .{ .draft = "/review " } },
        .{ .text = "/review this change", .caret = "/review".len, .list = true, .plain = .{ .message = "/review this change" }, .row = .{ .draft = "/review this change" } },
        .{ .text = "/review this change", .plain = .{ .message = "/review this change" } },
        .{ .text = "/genuinely-unknown", .plain = .{ .message = "/genuinely-unknown" } },
        .{ .text = "/genuinely-unknown this change", .plain = .{ .message = "/genuinely-unknown this change" } },
        .{ .text = "please /review now", .caret = "please /review".len, .list = true, .plain = .{ .message = "please /review now" }, .row = .{ .draft = "please /review now" } },
        .{ .text = "plain text", .plain = .{ .message = "plain text" } },
        .{ .text = "//copy", .plain = .{ .message = "/copy" } },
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

test "Message routing ignores absent pending failed complete truncated and replaced skill previews" {
    const Preview = enum { absent, pending, failed, complete, truncated, replaced };
    const review = [_]skill_suggestions.Entry{.{ .name = "review", .description = "Review" }};
    const other = [_]skill_suggestions.Entry{.{ .name = "unrelated", .description = "Other" }};
    for (std.enums.values(Preview)) |preview| {
        for ([_][]const u8{ "/review this change", "/genuinely-unknown this change" }) |text| {
            const held = try HeldFrontend.create();
            defer held.destroy();
            const self = &held.self;
            defer _ = self.skills.reset();
            switch (preview) {
                .absent => {},
                .pending => _ = self.skills.next("", false),
                .failed => _ = self.skills.end(self.skills.next("", false).?, .{ .failed = .{} }, null),
                .complete, .truncated, .replaced => {
                    const first = self.skills.next("", false).?;
                    const page: skill_suggestions.Page = if (preview == .truncated)
                        .{ .entries = @constCast(&other), .total = skill_suggestions.capacity + 1 }
                    else
                        .{ .entries = @constCast(&review), .total = if (preview == .complete) review.len else skill_suggestions.capacity + 1 };
                    try std.testing.expect(self.skills.end(first, .{ .answered = page }, "") == .none);
                    if (preview == .replaced) {
                        const next = self.skills.next("unrelated", false).?;
                        try std.testing.expect(self.skills.end(next, .{ .answered = .{ .entries = @constCast(&other), .total = other.len } }, "unrelated") != .none);
                    }
                },
            }
            try held.keys("\x1b[200~");
            try held.keys(text);
            try held.keys("\x1b[201~");
            try std.testing.expect(skill_completion.skillWordAt(self.input.composition().bytes, self.input.composition().cursor) == null);
            try held.keys("\r");
            try std.testing.expect(self.submission.core.intent != null);
            try std.testing.expect(self.submission.core.intent.? == .message);
            try std.testing.expectEqualStrings(text, try self.input.message(self.submission.core.intent.?.message));
            try std.testing.expectEqualStrings("", self.input.composition().bytes);
            try held.keys("\x1b[200~");
            try held.keys(text);
            try held.keys("\x1b[201~\r");
            try std.testing.expectEqualStrings(text, self.input.composition().bytes);
            try std.testing.expectEqualStrings(text, try self.input.message(self.submission.core.intent.?.message));
        }
    }
}

test "a Session's /reload-skills drops the skills it listed, and the next read lists the reloaded catalog" {
    const Fake = struct {
        var reloaded = false;
        var calls: usize = 0;
        fn read(_: client.ReadContext, gpa: std.mem.Allocator, _: []const u8, _: []const u8, _: []const u8) !skill_suggestions.Page {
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
    held.self.job.request.phase = .inspection;
    held.self.inspection.update(.{ .chose = .command });
    held.self.inspection.update(.launched);
    const line = "/reload-skills";
    @memcpy(held.self.job.request.command_text[0..line.len], line);
    held.self.job.request.command_text_length = line.len;
    try held.self.reader.start(io, &held.self, Fake.command);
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

test "typing /reload-tools queues the conversation command that asks the Host for the tool lists" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    self.inspection.update(.launched);
    try held.keys("/reload-tools\r");
    try std.testing.expectEqualStrings("/reload-tools", self.pending.command().?);
    try std.testing.expectEqualStrings("", self.input.composition().bytes);
    try std.testing.expectEqualDeep(slash_route.Command{ .inspection = .command }, slash_route.parse("/reload-tools"));
}

test "frontend consumed canonical reader and admission failures survive external interruption" {
    const Worker = struct {
        fn fail(_: *anyopaque, _: *Task) !void {
            return error.CanonicalStoreFailure;
        }
    };
    for ([_]bool{ false, true }) |admission| {
        var self: Self = .{ .init = undefined, .store = "unused", .session = "unused", .directory = "unused", .files = undefined, .command = undefined };
        self.init.io = std.testing.io;
        self.input.init();
        self.submission = .{ .io = std.testing.io, .store = self.store, .directory = self.directory, .input = &self.input, .environment = .empty, .core = .{ .destination = .{ .existing = self.session } } };
        const failure: anyerror = blk: {
            if (admission) {
                self.submission.core.intent = .{ .message = self.input.submitText("original B") };
                try self.submission.task.start(std.testing.io, &self, Worker.fail);
                if (self.joinAdmission().failure()) |err| break :blk err;
            } else {
                try self.reader.start(std.testing.io, &self, Worker.fail);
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
        try self.reader.start(std.testing.io, &self, case[0]);
        self.stop();
        const failure: ?anyerror = switch (self.back(true)) {
            .overview => null,
            .ended => |ending| if (ending) |_| error.TestUnexpectedResult else |err| err,
        };
        try std.testing.expectEqual(case[1], failure);
    }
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
    return self.after_upgrade.phase(self.lender.upgrade(self.lender.context));
}

fn reread(self: *Self) session_upgrade.Chat.Reread {
    const reader: session_upgrade.Chat.Reader = if (self.reader.thread == null) .idle else if (self.reader.completed()) .done else .running;
    return self.after_upgrade.reread(self.lender.upgrade(self.lender.context), reader);
}

fn upgradeHeld(self: *const Self) bool {
    return self.upgradePhase() != .active;
}

pub fn admitsUpgrade(self: *const Self) bool {
    return !self.inspectionQueued() and !self.inspection.running();
}

pub fn atRest(self: *const Self) bool {
    return self.reader.thread == null and !self.submission.facts().running and self.skill_task.thread == null;
}

fn quiesceUpgrade(self: *Self) !void {
    std.debug.assert(!self.inspectionQueued());
    // Overview's listing holds every composer. Only an addressed chat owes
    // an Activity read as well. Set that debt after settling old work: a
    // completed first-send receipt can attach the chat here, and an old read
    // cannot attest to the post-upgrade Activity.
    defer self.after_upgrade.update(.{ .quiesced = .{ .addressed = self.session.len != 0 } });
    _ = self.submission.send(.quiesce) catch unreachable;
    // Quiescing disarmed any retry, so advancing only joins a worker that has finished.
    const end = try self.submission.advance();
    if (end != .absent) {
        try self.followAdmission(end);
        if (end.failure()) |err| if (err != error.Cancelled) return err;
    }
    if (self.reader.thread != null) {
        if (!self.inspection.running()) self.reader.cancel();
        if (self.reader.completed()) try self.settleReader();
    }
    if (self.reading.diagnostic.owing() != null and self.reader.thread == null) try self.presentReadDiagnostic();
    if (self.dropSkills()) |err| return err;
}

fn startQueuedCommand(self: *Self) !void {
    if (self.reader.thread == null) if (self.pending.edit()) |edit| {
        self.inspection.update(.{ .chose = .command });
        const job = self.freeze(.inspection);
        try job.request.setInfoEdit(edit);
        _ = self.pending.takeEdit();
        try self.launch(job, reads.runInfoConfigure);
        self.inspection.update(.launched);
        return;
    };
    if (self.reader.thread == null) if (self.pending.takeCommand()) |text| {
        const kind = slash_route.parse(text).inspection;
        try self.leaveFor(kind);
        self.inspection.update(.{ .chose = kind });
        const job = self.freeze(.inspection);
        @memcpy(job.request.command_text[0..text.len], text);
        job.request.command_text_length = text.len;
        job.request.inspection_submission = self.submission.facts().view;
        job.request.info_slash = self.panel.saveEffect() == .configure and configuresLine(text);

        self.toPanel(.command_started);

        try self.launch(job, switch (kind) {
            .command => reads.runCommand,
            .copy => reads.copyAnswer,
            else => reads.inspectPage,
        });
        self.inspection.update(.launched);
    };
}

fn update(self: *Self, prefetch: feed_reads.Prefetch) !reader_policy.Progress {
    if (self.interrupted.stopped.load(.acquire)) return error.InteractiveInterrupted;
    var changed = false;
    const phase = self.upgradePhase();
    switch (phase) {
        .quiescing => {
            changed = true;
            self.quiesceUpgrade() catch |err| {
                if (err == error.CanonicalStoreFailure) return err;
                var writer = self.notice.compose();
                try writer.print("Update stopped: {s}. Select Version in Settings to retry.", .{@errorName(err)});
                self.notice.update(.{ .post = Say.attention(writer.buffered()) });
                _ = try self.lender.step(self.lender.context, self.shownWork(), .upgrade_failed);
                return .{ .phase = .retry, .changed = true };
            };
        },
        .blocked => self.notice.update(.{ .offer = session_upgrade.refusal(self.upgradePhase()) }),
        .reobserving => {
            if (self.reread() == .settle) {
                changed = true;
                self.settleReader() catch |err| {
                    if (err == error.CanonicalStoreFailure) return err;
                    var writer = self.notice.compose();
                    try writer.print("Couldn't reopen this chat after the update: {s}. Select Version in Settings to retry, or open rui in a new terminal.", .{@errorName(err)});
                    self.notice.update(.{ .post = Say.attention(writer.buffered()) });
                    _ = try self.lender.step(self.lender.context, self.shownWork(), .upgrade_failed);
                };
                self.withdrawDecided();
            }
            if (self.reread() == .read) try self.launch(self.freeze(.activity), reads.scan);
        },
        .active => {},
    }
    if (phase != .active) return .{ .phase = .waiting, .changed = changed };
    if (try self.admit()) changed = true;
    if (self.prospective != null) return .{ .phase = .active, .changed = changed };
    if (self.inspectionQueued() and self.reader.thread != null and !self.reader.completed()) {
        self.reader.cancel();
    }
    if (self.reader.thread != null and self.reader.completed()) {
        changed = true;
        try self.settleReader();
        self.withdrawDecided();
    }
    if (self.reading.diagnostic.recoverable()) {
        changed = true;
        try self.presentReadDiagnostic();
    }
    if (self.hostHeld()) return .{ .phase = .waiting, .changed = changed };
    try self.startQueuedCommand();
    if (self.reader.thread == null and !self.app_consent.preparing()) if (try self.nextRead(prefetch)) |next| switch (next) {
        .reveal => |key| {
            const job = self.freeze(.fill);
            job.request.feed_read = .fill_below;
            job.request.reveal = key;
            try self.launch(job, reads.reveal);
        },
        .open => |request| {
            const job = self.freeze(if (request.target == .tool) .tool else .message);
            job.request.target = request.target;
            try self.launch(job, if (request.target == .tool) reads.tool else reads.fullMessage);
        },
        .recall => |step| {
            const job = self.freeze(.recall);
            job.request.recall = step;
            try self.launch(job, reads.recall);
        },
        .feed => |feed| switch (feed.read) {
            .permission => try self.launch(self.freeze(.permission), reads.permission),
            .hint => {
                const job = self.freeze(.hint);
                job.request.hint_first = self.line.firstMessage().?;
                // A worker that cannot start has no result to retry.
                self.launch(job, reads.readTitleHint) catch self.hint.update(.unavailable);
            },
            else => {
                const job = self.freeze(if (feed.read == .fill_above or feed.read == .fill_below) .fill else .activity);
                job.request.feed_read = feed.read;
                job.request.feed_page = feed.page;
                try self.launch(job, reads.scan);
            },
        },
    };
    return .{ .phase = .active, .changed = changed };
}

fn commandArchiveState(self: *const Self) ?protocol.SessionArchiveState {
    if (self.reading.opening.owing() or self.line.moment() == null) return null;
    return self.line.archive();
}

fn menuSource(self: *Self) slash_menu.Source {
    if (self.input.images().len != 0) return .none;
    const context: slash_commands_shared.Context = .{
        .model = if (self.line.moment() != null) self.line.route().model else null,
        .effort = if (self.line.moment() != null) self.line.route().effort else null,
        .archive_state = self.commandArchiveState(),
    };
    const draft = self.input.composition();
    if (draft.bytes.len != 0) return .{ .draft = .{ .bytes = draft.bytes, .caret = draft.cursor, .revision = self.input.revision, .context = context, .skills = &self.skills } };
    const rows = self.requestList() orelse return .none;
    return .{ .requests = .{ .revision = self.input.revision, .source = rows.identity(), .list = rows } };
}

fn acceptingRow(self: *Self, source: slash_menu.Source, how: slash_menu.How) ?slash_menu.Accepted {
    if (self.input.editor().rejected != null) return null;
    return self.menu.accepting(source, how);
}

fn requestList(self: *Self) ?slash_commands_shared.List {
    if (self.screen.view != .inspection or self.inspection.kind() != .requests) return null;
    const lead = if (self.recoverable()) |key| slash_commands_shared.recoverEntry(&self.recover_line, &key) else null;
    return self.saved_requests.list(lead);
}

fn recoverable(self: *const Self) ?[36]u8 {
    if (self.screen.consent != null) return null;
    const send = self.submission.facts();
    return if (send.unconfirmed) send.view.?.key else null;
}

fn recover(self: *Self, key: ?[]const u8) !void {
    if (self.hostHeld()) return;
    if (self.waitingAction()) |action| {
        self.notice.update(.{ .post = session_notice.decision(action) });
        return;
    }
    if (self.submission.facts().view != null or key != null) {
        _ = try self.submission.send(.{ .recover = key });
    } else if (self.submission.facts().message_settled) {
        self.refreshAcceptedMessage();
    } else if (self.app_content.drawnRetryOffer()) |offer| {
        try self.retrySession(offer);
    }
}

fn refreshAcceptedMessage(self: *Self) void {
    self.reading.opening.on(.accepted_message);
    self.reading.fills = .{};
    self.pace.update(.poll_now);
    self.notice.update(.{ .post = Say.quiet("Message accepted; refreshing conversation.") });
}

fn settleAccepted(self: *Self, probe: Submission.Probe, verdict: Submission.Verdict) void {
    if (!((self.submission.send(.{ .settle = .{ .probe = probe, .verdict = verdict } }) catch unreachable).settled)) return;
    switch (verdict) {
        .taken => self.notice.update(.{ .post = Say.quiet("Message sent earlier in the conversation") }),
        .queued => self.notice.update(.{ .post = Say.quiet("Message accepted and still queued") }),
        .stopped => self.notice.update(.{ .show = .{ .say = Say.attention("Stopped before it ran · send it again to run it"), .now_ms = self.nowMs() } }),
        .unverified => self.notice.update(.{ .post = Say.quiet("Message accepted; could not confirm it yet · Enter asks again") }),
        .elsewhere => self.notice.update(.{ .post = Say.quiet("Message accepted on another Store; reopen that Store to settle it") }),
    }
}

fn canSubmitRetry(self: *const Self) bool {
    return self.screen.consent == null and self.sendFacts().allowed();
}

fn retrySession(self: *Self, offer: u64) !void {
    if (!self.canSubmitRetry()) return;
    _ = try self.beginSubmission(.{ .session_retry = offer });
}

const status_capacity = 2048;

fn statusLines(buffer: *[status_capacity]u8, context: []const u8, base: []const u8, archive_state: protocol.SessionArchiveState) []const u8 {
    std.debug.assert(base.len <= 256);
    var status = std.Io.Writer.fixed(buffer);
    const badge = status_page.archiveBadge(archive_state);
    const room = buffer.len - base.len - (if (badge) |text| text.len else 0) - "\n… · ".len;
    var context_line = context;
    if (context_line.len > room) {
        context_line = context_line[0..utf8_validation.scalarStart(context_line, room)];
    }
    if (context_line.len != 0) {
        status.writeAll(context_line) catch unreachable;
        if (context_line.len < context.len) status.writeAll("…") catch unreachable;
    }
    if (badge != null or base.len != 0) {
        if (status.buffered().len != 0) status.writeAll("\n") catch unreachable;
        if (badge) |text| {
            status.writeAll(text) catch unreachable;
            if (base.len != 0) status.writeAll(" · ") catch unreachable;
        }
        status.writeAll(base) catch unreachable;
    }
    return status.buffered();
}

test "status lines keep the instructions beside an oversized context" {
    var buffer: [status_capacity]u8 = undefined;
    var context: [4000]u8 = undefined;
    for (0..context.len / 2) |index| context[index * 2 ..][0..2].* = "é".*;
    const lines = statusLines(&buffer, &context, "Sent", .active);
    try std.testing.expect(std.mem.endsWith(u8, lines, "…\nSent"));
    try std.testing.expect(std.unicode.utf8ValidateSlice(lines));
    try std.testing.expectEqualStrings("Sent", statusLines(&buffer, "", "Sent", .active));
    try std.testing.expectEqualStrings("? Delete /w\nSent", statusLines(&buffer, "? Delete /w", "Sent", .active));
}

test "archive badges keep submission status and whole instructions beside oversized context" {
    var buffer: [status_capacity]u8 = undefined;
    var context: [4000]u8 = undefined;
    for (0..context.len / 2) |index| context[index * 2 ..][0..2].* = "é".*;
    for ([_]struct { state: protocol.SessionArchiveState, expected: []const u8 }{
        .{ .state = .active, .expected = "Sent" },
        .{ .state = .archiving, .expected = "Stopping and archiving · Sent" },
        .{ .state = .archived, .expected = "Archived · /unarchive · Sent" },
    }) |case| {
        try std.testing.expectEqualStrings(case.expected, statusLines(&buffer, "", "Sent", case.state));
        const text = statusLines(&buffer, &context, "Sent", case.state);
        try std.testing.expect(std.mem.endsWith(u8, text, case.expected));
        try std.testing.expect(std.mem.indexOf(u8, text, "…\n") != null);
        try std.testing.expect(std.unicode.utf8ValidateSlice(text));
    }
    try std.testing.expectEqualStrings("Stopping and archiving", statusLines(&buffer, "", "", .archiving));
    try std.testing.expectEqualStrings("Archived · /unarchive", statusLines(&buffer, "", "", .archived));
}

fn withdrawDecided(self: *Self) void {
    const pending = self.screen.consent orelse return;
    if (pending.awaited(self.live.work.awaited())) return;
    self.screen.withdrawAction();
}

fn beginMessage(self: *Self, message: Submission.Intent) !void {
    const intent: Submission.Intent = if (self.prospective) |draft| .first(message.ticket().?, draft, self.preferencesRevision()) else message;
    const begun = self.beginSubmission(intent) catch |err| {
        if (intent == .first_message) {
            self.sayFirstFailure(err);
            return;
        }
        try self.jumpToEnd();
        self.screen.anchor.follow();
        return err;
    };
    if (!begun) {
        if (intent == .first_message) try self.input.restoreSubmitted(intent.first_message.ticket);
        return;
    }
    _ = self.asks.update(.message_sent);
    self.toPanel(.message_sent);
    self.dropMessageRequest();
    try self.jumpToEnd();
    self.screen.anchor.follow();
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
    return self.upgradeHeld() or self.inspectionQueued() or self.inspection.running();
}

const ConversationAction = session_keys.Action;
const conversation_keys = tui_keys.session;

/// Runs what the session core decided for an editor outcome: a recall step, or the action itself.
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
    if (self.upgradeHeld() and (action == .recover or action == .expand)) {
        self.notice.update(.{ .post = session_upgrade.refusal(self.upgradePhase()) });
        return;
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
        .latest, .close => {
            if (action == .close and self.lender.upgrade(self.lender.context).takesEscape()) {
                try self.converse(.cancel_upgrade);
                return;
            }
            if (action == .close and self.menu.closeIfDrawn(self.menuSource())) {
                switch (slash_commands.draftOf(self.input.composition().bytes)) {
                    .word, .command => self.input.clear(),
                    .message => {},
                }
                return;
            }
            self.dropMessageRequest();
            screen.moveRow(.selector);
            if (action == .close and self.settledView()) {
                if (try self.requestLeave(null, .close, null)) return;
            }
            if (action != .latest and screen.view == .message) try screen.leaveMessage() else try self.jumpToEnd();
        },
        .expand => if (screen.view == .message) try screen.leaveMessage() else {
            _ = self.asks.update(.expand_key);
        },
        .detach => _ = try self.requestLeave(null, .detach, null),
        .recover => try self.recover(null),
        .stop => if (self.reading.opening.owing()) {
            self.notice.update(.{ .post = Say.quiet("Session is opening.") });
        } else try self.converse(.{ .stop = self.live.work.stoppable() }),
        .archive => _ = try self.archive(),
    }
}

fn archive(self: *Self) !overview_view.IntentAdmission {
    if (self.reading.opening.owing() or self.prospective != null) {
        self.notice.update(.{ .post = Say.quiet("Archive is available once the Session opens.") });
        return .refused;
    }
    return self.converseAdmission(.{ .archive = self.line.archive() });
}

fn converse(self: *Self, input: overview_view.ConversationInput) !void {
    _ = try self.converseAdmission(input);
}

fn converseAdmission(self: *Self, input: overview_view.ConversationInput) !overview_view.IntentAdmission {
    const host_intent = switch (input) {
        .other, .configure, .chat_read, .cancel_upgrade, .upgrade_failed => false,
        .stop, .stop_action, .archive, .unarchive, .pin => true,
    };
    if (host_intent and self.prospective != null) return .refused;
    if (host_intent and self.hostHeld()) return .refused;
    if (host_intent and self.upgradeHeld()) {
        self.notice.update(.{ .post = session_upgrade.refusal(self.upgradePhase()) });
        return .refused;
    }
    return self.lender.step(self.lender.context, self.shownWork(), input);
}

fn shownWork(self: *const Self) protocol.session_work.Kind {
    const now_ms: u64 = @intCast(@max(std.Io.Clock.real.now(self.init.io).toMilliseconds(), 0));
    return self.live.work.shown(now_ms);
}

fn scroll(self: *Self, down: bool, rows: usize) !void {
    _ = self.asks.update(.scrolled);
    const screen = self.screen;
    if (screen.view == .feed) {
        const amount: i32 = @intCast(@min(rows, std.math.maxInt(i32)));
        self.app_content.scroll(if (down) amount else -amount);
        self.reading.fills = self.reading.fills.scrolled(self.feedState(), down);
        self.unseen.update(.{ .viewed = .{ .following = screen.anchor.following() } });
    } else for (0..rows) |_| screen.browse(down, false);
}

fn showRecalled(self: *Self) !void {
    const passed = self.job.result.recall_passed;
    switch (self.input.land(self.job.request.recall.?, self.job.result.recalled)) {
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
    return screen.view == .feed and screen.anchor.following() and screen.action_view == null and self.live.work.awaited() == null and
        !self.app_consent.preparing() and !self.commandActive();
}

/// A message or tool output the user asked to open, or an Activity to reveal, from the ask to the
/// read that answers it.
const ReadSchedule = chat_core.Schedule(reads.Target, feed_window.Key, Input.Step);
const Asks = ReadSchedule.Asks;

fn pagePlace(self: *const Self) reader_policy.Place {
    return switch (self.screen.view) {
        .feed => .feed,
        .inspection, .details, .action, .message => .elsewhere,
    };
}

fn pageAsked(self: *const Self) reader_policy.Asked {
    return self.asks.asked(self.pagePlace());
}

/// The read to start with the reader free; a reveal first returns to the feed.
fn nextRead(self: *Self, prefetch: feed_reads.Prefetch) !?ReadSchedule.Launch {
    const covered = self.screen.action_view != null or self.screen.consent != null or self.app_consent.asking();
    const next = ReadSchedule.next(&self.asks, &self.input, .{ .covered = covered }, self.feedState(), prefetch);
    if (next) |chosen| if (chosen == .reveal and self.screen.view != .feed) try self.screen.latest();
    return next;
}

fn dropMessageRequest(self: *Self) void {
    _ = self.asks.update(.dropped);
}

fn expand(self: *Self) !?[session_id.bytes]u8 {
    if (self.app_consent.asking() and self.screen.view == .action) {
        if (self.app_preview.continuation()) |next| self.screen.continuePreview(next);
        return null;
    }
    if (self.pagePlace() == .elsewhere) {
        self.notice.update(.{ .post = Say.attention("Nothing to open in this view.") });
        return null;
    }
    const target = switch (try self.app_content.openable(self.init.gpa) orelse {
        self.notice.update(.{ .post = Say.quiet("Nothing to open in view.") });
        return null;
    }) {
        .message => |target| target,
        .session => |id| return id,
        .tool => |key| {
            self.toggleTool(key);
            return null;
        },
        .fold => |hit| {
            self.foldOpen(hit);
            return null;
        },
    };
    self.openCollapsed(target);
    return null;
}

fn foldOpen(self: *Self, hit: feed_window.FoldHit) void {
    switch (hit) {
        .step => |key| self.toggleTool(key),
        .group => |key| self.toggleGroup(key),
    }
}

fn toggleGroup(self: *Self, key: feed_window.Key) void {
    self.screen.feed.toggleGroup(key) catch {
        self.notice.update(.{ .post = Say.attention("64 groups are open; close one to open another.") });
        return;
    };
}

fn toggleTool(self: *Self, key: feed_window.Key) void {
    const open = self.screen.feed.toolToggle(key) catch {
        self.notice.update(.{ .post = Say.attention("64 tool rows are open; close one to open another.") });
        return;
    };
    _ = self.asks.update(.{ .opened = .{ .target = .{ .tool = .{ .key = key, .open = open } }, .asked = self.pageAsked() } });
    if (open) self.notice.update(.{ .post = Say.quiet("Opening tool output…") });
}

fn openCollapsed(self: *Self, target: View.Collapsed) void {
    _ = self.asks.update(.{ .opened = .{ .target = .{ .message = target }, .asked = self.pageAsked() } });
    self.notice.update(.{ .post = Say.quiet("Opening message…") });
}

fn scanCursor(self: *const Self) protocol_reply.ActivityCursor {
    const at = self.pace.at();
    return .{ .position = at.position, .ordinal = at.ordinal, .end = at.end };
}

fn feedState(self: *Self) FeedPolicy.State {
    const screen = self.screen;
    return .{
        .now_ns = std.Io.Clock.awake.now(self.init.io).nanoseconds,
        .scan_due_ns = self.pace.due(if (self.lender.chat_reads) |paced| paced(self.lender.context) else .own),
        .opening = self.reading.opening.owing(),
        .geometry_ready = self.app_content.size.width != 0 and self.app_content.size.height != 0,
        .hint_due = self.hint.owed() and self.line.moment() != null and !self.line.labelled() and self.line.firstMessage() != null,
        .need = screen.anchor.need(screen.feed.anchored(&screen.anchor, screen.textLayout(), self.app_content.presentation()), screen.height, screen.feed.edges()),
        .at_end = screen.feed.at_end,
        .low = screen.feed.low,
        .high = screen.feed.high,
        .scan = self.pace.scanCycle(),
        .window_provisional = screen.feed.firstProvisional(),
        .window_continuing = screen.feed.forward_partial,
        .selection_held = self.app_content.selectionHeld(),
        .fills = self.reading.fills,
        .choice_open = screen.consent != null or self.app_consent.asking(),
        .action_named = self.live.work.awaited() != null,
        .submission = self.submission.facts().view != null,
    };
}

fn jumpToEnd(self: *Self) !void {
    try self.screen.latest();
    if (self.prospective != null) return;
    switch (self.reading.opening.jumpToEnd(self.screen.feed.at_end)) {
        .follow => self.screen.anchor.follow(),
        .keep_frame => {},
    }
    self.unseen.update(.jumped);
    self.reading.fills = .{};
}

fn observeFeed(self: *Self) void {
    self.reading.fills = self.reading.fills.observe(self.feedState());
}

fn waitingAction(self: *const Self) ?session_notice.Action {
    const screen = self.screen;
    const pending = screen.consent orelse return null;
    return .{ .preview = pending.previewed(), .visible = screen.actionVisible(), .reason = screen.liveApproval(self.commandActive()) == .reason };
}

fn heldOriginal(self: *const Self) ?session_notice.Held {
    const submission = self.submission.facts().view orelse return null;
    return .{ .kind = submission.kind, .state = submission.state, .failure = if (self.heldFailure()) |failure| failure.bar else null };
}

fn runLine(self: *Self) !void {
    const text = self.input.composition().bytes;
    const configure = configuresLine(text);
    if (configure) {
        var bytes: [1024]u8 = undefined;
        var out = std.Io.Writer.fixed(&bytes);
        var safe: TerminalText = .{ .mode = .line };
        const intent = if (safe.feed(&out, text)) |_| if (safe.finish(&out)) |_| out.buffered() else |_| "configuration (see the saved request)" else |_| "configuration (see the saved request)";
        if (info_save.saving(self.panel.saveEffect())) {
            self.notice.update(.{ .post = Say.attention("Busy; try again shortly.") });
            return;
        }
        const remember = slash_commands.parse(text).command.name == .effort;
        if (try self.reserveConfigure(intent, remember) != .admitted) {
            self.notice.update(.{ .post = Say.attention("Configure not admitted; use /requests or exit for details.") });
            return;
        }
        self.toPanel(.{ .save = .{ .started = .edit } });
    }
    const held = self.upgradeHeld();
    defer if (!held) self.input.clear();
    self.slashCommand(text) catch |err| {
        if (configure) try self.finishConfigure(.{});
        return err;
    };
    if (configure and self.pending.admitsCommand()) try self.finishConfigure(.{});
}

fn takeRow(self: *Self, shown: *const slash_commands_shared.Shown) !void {
    const draft = self.input.composition();
    const refused = switch (skill_completion.enter(draft.bytes, draft.cursor, shown)) {
        .run => |change| {
            if (!self.pending.admitsCommand()) return self.sayBusy(null, false);
            switch (self.input.replace(.{ .start = change.start, .end = change.end, .text = change.text })) {
                .refused => |why| self.notice.update(.{ .post = refusedNotice(why) }),
                else => try self.runLine(),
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

/// True when the advance produced an admission to show, rather than none.
fn admit(self: *Self) !bool {
    const admission = try self.submission.advance();
    try self.followAdmission(admission);
    if (admission.failure()) |err| if (err == error.CanonicalStoreFailure) return err;
    return std.meta.activeTag(admission) != .absent;
}

fn followAdmission(self: *Self, end: AdmissionEnd) !void {
    try self.presentAdmission(end);
    if (end == .accepted) if (end.accepted.denies) |action| {
        _ = try self.beginSubmission(.{ .decision = .{ .action = action, .choice = .deny } });
    };
}

fn beginSubmission(self: *Self, intent: Submission.Intent) !bool {
    const phase = self.upgradePhase();
    if (phase != .active) {
        self.notice.update(.{ .post = session_upgrade.refusal(phase) });
        return false;
    }
    const before = if (self.queuedRow() != null) self.queue.facts() else null;
    try self.submission.begin(intent, before);
    return true;
}

fn joinAdmission(self: *Self) AdmissionEnd {
    const end = self.submission.join();
    self.presentAdmission(end) catch |err| return .{ .failed = .{ .err = err } };
    return end;
}

fn presentAdmission(self: *Self, end: AdmissionEnd) !void {
    const show = chat_compose.ended(switch (end) {
        .absent => .absent,
        .accepted => |accepted| .{ .accepted = .{ .kind = accepted.kind, .confirmed = accepted.confirmed, .created = accepted.created != null } },
        .rejected => |rejected| .{ .rejected = .{
            .kind = rejected.kind,
            .first = rejected.first_key != null,
            .retry_gone = std.mem.eql(u8, rejected.code.slice(), "retry_unavailable"),
            .unserved = std.mem.eql(u8, rejected.code.slice(), @tagName(protocol.MessageRejection.model_capability_unavailable)),
        } },
        .failed => |failed| .{ .failed = .{ .first_not_sent = failed.first_not_sent, .too_large = failed.err == error.EnvironmentTooLarge } },
    });
    if (show == .nothing) return;
    self.failures.release();
    switch (show) {
        .nothing, .cleared => {},
        .accepted => |accepted| {
            if (accepted.attach) try self.attachCreated(end.accepted.created.?);
            self.pace.update(.poll_now);
            if (accepted.confirmed) self.notice.update(.{ .post = Say.quiet("  • Decision confirmed.") });
        },
        .first_rejected => {
            var writer = self.notice.compose();
            try writer.print("Input rejected: {s} · request {s}", .{ end.rejected.code.slice(), &end.rejected.first_key.? });
            self.notice.update(.{ .post = Say.attention(writer.buffered()) });
        },
        .retry_gone => {
            _ = try self.submission.send(.discard);
            self.pace.update(.poll_now);
            self.notice.update(.{ .post = .quiet("Retry no longer available; refreshing chat.") });
        },
        .rejection => |why| {
            var writer = self.failures.compose();
            switch (why) {
                .unserved => try session_notice.writeUnserved(&writer, if (self.line.connectionName()) |name| name.* else null),
                .code => {
                    var text: TerminalText = .{ .mode = .line };
                    try writer.writeAll(switch (end.rejected.kind) {
                        .decision => "Decision rejected: ",
                        .message => "Input rejected: ",
                        .session_retry => "Retry rejected: ",
                    });
                    try text.feed(&writer, end.rejected.code.slice());
                    try text.finish(&writer);
                },
            }
            try writer.writeAll(rejection_suffix);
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
}

fn preferencesRevision(self: *Self) ?u64 {
    const revision = self.app_hooks.defaults_revision orelse return null;
    return revision(self.app_hooks.context) catch null;
}

fn attachCreated(self: *Self, created: Created) !void {
    std.debug.assert(self.prospective != null and self.session.len == 0 and self.reader.thread == null);
    self.session = self.submission.facts().reference;
    self.prospective = null;
    self.reading.opening.on(.created);
    self.line.update(.{ .created = created.route });
    if (self.app_hooks.created) |attach_session| try attach_session(self.app_hooks.context, created);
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

/// Answers host_link's ticket the ended scan carried, whether it ended in the feed or on departure.
fn answerChatRead(self: *Self, end: ReadEnd) !void {
    const ticket = self.answering_read orelse return;
    self.answering_read = null;
    _ = try self.lender.step(self.lender.context, self.shownWork(), .{ .chat_read = .{ .ticket = ticket, .read = end == .complete } });
}

fn settleReader(self: *Self) !void {
    const end = self.joinReader();
    try self.answerChatRead(end);
    const request = &self.job.request;
    const phase = request.phase;
    const fenced = self.reading.diagnostic.fenced();
    const inspection = self.readInspection();
    const plan = reader_policy.settle(.{
        .end = end,
        .phase = phase,
        .host_failure = (fenced or (end == .failed and self.reader.result.failure_origin == .host_transport)) and self.app_hooks.host != null,
        .panel = switch (self.panel.saveEffect()) {
            .configure => if (self.configureJob()) .configure else .other,
            .copy => .copy,
            else => .other,
        },
        .copied = self.job.result.copied == .clipboard,
        .status_read = request.opening or request.open_status or request.watch_status,
        .reveal = request.reveal != null,
        .inspection = inspection,
    });
    if (plan.lose_host) _ = self.hostFailure();
    if (plan.abandon_recall) self.input.abandonStep();
    switch (plan.panel) {
        .none => {},
        .configure => try self.settleConfigure(),
        .copied => |ok| self.toPanel(.{ .save = .{ .worker_done = .{ .kind = .copy, .ok = ok } } }),
    }
    try self.settleConfigureObservations(end);
    const opened: ?Asks.Request = if (plan.settle_open) switch (self.asks.update(.{ .read_settled = if (end == .complete) self.pageAsked() else null })) {
        .show => |shown| shown,
        else => null,
    } else null;
    if (plan.capture_failed) self.app_info.capture(.failed);
    switch (plan.then) {
        .lost => {
            self.reading.diagnostic.update(.lost);
            self.inspection.update(.ended);
            self.pace.update(.poll_now);
        },
        .reveal => |reveal| {
            if (end.failure(reader_policy.settleMode(self.upgradePhase() == .quiescing, self.inspectionQueued()))) |err| return err;
            if (self.asks.update(.{ .reveal_settled = if (end == .complete) self.pageAsked() else null }) == .show_reveal) {
                if (self.job.result.reveal_detail) try self.screen.showMessage(self.init.io, self.files.inspection) else _ = try self.showStaged();
            }
            if (reveal.unavailable) self.notice.update(.{ .post = Say.attention("Activity target unavailable.") });
        },
        .show => |show| {
            if (end.failure(reader_policy.settleMode(self.upgradePhase() == .quiescing, self.inspectionQueued()))) |err| return err;
            var attached: ?Attached = null;
            switch (show.shows) {
                .none => {},
                .tool => if (opened) |shown| try self.showTool(shown.target.tool.key, shown.target.tool.open),
                .message => if (opened != null) try self.screen.showMessage(self.init.io, self.files.inspection),
                .recalled => try self.showRecalled(),
                .staged => attached = try self.showStaged(),
                .copy => try self.showCopy(if (plan.panel == .copied) .panel_copy else .other),
                .page => try self.showInspection(),
            }
            if (show.command_settled) self.inspection.update(.ended);
            if (show.command_shown and request.info == null) switch (slash_commands.parse(request.command_text[0..request.command_text_length])) {
                .command => |command| if (command.name == .@"reload-skills") if (self.dropSkills()) |err| return err,
                else => {},
            };
            try self.applyReader(end, attached);
        },
    }
}

fn readInspection(self: *const Self) reader_policy.Inspection {
    return switch (self.inspection.kind()) {
        .copy => .copy,
        .command => .command,

        .requests => .other,
    };
}

pub fn queuedRow(self: *const Self) ?struct { newest: u64, waiting: queued_line.Waiting } {
    const queue = self.queue.facts() orelse return null;
    const waiting = self.queue.waiting(self.submission.facts().queueView(queue, false).durable) orelse return null;
    return .{ .newest = queue.newest, .waiting = waiting };
}

/// A provisional Message row that waits for the queue to adopt it once the page lands.
const Attached = struct { key: [36]u8, row: feed_window.Key };

/// Stages the read's rows into the feed and returns the row still waiting for adoption.
fn showStaged(self: *Self) !?Attached {
    defer self.observeFeed();
    const page = self.job.request.feed_page orelse return null;
    const read = self.job.request.feed_read;
    const window = &self.screen.feed;
    const result = &self.job.result;
    const rows = result.shownRows();
    const landing = try FeedPolicy.land(read, page, self.job.request.reveal, .{ .low = window.low, .high = window.high, .provisional = window.firstProvisional() }, rows);
    if (landing == .stale) return null;
    if (read == .scan) self.unseen.update(.{ .scanned = .{ .rows = result.new_rows, .following = self.screen.anchor.following() } });
    const stage = switch (landing) {
        .stale, .count_only => return null,
        .stage => |stage| stage,
    };
    var attached: ?Attached = null;
    const old_open_pin: ?feed_window.Key = if (self.screen.anchor.anchor == .at and window.groupOpenContaining(self.screen.anchor.anchor.at.key)) self.screen.anchor.anchor.at.key else null;
    switch (stage.start) {
        .append => {},
        .reveal => |reveal| {
            window.beginReveal();
            self.screen.anchor = .{};
            self.screen.anchor.apply(.{ .pin = .{ .key = reveal.key } });
            self.reading.fills = .{};
        },
        .opening => {
            self.queue.update(.opening);
            window.trim(window.count, 0);
            self.screen.anchor.follow();
            self.unseen.update(.jumped);
        },
        .replace_from => |key| try window.replaceFrom(key, &.{}),
    }
    const document = try self.init.gpa.create(viewport.Document);
    defer self.init.gpa.destroy(document);
    var complete = true;
    var inserted: usize = 0;
    for (0..rows.len) |step| {
        const at_step = stage.row(step, rows.len);
        const row = &rows[at_step.index];
        try self.stagedRow(row, document);
        var targets: [16]feed_window.MessageTarget = undefined;
        var target_count: usize = 0;
        var at: usize = 0;
        while (at < document.length and target_count < row.collapsed_count) : (at += 1) {
            if (document.collapsed(at, @min(at + "┄".len, document.length)).last == at) {
                targets[target_count] = .{ .offset = at, .target = row.collapsed_targets[target_count] };
                target_count += 1;
            }
        }
        const entry: feed_window.Entry = .{ .key = row.key, .text = feed_window.Text.fromDocument(document), .tight = row.tight, .provisional = row.provisional, .messages = targets[0..target_count], .message_key = row.message_key, .ended_turn = row.ended_turn, .at = row.at, .joins_group = row.joins_group, .images = row.images.resident() };
        if (!self.insertFeed(entry, at_step.prepend)) {
            complete = false;
            break;
        }
        if (stage.revealed() orelse old_open_pin) |key| {
            window.openGroupContaining(key) catch {
                self.notice.update(.{ .post = Say.attention("Activity row could not be opened.") });
            };
        }
        if (row.excluded_key) |key| {
            if ((self.submission.send(.{ .observe = .{ .excluded = key } }) catch unreachable).stopped) self.notice.update(.{ .show = .{ .say = Say.attention("Stopped before it ran · send it again to run it"), .now_ms = self.nowMs() } });
        }
        if (entry.message_key) |key| {
            if (entry.text.bytes.len != 0) {
                _ = self.submission.send(.{ .observe = .{ .applied = key } }) catch unreachable;
            } else if (entry.provisional) {
                const seen = self.submission.send(.{ .observe = .{ .pending = .{ .key = key, .position = entry.key.position, .page_all = page.kinds == .all, .adopted = false } } }) catch unreachable;
                if (seen.await_adoption) attached = .{ .key = key, .row = entry.key };
            }
        }
        if (row.queue_terminal) self.queue.update(.{ .terminal = row.key.position });
        inserted += 1;
    }
    if (!complete and inserted == 0) self.reading.fills = self.reading.fills.failed(read, page);
    const settled: feed_window.Window.Settled = .{ .complete = complete, .low = result.low, .high = result.high, .at_start = result.at_start, .at_end = result.at_end };
    switch (stage.start) {
        .reveal => |reveal| window.settleReveal(settled, reveal.first_page),
        else => window.settle(if (stage.backward) .backward else .forward, stage.start == .opening, settled),
    }
    if (stage.revealed() orelse old_open_pin) |key| {
        window.openGroupContaining(key) catch {
            self.notice.update(.{ .post = Say.attention("Activity row could not be opened.") });
        };
    }
    if (stage.revealed()) |key| self.screen.anchor.apply(.{ .pin = .{ .key = key } });
    if (stage.backward) {
        self.screen.anchor.prepend(window.anchored(&self.screen.anchor, self.screen.textLayout(), self.app_content.presentation()), self.screen.height, window.edges());
    } else {
        self.screen.anchor.append(window.anchored(&self.screen.anchor, self.screen.textLayout(), self.app_content.presentation()), self.screen.height, window.edges());
    }
    return attached;
}

fn stagedRow(self: *Self, row: *const reads.RenderedRow, document: *viewport.Document) !void {
    document.* = .{ .quotes = true, .width_method = self.screen.vx.caps.unicode };
    var buffer: [4096]u8 = undefined;
    var copied: u64 = 0;
    while (copied < row.length) {
        const wanted: usize = @intCast(@min(buffer.len, row.length - copied));
        const got = try self.files.inspection.readPositionalAll(self.init.io, buffer[0..wanted], row.offset + copied);
        if (got != wanted) return error.TruncatedDisplayScratch;
        try document.append(buffer[0..got]);
        copied += got;
    }
    try document.prepare();
}

fn showTool(self: *Self, key: feed_window.Key, open: bool) !void {
    const window = &self.screen.feed;
    const document = try self.init.gpa.create(viewport.Document);
    defer self.init.gpa.destroy(document);
    const row = &self.job.result.shownRows()[0];
    try self.stagedRow(row, document);
    while (true) {
        if (window.showTool(key, open, feed_window.Text.fromDocument(document), row.images.resident())) |shown| {
            const index = shown orelse return;
            self.screen.anchor.replace(window.anchored(&self.screen.anchor, self.screen.textLayout(), self.app_content.presentation())[index]);
            break;
        } else |_| {}
        const trim = self.screen.anchor.trim(window.anchored(&self.screen.anchor, self.screen.textLayout(), self.app_content.presentation())[0..window.count], self.screen.height, window.count -| 1);
        if (trim.drop_front == 0 and trim.drop_back == 0) {
            self.notice.update(.{ .show = .{ .say = Say.attention("Tool output does not fit this view; scroll and try again."), .now_ms = self.nowMs() } });
            break;
        }
        window.trim(trim.drop_front, trim.drop_back);
    }
}

fn insertFeed(self: *Self, entry: feed_window.Entry, backward: bool) bool {
    const window = &self.screen.feed;
    while (true) {
        const inserted = if (backward) window.prepend(&.{entry}) else window.append(&.{entry});
        if (inserted) |_| return true else |_| {}
        var trim = self.screen.anchor.trim(window.anchored(&self.screen.anchor, self.screen.textLayout(), self.app_content.presentation())[0..window.count], self.screen.height, window.count -| 1);
        if (backward) trim.drop_front = 0 else trim.drop_back = 0;
        if (trim.drop_front == 0 and trim.drop_back == 0) {
            if (backward or window.count == 0 or !self.screen.anchor.following()) return false;
            trim.drop_front = 1;
        }
        window.trim(trim.drop_front, trim.drop_back);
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
    self.job = .{ .request = .{ .reveal = .{ .position = 20, .ordinal = 2 }, .feed_page = .{ .direction = .forward, .kinds = .visible, .started_from = null, .from = null } } };
    self.job.request.feed_read = .fill_below;
    self.job.result.rows[0] = .{ .key = .{ .position = 10 }, .offset = 0, .length = 7, .tight = false, .provisional = false };
    self.job.result.rows[1] = .{ .key = .{ .position = 20, .ordinal = 2 }, .offset = 7, .length = 7, .tight = false, .provisional = false };
    self.job.result.rows[2] = .{ .key = .{ .position = 30 }, .offset = 14, .length = 6, .tight = false, .provisional = false };
    self.job.result.row_count = 3;
    self.job.result.low = .{ .position = 10 };
    self.job.result.high = .{ .position = 30 };
    _ = try self.showStaged();
    try std.testing.expectEqualDeep(feed_window.Feed.Anchor{ .at = .{ .key = .{ .position = 20, .ordinal = 2 } } }, held.screen.anchor.anchor);
    try std.testing.expect(held.screen.feed.indexOf(.{ .position = 20, .ordinal = 2 }) != null);
    try std.testing.expectEqualStrings("kept draft", self.input.composition().bytes);
    try std.testing.expectEqual(@as(usize, 4), self.input.composition().cursor);
    self.revealActivity(.{ .position = 10 });
    try self.scroll(false, 1);
    try std.testing.expect(self.asks.reveal == .none);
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
    self.job = .{ .request = .{ .reveal = key, .feed_page = .{ .direction = .forward, .kinds = .visible, .started_from = null, .from = null } } };
    self.job.request.feed_read = .fill_below;
    for (0..3) |i| self.job.result.rows[i] = .{
        .key = .{ .position = 10 + @as(u64, @intCast(i)) * 10 },
        .offset = i * block.len,
        .length = block.len,
        .tight = true,
        .provisional = false,
        .joins_group = true,
    };
    self.job.result.row_count = 3;
    self.job.result.low = .{ .position = 10 };
    self.job.result.high = .{ .position = 30 };
    _ = try self.showStaged();
    try std.testing.expect(held.screen.feed.indexOf(key) != null);
    try std.testing.expectEqualDeep(feed_window.Feed.Anchor{ .at = .{ .key = key } }, held.screen.anchor.anchor);
}

test "Activity reveal leaves other pages but waits for a held permission" {
    const key: feed_window.Key = .{ .position = 20, .ordinal = 2 };
    for ([_]Screen.ViewKind{ .feed, .message, .inspection, .details, .action }) |view| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        _ = held.self.input.append("kept draft");
        held.self.input.editor().setCursor(4);
        held.screen.view = view;
        held.self.revealActivity(key);
        try std.testing.expectEqualDeep(key, (try held.self.nextRead(.allow_margin)).?.reveal);
        try std.testing.expectEqual(.feed, held.screen.view);
        try std.testing.expect(reader_policy.messageShows(held.self.asks.reveal.reading, held.self.pageAsked()));
        try std.testing.expectEqualStrings("kept draft", held.self.input.composition().bytes);
        try std.testing.expectEqual(@as(usize, 4), held.self.input.composition().cursor);
        const asked = held.self.asks.reveal.reading;
        held.self.dropMessageRequest();
        try std.testing.expect(!reader_policy.messageShows(asked, held.self.pageAsked()));
    }
    const held = try HeldFrontend.create();
    defer held.destroy();
    _ = held.self.input.append("kept draft");
    const file = try held.adopt(3);
    defer file.close(std.testing.io);
    held.self.app_consent.highlight = .deny;
    held.self.revealActivity(key);
    const held_read = try held.self.nextRead(.allow_margin);
    try std.testing.expect(held_read == null or held_read.? != .reveal);
    try std.testing.expect(held.self.asks.reveal == .queued);
    try std.testing.expectEqual(.action, held.screen.view);
    try std.testing.expectEqual(@as(?u64, 0xa), held.self.app_consent.request);
    try std.testing.expectEqual(.deny, held.self.app_consent.highlight);
    try std.testing.expect(held.screen.action_view != null);
    held.self.app_consent.apply(.withdraw);
    held.self.app_input.permission = null;
    held.screen.withdrawAction();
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
    if (self.reader.thread == null) return .absent;
    const joined = self.reader.joinRead();
    const progress: ReadEnd.Progress = .{ .phase = self.job.request.phase, .rendering = self.job.result.rendering };
    const end: ReadEnd = if (joined.outcome) |_| .complete else |err| if (err == error.Cancelled) .{ .cancelled = progress } else .{ .failed = .{ .err = err, .progress = progress } };
    // A scan that ended may have brought bytes for the held images it could not read, so their next reconcile reads them again.
    if (self.job.request.feed_read == .scan) if (self.app_hooks.thumbnails_retry) |retry| retry(self.app_hooks.context);
    if (joined.read_failure) |failure| {
        self.reading.diagnostic.update(.{ .joined = .{
            .failure = failure,
            .phase = self.job.request.phase,
            .recoverable = end.preparationFailure(),
        } });
    }
    return end;
}

fn presentReadDiagnostic(self: *Self) !void {
    var out = self.notice.compose();
    try self.reading.diagnostic.writeNotice(self.readInspection(), &out);
    self.notice.update(.{ .post = Say.attention(out.buffered()) });
    self.reading.diagnostic.update(.presented);
}

test "frontend joined read diagnostic survives a worker reset and shows as the notice" {
    const Worker = struct {
        fn fail(_: *anyopaque, task: *Task) !void {
            var failure: protocol_reply.ReadFailure = .{ .status = 503, .diagnostic = .{ .type = .{}, .code = .{} } };
            try failure.diagnostic.type.set("busy");
            try failure.diagnostic.code.set("host_busy\x1b\n");
            return task.requests().failRead(failure);
        }
        fn idle(_: *anyopaque, _: *Task) !void {}
    };
    var self: Self = .{ .init = undefined, .store = "unused", .session = "unused", .directory = "unused", .files = undefined, .command = undefined, .job = .{ .request = .{ .phase = .message } } };
    self.init.io = std.testing.io;
    self.input.init();
    try self.reader.start(std.testing.io, &self, Worker.fail);
    try self.settleReader();
    try std.testing.expect(self.reading.diagnostic.owing() != null);
    try std.testing.expect(self.reader.read_failure == null);
    try self.reader.start(std.testing.io, &self, Worker.idle);
    try self.reader.join();
    self.input.init();
    self.submission = .{ .io = std.testing.io, .store = self.store, .directory = self.directory, .input = &self.input, .environment = .empty, .core = .{ .destination = .{ .existing = self.session } } };
    self.stop();
    const settled = self.settle({});
    for ([_]anyerror{ error.WriteFailed, error.SystemResources }) |cause|
        try std.testing.expectEqual(cause, settled.failure(.final_exit, cause).?);
    try self.presentReadDiagnostic();
    try std.testing.expect(self.reading.diagnostic.owing() == null);
    try say_text.expect("! Message unavailable. HTTP 503; type: busy; code: host_busy\\x1b\\n", self.notice.pending().?);
}

fn applyReader(self: *Self, end: ReadEnd, attached: ?Attached) !void {
    const request = &self.job.request;
    const phase = request.phase;
    const read = request.feed_read;
    const applied = reader_policy.apply(.{
        .end = end,
        .phase = phase,
        .feed_landed = read == .opening or read == .scan,
        .diagnostic = self.reading.diagnostic.owing() != null,
        .hint_owed = self.hint.owed() and !self.line.labelled(),
        .same_first = if (self.line.firstMessage()) |first| request.hint_first != null and std.meta.eql(first, request.hint_first.?) else false,
    });
    const result = switch (applied) {
        .none => return,
        .unavailable => |unavailable| {
            if (unavailable.fill) {
                self.reading.fills = self.reading.fills.failed(read, request.feed_page.?);
                self.observeFeed();
            }
            if (unavailable.say)
                self.notice.update(.{ .post = switch (reader_policy.unavailable(phase, self.readInspection())) {
                    .say => |said| said,
                    .copy => reader_policy.copyFailure(self.inspection.kind().copy == .file, end.failed.err),
                } });
            return;
        },
        .result => |result| result,
    };
    if (result.withdraw_notice) self.notice.update(.withdraw);
    var observed: ?session_list.Snapshot = null;
    if (result.adopt) {
        const adopted = &self.job.result;
        observed = adopted.work.snapshot();
        self.live.work = observed.?.work;
        self.queue.update(.{ .landed = .{ .cutoff = adopted.queue_cutoff, .queued = adopted.queued, .line = adopted.queued_line } });
        if (attached) |pending| if (self.screen.feed.indexOf(pending.row) != null) {
            _ = self.submission.send(.{ .observe = .{ .pending = .{ .key = pending.key, .position = pending.row.position, .page_all = true, .adopted = true, .queue = self.queue.facts() } } }) catch unreachable;
        };
        if (request.accepted) |probe| if (adopted.accepted) |verdict| self.settleAccepted(probe, verdict);
        if (adopted.status or request.open_status or request.watch_status) try self.applyStatus();
        if (adopted.line) |*line| self.line.update(.{ .read = line.* });
        if (adopted.tools) |*rows| {
            self.tool_rows = rows.*;
            try self.toolsEvent(.rows);
        }
        self.live.calls = adopted.calls;
        const cursor = adopted.cursor;
        self.reading.opening.on(.{ .landed = read });
        self.after_upgrade.update(.read_landed);
        self.pace.update(.{ .landed = .{ .asked = request.feed_page.?, .position = cursor.position, .ordinal = cursor.ordinal, .end = cursor.end, .now_ns = std.Io.Clock.awake.now(self.init.io).nanoseconds, .status_owed = self.panel.statusRead().owed or self.tools.shown() } });
    }
    if (result.prepared_action) self.app_consent.apply(.{ .prepared = self.job.result.action });
    if (result.hint) if (self.job.result.hint) |found| self.hint.update(.{ .found = found });
    if (observed) |snapshot| try self.lender.observed(self.lender.context, snapshot, read == .opening);
}

fn settleConfigureObservations(self: *Self, end: ReadEnd) !void {
    if (end == .absent or self.job.request.phase != .inspection or self.job.request.inspection_kind != .requests) return;
    const resolved = self.job.result.resolvedConfigures();
    if (resolved.len == 0) return;
    self.toPanel(.{ .save = .receipt_observed });
    for (resolved) |receipt| {
        _ = try self.lender.step(self.lender.context, self.shownWork(), .{ .configure = .{ .observed = receipt } });
        self.app_info.clearUnconfirmed(receipt);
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
    self.reading.fills = self.reading.fills.failed(.fill_above, FeedPolicy.request(.fill_above, state).?);
    try std.testing.expectEqual(feed_reads.Read.hint, FeedPolicy.nextRead(self.feedState(), .allow_margin).?);
    self.hint.update(.unavailable);
    try std.testing.expect(FeedPolicy.nextRead(self.feedState(), .allow_margin) == null);
}

test "deferred hint settles only for the first message still shown" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    const first: reads.Line.First = .{ .position = 3, .content = .{ .value = .{ .text = .{ .length = 1, .digest = @splat(1) } } } };
    for ([_]enum { same, absence, cancelled, position, content, missing, label, replaced }{ .same, .absence, .cancelled, .position, .content, .missing, .label, .replaced }) |case| {
        self.line = .{ .read = .{ .revision = 1, .end = 3 }, .first = first };
        self.hint = .{};
        self.job = .{ .request = .{ .phase = .hint, .hint_first = first } };
        var text: @import("bounded.zig").Bounded(@import("session_line.zig").max_line_bytes) = .{};
        try text.set("First message");
        self.job.result.hint = .{ .line = text };
        switch (case) {
            .same, .cancelled => {},
            .absence => self.job.result.hint = .absent,
            .position => self.line.first.?.position += 1,
            .content => self.line.first.?.content.value.text.digest[0] += 1,
            .missing => self.line.first = null,
            .label => self.line.label = .{},
            .replaced => self.hint.update(.unavailable),
        }
        try self.applyReader(if (case == .cancelled) .{ .cancelled = .{ .phase = .hint, .rendering = false } } else .complete, null);
        if (case == .same) {
            try std.testing.expectEqualStrings("First message", self.line.title(self.hint.line(), "k7m2qx"));
        } else if (case == .absence or case == .replaced) {
            try std.testing.expect(!self.hint.owed() and self.hint.line() == null);
        } else {
            try std.testing.expect(self.hint.owed());
        }
    }
}

test "archive badges follow only completed server snapshots and stay distinct from work" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    self.line = .{ .read = .{ .revision = 1, .end = 1 } };
    self.live.work.state = .{ .working = .{ .since = 1 } };
    self.live.work.actions.stop = true;
    self.job.request.phase = .activity;
    var buffer: [status_capacity]u8 = undefined;
    for ([_]struct { archive: protocol.SessionArchiveState, work: protocol.WorkState, status: []const u8 }{
        .{ .archive = .archiving, .work = .{ .stopping = .{ .since = 1 } }, .status = "Command accepted\nStopping and archiving" },
        .{ .archive = .archived, .work = .{ .stopped = .{ .since = 1, .cause = .stop } }, .status = "Command accepted\nArchived · /unarchive" },
        .{ .archive = .active, .work = .{ .stopped = .{ .since = 1, .cause = .stop } }, .status = "Command accepted" },
    }) |case| {
        const previous = self.line.archive_state;
        self.job.result = .{ .line = .{ .read = .{ .revision = 1, .end = 2 }, .archive_state = case.archive }, .work = .{ .work = .{ .state = case.work } } };
        try self.applyReader(.{ .cancelled = .{ .phase = .activity, .rendering = false } }, null);
        try std.testing.expectEqual(previous, self.line.archive_state);
        self.job.request.feed_page = FeedPolicy.request(.scan, self.feedState());
        try self.applyReader(.complete, null);
        try std.testing.expectEqual(case.archive, self.line.archive_state);
        try std.testing.expectEqualDeep(case.work, self.live.work.state);
        try std.testing.expectEqualStrings(case.status, statusLines(&buffer, "Command accepted", "", self.line.archive_state));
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
            .live = .{ .work = .{ .state = case.state } },
            .queue = .{ .queued = case.queued, .line = if (case.line) |admission| .{ .admission = admission, .line = line } else null },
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
    const size = (try self.files.inspection.stat(self.init.io)).size;
    if (self.job.request.phase == .inspection and self.inspection.kind() == .command) {
        if (size == 0 and self.job.result.configure.accepted()) {
            // An empty accepted Configure has no output to show over an Overview warning.
            const line = self.lender.line(self.lender.context, false);
            if (line.notice) |notice| if (notice.tone == .attention) {
                self.notice.update(.withdraw);
                return;
            };
        }
        var bytes: [slash_commands_shared.short_result_bytes + 1]u8 = undefined;
        const read = try self.files.inspection.readPositionalAll(self.init.io, bytes[0..@intCast(@min(size, bytes.len))], 0);
        if (slash_commands_shared.resultNotice(self.notice.scratch(slash_commands_shared.short_result_bytes), bytes[0..read])) |said| {
            self.notice.update(.{ .post = said });
            return;
        }
    } else if (size == 0) {
        self.notice.update(.{ .post = slash_commands_shared.no_output });
        return;
    }
    try self.screen.showFile(self.init.io, self.files.inspection, .inspection);
    if (self.inspection.kind() == .requests) self.saved_requests = self.job.result.requests;
    self.notice.update(.withdraw);
}

fn showCopy(self: *Self, answers: session_chrome.NoticeAnswers) !void {
    errdefer if (answers == .panel_copy) {
        self.toPanel(.{ .save = .copy_failed });
    };
    self.notice.update(.{ .post = switch (self.job.result.copied) {
        .no_answer => .quiet("No answer to copy"),
        .no_code => .quiet("No code block"),
        .too_large => .quiet(TerminalText.clipboard_too_large),
        .clipboard => |range| {
            try self.app_hooks.copy(self.app_hooks.context, self.files.scratch, range.start, range.length);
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
    if (self.job.request.open_status) self.toPanel(.served);
    self.app_info.capture(if (self.panel.covers(self.footer.waiting())) .shown else .retained);
}

fn leaveFor(self: *Self, _: Inspection) !void {
    if (!self.panel.shown()) try self.screen.latest();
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

/// Draws the composer alone at `width`, as the frame last presented it.
fn composerFrame(arena: std.mem.Allocator, composer: *Composer, width: u16) !vxfw.Surface {
    const ctx: vxfw.DrawContext = .{ .arena = arena, .cell_arena = arena, .min = .{}, .max = .{ .width = width, .height = 3 }, .cell_size = .{} };
    return composer.widget().draw(ctx);
}

/// Whether the composer's drawn frame shows the caret.
fn composerShowsCaret(arena: std.mem.Allocator, composer: *Composer, width: u16) !bool {
    return (try composerFrame(arena, composer, width)).cursor != null;
}

/// The composer's prompt row as drawn, where the placeholder appears.
fn composerPromptRow(arena: std.mem.Allocator, composer: *Composer, width: u16) ![]const u8 {
    const frame = try composerFrame(arena, composer, width);
    var text: std.ArrayList(u8) = .empty;
    for (0..width) |col| try text.appendSlice(arena, frame.readCell(col, 1).char.grapheme);
    return text.items;
}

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
    size: vxfw.MaxSize = .{ .width = 80, .height = 24 },

    fn create() !*HeldFrontend {
        return createWithDrafts("unused", null);
    }

    fn withEmptySkills() !*HeldFrontend {
        const held = try create();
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
        lender.upgrade = shownUpgrade;
        lender.image_directory = held.directory[0..directory];
        held.self.begin(init, "unused", id, held.directory[0..directory], undefined, undefined, undefined, undefined, screen, &held.interrupted, lender);
        held.self.reading.opening.on(.{ .landed = .opening });
        screen.feed.at_end = true;
        screen.feed.at_start = true;
        held.self.pace.next_ns = std.math.maxInt(i96);
        held.self.submission.environment = .empty;
        const child = held.self.attach(.{ .drafts = drafts, .root = .of(&held.root), .context = held, .leave = onLeave, .copy = onCopy, .on_open = onOpen, .caps = &held.caps, .keep_image = keepImage });
        held.root.session = child;
        held.root.session_keys = held.self.keyOwner();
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

    /// Keeps a pasted image in the fixture's folder under its digest, as the draft image store does.
    fn keepImage(raw: *anyopaque, image: Input.Image, bytes: []const u8) !void {
        const held: *HeldFrontend = @ptrCast(@alignCast(raw));
        try held.tmp.dir.writeFile(std.testing.io, .{ .sub_path = &@import("draft_image_store.zig").fileName(image.digest()), .data = bytes });
    }

    fn shownUpgrade(raw: *anyopaque) session_upgrade.Upgrade {
        const held: *HeldFrontend = @ptrCast(@alignCast(raw));
        return held.upgrade;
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

    fn context(held: *HeldFrontend) vxfw.EventContext {
        return .{ .io = std.testing.io, .alloc = held.arena.allocator(), .cmds = .empty };
    }

    fn deliver(held: *HeldFrontend, ctx: *vxfw.EventContext, event: vxfw.Event) !void {
        testEnsureQueue(&held.self);
        ctx.consume_event = false;
        ctx.phase = .capturing;
        try held.root.widget().captureEvent(ctx, event);
        if (ctx.consume_event) return;
        try held.self.widget().captureEvent(ctx, event);
        if (ctx.consume_event) return;
        ctx.phase = .at_target;
        if (held.self.app_input.permission) |card| {
            try card.widget().handleEvent(ctx, event);
            if (ctx.consume_event) return;
        }
        try held.self.widget().handleEvent(ctx, event);
    }

    fn keys(held: *HeldFrontend, bytes: []const u8) !void {
        var ctx = held.context();
        var parser: vaxis.Parser = .{};
        var at: usize = 0;
        while (at < bytes.len) {
            const result = try parser.parse(bytes[at..], null);
            if (result.n == 0) return error.TestUnexpectedResult;
            at += result.n;
            const event: vxfw.Event = switch (result.event orelse continue) {
                .key_press => |key| .{ .key_press = key },
                .key_release => |key| .{ .key_release = key },
                .paste_start => .paste_start,
                .paste_end => .paste_end,
                else => continue,
            };
            try held.deliver(&ctx, event);
        }
    }

    fn clickStatus(held: *HeldFrontend) !void {
        var ctx = held.context();
        try chromeClick(.status)(&held.self, &ctx);
    }

    fn clickDetails(held: *HeldFrontend) !void {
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

    fn rendered(held: *HeldFrontend, surface: vxfw.Surface) ![]const u8 {
        const width = held.size.width.?;
        const height = held.size.height.?;
        const gpa = held.arena.allocator();
        var screen: vaxis.Screen = try .init(gpa, .{ .rows = height, .cols = width, .x_pixel = 0, .y_pixel = 0 });
        const window: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = width, .height = height, .screen = &screen };
        try surface.render(window, held.self.app_input.composer.widget());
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
        held.self.files.action = file;
        held.self.app_consent.apply(.{ .prepared = 0xa });
        held.self.live.work.first_action = 0xa;
        try held.settle();
        return file;
    }
};

test "App Session request overflow opens in place with Ctrl-O or a continuation click" {
    for ([_]vxfw.MaxSize{ .{ .width = 46, .height = 30 }, .{ .width = 140, .height = 40 } }) |size| {
        for ([_]bool{ false, true }) |typing| {
            for ([_]bool{ false, true }) |click| {
                const held = try HeldFrontend.create();
                defer held.destroy();
                held.size = size;
                const file = try held.adopt(40);
                defer file.close(std.testing.io);
                const initial = try held.shown();
                try std.testing.expect(std.mem.indexOf(u8, initial, "Allow once") != null);
                try std.testing.expect(std.mem.indexOf(u8, initial, "Deny") != null);
                if (typing) try held.keys("kept draft");
                const before = try held.shown();
                if (typing) try std.testing.expect(std.mem.indexOf(u8, before, "kept draft") != null);
                try std.testing.expect(std.mem.indexOf(u8, before, "shift+") == null);
                // The footer sits on the box's bottom edge, so the request keeps that row: 14 lines hidden at 30 rows, 4 at 40.
                const expected = if (size.height.? == 30) "… 14 more lines" else "… 4 more lines";
                try std.testing.expect(std.mem.indexOf(u8, before, expected) != null);
                try std.testing.expect(std.mem.indexOf(u8, before, "row 039") == null);
                try std.testing.expectEqual(.action, held.screen.view);
                if (click) {
                    var ctx = held.context();
                    const preview = &held.self.app_preview;
                    const row: i16 = @intCast(preview.drawn.height);
                    for ([_]Caps.Depth{ .direct, .indexed, .none }) |depth| {
                        errdefer std.debug.print("depth={s}\n", .{@tagName(depth)});
                        held.caps = .{ .depth = depth };
                        _ = try held.draw();
                        try preview.widget().handleEvent(&ctx, .mouse_enter);
                        try preview.widget().handleEvent(&ctx, .{ .mouse = .{ .col = 2, .row = row, .button = .none, .type = .motion, .mods = .{} } });
                        const hovered = try preview.widget().draw(.{ .arena = held.arena.allocator(), .cell_arena = held.arena.allocator(), .min = .{}, .max = .{ .width = preview.size.width, .height = preview.size.height }, .cell_size = .{} });
                        const role = style.of(held.caps, .{ .background = .hover });
                        for (0..hovered.size.width) |col| {
                            const cell = hovered.readCell(@intCast(col), @intCast(row)).style;
                            try std.testing.expectEqual(role.bg, cell.bg);
                            try std.testing.expectEqual(role.ul_style, cell.ul_style);
                            try std.testing.expectEqual(role.reverse, cell.reverse);
                        }
                        try preview.widget().handleEvent(&ctx, .mouse_leave);
                    }
                    held.caps = .{ .depth = .none };
                    _ = try held.draw();
                    for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| {
                        try preview.widget().handleEvent(&ctx, .{ .mouse = .{ .col = 2, .row = row, .button = .left, .mods = .{}, .type = kind } });
                    }
                } else {
                    try held.keys("\x0f");
                    try held.settle();
                }
                const opened = try held.shown();
                try std.testing.expect(std.mem.indexOf(u8, opened, "row 039") != null);
                try std.testing.expect(std.mem.indexOf(u8, opened, "more lines") == null);
                if (typing) try std.testing.expect(std.mem.indexOf(u8, opened, "kept draft") != null);
                try std.testing.expectEqual(.action, held.screen.view);
                try std.testing.expectEqual(@as(?u64, 0xa), held.self.app_consent.request);
                try std.testing.expectEqualStrings(if (typing) "kept draft" else "", held.self.input.composition().bytes);
                try held.keys("\x1b[5~\x1b[5~\x1b[5~\x1b[5~");
                try std.testing.expect(std.mem.indexOf(u8, try held.shown(), "row 000") != null);
            }
        }
    }
}

test "a read asks for history tiles only when the terminal places images at a known cell size" {
    const screen = try std.testing.allocator.create(Screen);
    defer std.testing.allocator.destroy(screen);
    var environment = try std.testing.environ.createMap(std.testing.allocator);
    defer environment.deinit();
    try screen.init(std.testing.io, &environment, false);
    defer screen.deinit();
    var self: Self = .{ .init = undefined, .store = "unused", .session = "unused", .directory = "unused", .files = undefined, .command = undefined, .screen = screen };
    var caps: Caps = .{};
    self.app_hooks.caps = &caps;
    self.init.io = std.testing.io;
    self.app_content = .{ .window = &screen.feed, .anchor = &screen.anchor };
    self.submission = .{ .io = std.testing.io, .store = "unused", .directory = "unused", .input = &self.input, .environment = .empty, .core = .{ .destination = .{ .existing = "unused" } } };

    try std.testing.expect(!self.tilesAllowed());
    try std.testing.expect(!self.freeze(.message).request.tiles);
    self.job = .{};
    caps.images = true;
    try std.testing.expect(self.tilesAllowed());
    try std.testing.expect(self.freeze(.message).request.tiles);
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
        // FeedView, DocumentView and PermissionCard derive their hover role into `look` from the props or caps they are presented, so the scan above cannot see it.
        try std.testing.expectEqualDeep(role, held.self.app_content.look.hover_style);
        try std.testing.expectEqualDeep(role, held.self.app_preview.look.hover_style);
        try std.testing.expectEqualDeep(role, held.self.app_document.look.hover_style);
        try std.testing.expectEqualDeep(role, held.self.app_card.look.hover_style);
        bound += 4;
        try std.testing.expectEqual(5, bound);
    }
}

test "App Session fitting request has no overflow state or open side effect" {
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
        try held.keys("\x0f");
        try held.settle();
        try std.testing.expectEqualStrings(before, try held.shown());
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
    try held.self.reader.start(std.testing.io, &held.self, Worker.read);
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

test "Root routes message double-clicks to the clipboard across a redraw" {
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
    }) |message| for ([_]u16{ 46, 140 }) |width| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        held.size = .{ .width = width, .height = 25 };
        try seedFeed(held.screen, message.bytes);
        var ctx = held.context();
        ctx.io.vtable = &vtable;
        const arena = held.arena.allocator();
        for (0..3) |click| {
            const frame = try held.root.widget().draw(.{ .arena = arena, .cell_arena = arena, .min = .{}, .max = held.size, .cell_size = .{} });
            const at = screenTextPoint(frame, message.text, 0, 0) orelse return error.MissingMessageCell;
            for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| try Pointer.mouse(&ctx, frame, .{ .col = at.col, .row = at.row, .button = .left, .type = kind, .mods = .{} });
            try std.testing.expectEqual(@as(usize, if (click == 0) 0 else 1), clipboardCount(&ctx));
        }
        try std.testing.expectEqualStrings(message.text, lastClipboard(&ctx).?);
    };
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

    try FocusPath.deliver(held, &ctx, .focus_out);
    try FocusPath.deliver(held, &ctx, .focus_in);
    try std.testing.expect(!held.self.app_content.selectionHeld());

    try FocusPath.deliver(held, &ctx, .focus_out);
    try FocusPath.deliver(held, &ctx, .focus_in);
    try std.testing.expect(!held.self.app_content.selectionHeld());
    for ([_]bool{ false, true }) |dragging| {
        try Pointer.mouse(&ctx, frame, .{ .col = web.col, .row = web.row, .button = .left, .type = .press, .mods = .{} });
        try FocusPath.deliver(held, &ctx, .focus_in);
        try std.testing.expect(held.self.app_content.selectionHeld());
        try std.testing.expect(!held.self.app_content.dragging());
        var release_col = web.col;
        if (dragging) {
            try Pointer.mouse(&ctx, frame, .{ .col = web.col + 1, .row = web.row, .button = .left, .type = .drag, .mods = .{} });
            release_col += 1;
            try std.testing.expect(held.self.app_content.dragging());
        }
        try FocusPath.deliver(held, &ctx, .focus_out);
        try std.testing.expect(!held.self.app_content.selectionHeld());
        try FocusPath.deliver(held, &ctx, .focus_in);
        try Pointer.mouse(&ctx, frame, .{ .col = release_col, .row = web.row, .button = .left, .type = .release, .mods = .{} });
        try std.testing.expectEqual(@as(usize, 1), actions.opened);
        try std.testing.expectEqual(@as(usize, 0), clipboardCount(&ctx));
    }
    try Pointer.mouse(&ctx, frame, .{ .col = web.col, .row = web.row, .button = .left, .type = .press, .mods = .{} });
    try Pointer.mouse(&ctx, frame, .{ .col = web.col, .row = web.row, .button = .left, .type = .release, .mods = .{} });
    try std.testing.expectEqual(@as(usize, 2), actions.opened);

    try Pointer.mouse(&ctx, frame, .{ .col = web.col, .row = web.row, .button = .left, .type = .press, .mods = .{} });
    try held.self.app_content.widget().handleEvent(&ctx, .mouse_leave);
    try Pointer.mouse(&ctx, frame, .{ .col = 40, .row = web.row, .button = .left, .type = .release, .mods = .{} });
    try std.testing.expectEqual(@as(usize, 2), actions.opened);
    try std.testing.expectEqual(@as(usize, 1), clipboardCount(&ctx));
    try std.testing.expect(lastClipboard(&ctx).?.len < url.len);

    ctx.cmds.clearRetainingCapacity();
    try Pointer.mouse(&ctx, frame, .{ .col = user.col + 4, .row = user.row, .button = .left, .type = .press, .mods = .{ .alt = true } });
    try Pointer.mouse(&ctx, frame, .{ .col = user.col + 5, .row = user.row, .button = .left, .type = .drag, .mods = .{} });
    try Pointer.mouse(&ctx, frame, .{ .col = user.col + 5, .row = user.row, .button = .left, .type = .release, .mods = .{} });
    try std.testing.expectEqual(@as(usize, 1), actions.quotes);
    try std.testing.expectEqual(@as(usize, 0), clipboardCount(&ctx));

    try Pointer.mouse(&ctx, frame, .{ .col = user.col + 4, .row = user.row, .button = .left, .type = .press, .mods = .{ .alt = true } });
    try held.self.app_content.widget().handleEvent(&ctx, .mouse_leave);
    try Pointer.mouse(&ctx, frame, .{ .col = 40, .row = user.row, .button = .left, .type = .release, .mods = .{} });
    try std.testing.expectEqual(@as(usize, 1), actions.quotes);
    try std.testing.expectEqual(@as(usize, 0), clipboardCount(&ctx));

    const peer = TerminalText.link_open ++ TerminalText.session_link ++ "k7m2qx" ++ TerminalText.link_end ++ "Plan" ++ TerminalText.link_close;
    for ([_][]const u8{ peer, TerminalText.body_on ++ peer ++ TerminalText.body_off }) |content| {
        const document = try HeldFrontend.create();
        defer document.destroy();
        document.size = .{ .width = 140, .height = 25 };
        document.self.app_hooks.on_open = HeldFrontend.recordPeerOpen;
        try document.screen.staging.append(content);
        try document.screen.staging.prepare();
        document.screen.view = .message;
        const document_frame = try document.root.widget().draw(.{ .arena = document.arena.allocator(), .cell_arena = document.arena.allocator(), .min = .{}, .max = document.size, .cell_size = .{} });
        const document_link = screenTextPoint(document_frame, "Plan", 0, 0) orelse return error.MissingDocumentLink;
        var document_ctx = document.context();
        try FocusPath.deliver(document, &document_ctx, .focus_out);
        try FocusPath.deliver(document, &document_ctx, .focus_in);
        try std.testing.expect(!document.self.app_document.dragging());
        for ([_]bool{ false, true }) |dragging| {
            try Pointer.mouse(&document_ctx, document_frame, .{ .col = document_link.col, .row = document_link.row, .button = .left, .type = .press, .mods = .{} });
            try FocusPath.deliver(document, &document_ctx, .focus_in);
            try std.testing.expect(document.self.app_document.dragging());
            var release_col = document_link.col;
            if (dragging) {
                try Pointer.mouse(&document_ctx, document_frame, .{ .col = document_link.col + 1, .row = document_link.row, .button = .left, .type = .drag, .mods = .{} });
                release_col += 1;
                try std.testing.expect(document.self.app_document.dragging());
            }
            try FocusPath.deliver(document, &document_ctx, .focus_out);
            try std.testing.expect(!document.self.app_document.dragging());
            try FocusPath.deliver(document, &document_ctx, .focus_in);
            try Pointer.mouse(&document_ctx, document_frame, .{ .col = release_col, .row = document_link.row, .button = .left, .type = .release, .mods = .{} });
            try std.testing.expectEqual(@as(usize, 0), document.peer_opened);
        }
        try Pointer.mouse(&document_ctx, document_frame, .{ .col = document_link.col, .row = document_link.row, .button = .left, .type = .press, .mods = .{} });
        try Pointer.mouse(&document_ctx, document_frame, .{ .col = document_link.col, .row = document_link.row, .button = .left, .type = .release, .mods = .{} });
        try std.testing.expectEqual(@as(usize, 1), document.peer_opened);
        try std.testing.expectEqualStrings("k7m2qx", &document.peer_id);
    }
}

test "SUI-197 SessionFrontend uses the same release endpoint for copy and quote across feed edges" {
    for (std.enums.values(DragEndpointPath)) |path| try dragEndpointWitness(path);
}

const DragEndpointPath = enum { inside, leave_and_return, release_outside, user_text };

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
        try seedFeed(held.screen, if (path == .user_text)
            TerminalText.user_message_on ++ "abcdef\n" ++ TerminalText.user_message_off
        else
            TerminalText.body_on ++ "abcdef\n" ++ TerminalText.body_off);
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

        if (path == .leave_and_return or path == .release_outside) {
            try held.self.app_content.widget().handleEvent(&ctx, .mouse_leave);
            try Reports.send(&ctx, frame, 32, .{ .row = start.row, .col = Root.list_width }, 'M');
            try std.testing.expect(held.self.app_content.dragging());
            if (path == .leave_and_return) try Reports.send(&ctx, frame, 32, last_motion, 'M');
            try std.testing.expect(held.self.app_content.dragging());
            try std.testing.expect(held.self.feedState().selection_held);
        }

        try Reports.send(&ctx, frame, 0, release, 'm');
        try std.testing.expect(!held.self.feedState().selection_held);
        try std.testing.expect(!held.self.app_content.dragging());
        try std.testing.expectEqual(@as(usize, if (alt) 0 else 1), clipboardCount(&ctx));
        if (!alt) try std.testing.expectEqualStrings("abcde", lastClipboard(&ctx).?);
        const expected_draft = if (alt) "left\n> abcde\nRIGHT" else "leftRIGHT";
        try std.testing.expectEqualStrings(expected_draft, held.self.input.composition().bytes);
        try std.testing.expectEqual(@as(usize, if (alt) "left\n> abcde\n".len else 4), held.self.input.composition().cursor);
        try std.testing.expect(!held.self.input.lent());
        try std.testing.expectEqual(null, held.self.submission.core.intent);

        try Reports.send(&ctx, frame, 0, release, 'm');
        try std.testing.expectEqual(@as(usize, if (alt) 0 else 1), clipboardCount(&ctx));
        try std.testing.expectEqualStrings(expected_draft, held.self.input.composition().bytes);
    }
}

test "SUI-144 SessionFrontend cancels copy selection when its feed context is covered" {
    const Pointer = @import("testing/app_events.zig");
    const Context = enum { consent, info, standalone, settings, message, paste, focus, resize, leaving };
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
                held.self.app_consent.apply(.{ .adopt = 41 });
                held.self.app_input.permission = &held.self.app_card;
            },
            .info => held.self.panel.open = true,
            .standalone => held.self.app_info.rows.standalone = .{ .row = ChatInfo.Row.effort.index() },
            .settings => held.root.input.layer = .settings,
            .message => held.screen.view = .message,
            .paste => held.root.input.pasting = true,
            .focus => {
                try std.testing.expect(try held.root.focusList(&ctx));
                try std.testing.expect(!held.self.app_content.selectionHeld());
            },
            .resize => {
                held.size.width = (held.size.width orelse 0) + 1;
                _ = try held.self.widget().draw(.{ .arena = held.arena.allocator(), .cell_arena = held.arena.allocator(), .min = .{}, .max = held.size, .cell_size = .{} });
            },
            .leaving => held.self.presence = .{ .leaving = .returned },
        }

        if ((gesture == .press and context != .focus and context != .standalone) or context == .resize) {
            _ = try held.self.widget().draw(.{ .arena = held.arena.allocator(), .cell_arena = held.arena.allocator(), .min = .{}, .max = held.size, .cell_size = .{} });
        }
        ctx.consume_event = false;
        try held.self.widget().captureEvent(&ctx, .{ .mouse = .{ .col = user.col, .row = user.row, .button = .left, .type = .release, .mods = .{} } });
        try std.testing.expect(ctx.consume_event);
        try std.testing.expect(!held.self.app_content.dragging());
        try std.testing.expect(!held.self.app_content.selectionHeld());
        try std.testing.expectEqual(@as(usize, 0), clipboardCount(&ctx));

        held.self.app_consent.apply(.withdraw);
        held.self.app_input.permission = null;
        held.self.panel.open = false;
        held.self.app_info.closeStandaloneChoice();
        held.root.input.layer = .main;
        held.root.input.area = .main;
        held.root.input.pasting = false;
        held.screen.view = .feed;
        held.self.presence = .here;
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
    const Case = enum { document, preview, settings, replacement, withdrawal, departure };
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
            self.app_consent.apply(.{ .adopt = 41 });
            self.app_input.permission = &self.app_card;
        }
        try held.screen.browsing.append("first\nsecond\nthird\n");
        try held.screen.browsing.prepare();
        _ = try held.draw();
        var ctx = held.context();
        try view.widget().handleEvent(&ctx, .{ .mouse = .{ .col = 0, .row = 1, .button = .left, .type = .press, .mods = .{} } });
        try view.widget().handleEvent(&ctx, .{ .mouse = .{ .col = 0, .row = 0, .button = .left, .type = .drag, .mods = .{} } });
        const due = view.selection.?.edge_scroll.scroll_at.?;
        self.app_content.reveal = .{ .mark = .{ .copied = .{ .key = .{ .position = 1 }, .until_ms = due } } };
        switch (case) {
            .document, .preview => {},
            .settings => held.root.input.layer = .settings,
            .replacement => held.screen.browsing.clear(),
            .withdrawal => {
                self.app_consent.apply(.withdraw);
                self.app_input.permission = null;
                held.screen.withdrawAction();
            },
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

/// Leaves the session the way Esc from an empty box does, keeping the typed draft for the next visit.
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

/// Sets the activity read a settled scan needs: `job.request.feed_page` is the page the scan lands on.
fn armActivityRead(held: *HeldFrontend) void {
    held.self.job.request.phase = .activity;
    held.self.job.request.feed_read = .scan;
    held.self.job.request.feed_page = FeedPolicy.request(.scan, held.self.feedState());
}

fn startReader(held: *HeldFrontend, worker: Task.Run) !void {
    try held.self.reader.start(std.testing.io, &held.self.job, worker);
    try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), &held.self.reader, struct {
        fn done(reader: *Task) bool {
            return reader.completed();
        }
    }.done);
}

/// Runs the reader to completion with `worker`, then delivers the tick that settles it.
fn finishReader(held: *HeldFrontend, ctx: *vxfw.EventContext, worker: Task.Run) !void {
    try startReader(held, worker);
    try held.deliver(ctx, .tick);
}

/// Settles, on a scratch context, every read the last settle launched, so the next tick finds no worker result.
fn settleFollowUps(held: *HeldFrontend) !void {
    var scratch = held.context();
    var settled: usize = 0;
    while (held.self.reader.thread != null) : (settled += 1) {
        if (settled == 8) return error.TestUnexpectedResult;
        try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), &held.self.reader, struct {
            fn done(reader: *Task) bool {
                return reader.completed();
            }
        }.done);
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
    // Commit 1 recorded these from the code before the frame-request owner moved. Named delta in the
    // owner commit: drag_scroll_up was false (it waited for the next tick); appDragScroll now requests its own frame.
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
                // A preparation failure is recoverable: the tick presents the read diagnostic.
                armActivityRead(held);
                held.self.job.request.phase = .fill;
                try finishReader(held, &ctx, RowWorkers.fail);
            },
            .reader_cancelled => {
                // An active cancelled read ends the tick with error.Cancelled; no frame is requested.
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
                try held.self.reader.start(std.testing.io, &held.self.job, RowWorkers.untilReleased);
                try held.deliver(&ctx, .tick);
                // Let the worker finish and settle it on a scratch context so the recorded value is the pending tick alone.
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
                armActivityRead(held);
                try finishReader(held, &ctx, RowWorkers.ok);
                // The settle tick launches the next feed read on a real thread; settle it, so the measured tick is idle.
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
                // A press on a feed word holds a copy selection; focus loss must drop it and request a frame.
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
            .action => a.self.live.work.first_action = 1,
            .command => a.self.inspection.busy = true,
        }
        defer {
            a.self.submission.core.intent = null;
            a.self.live.work.first_action = null;
            a.self.inspection.update(.ended);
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

test "App Session draft handoff preserves valid overflow-rejected and malformed-rejected input" {
    const Open = struct {
        fn peer(_: *anyopaque, _: *vxfw.EventContext, _: *const [session_id.bytes]u8) !void {}
    };
    const gpa = std.testing.allocator;
    const full = try gpa.alloc(u8, Input.capacity);
    defer gpa.free(full);
    @memset(full, 'x');
    const cases = [_]struct { bytes: []const u8, rejected: ?keymap.Refusal }{
        .{ .bytes = "first\nαbeta", .rejected = null },
        .{ .bytes = full, .rejected = .overflow },
        .{ .bytes = "first\nαbeta", .rejected = .invalid },
        .{ .bytes = "", .rejected = .invalid },
    };
    for (cases) |case| {
        for ([_]enum { back, peer, detached }{ .back, .peer, .detached }) |path| {
            var drafts: session_drafts.Drafts = .{};
            defer drafts.deinit(gpa);
            const cursor = case.bytes.len - @min(case.bytes.len, 2);
            {
                const a = try HeldFrontend.createWithDrafts("aaaaaa", &drafts);
                defer a.destroy();
                try a.keys(case.bytes);
                if (case.bytes.len != 0) try a.keys("\x1b[D\x1b[D");
                if (case.rejected) |why| try a.keys(if (why == .overflow) "x" else "\xff");
                try std.testing.expectEqualStrings(case.bytes, a.self.input.composition().bytes);
                try std.testing.expectEqual(cursor, a.self.input.composition().cursor);
                try std.testing.expectEqual(case.rejected, a.self.input.snapshot().rejected);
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
                try b.keys("other\x1b[D");
                try departHeld(b);
            }
            {
                const a = try HeldFrontend.createWithDrafts("aaaaaa", &drafts);
                defer a.destroy();
                try std.testing.expectEqualStrings(case.bytes, a.self.input.composition().bytes);
                try std.testing.expectEqual(cursor, a.self.input.composition().cursor);
                try a.keys("\r");
                try std.testing.expectEqual(@as(u64, if (case.rejected == null) 1 else 0), a.self.asks.sent);
                if (case.rejected) |why| try say_text.expect(refusedNotice(why), a.self.notice.current(a.self.nowMs()).?);
                try std.testing.expectEqualStrings("", a.self.input.composition().bytes);
            }
            {
                const b = try HeldFrontend.createWithDrafts("bbbbbb", &drafts);
                defer b.destroy();
                try std.testing.expectEqualStrings("other", b.self.input.composition().bytes);
                try std.testing.expectEqual(@as(usize, 4), b.self.input.composition().cursor);
            }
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
            try std.testing.expectEqual(@as(u64, 1), a.self.asks.sent);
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

test "Ctrl-R while an Action waits recovers nothing and keeps the draft" {
    for ([_][]const u8{ "\x12", "\x1b[114;5u", "\x1b[27;5;114~" }) |ctrl_r| {
        errdefer std.debug.print("ctrl_r={s}\n", .{ctrl_r[1..]});
        const held = try HeldFrontend.create();
        defer held.destroy();
        held.self.live.work.actions.retry_offer = 31;
        held.self.live.work.turn = 7;
        try held.keys("kept");
        const file = try held.adopt(3);
        defer file.close(std.testing.io);
        try std.testing.expectEqual(@as(?u64, 0xa), held.self.app_consent.request);
        try stepKeys(held, ctrl_r);
        try std.testing.expectEqualStrings("kept", held.self.input.composition().bytes);
        try std.testing.expect(held.self.submission.facts().view == null);
        try std.testing.expectEqual(@as(?u64, 0xa), held.self.app_consent.request);
    }
}

test "every way out of the conversation ends consent, from the card" {
    for ([_][]const u8{ "\x03", "\x1b[99;5u" }) |key| {
        errdefer std.debug.print("key={x}\n", .{key});
        const held = try HeldFrontend.create();
        defer held.destroy();
        const file = try held.adopt(3);
        defer file.close(std.testing.io);
        try std.testing.expect(held.self.app_consent.asking());
        try stepKeys(held, key);
        try std.testing.expectEqual(departure.Presence{ .leaving = .detached }, held.self.presence);
        try std.testing.expectEqual(@as(?Outcome, .detached), held.left);
        try std.testing.expect(!held.self.app_consent.asking());
    }
}

test "each source admits a slash command while another is active as it always did" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    self.inspection.update(.launched);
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
    try held.keys("draft\x1b");
    try std.testing.expect(self.presence == .here);
    try std.testing.expectEqualStrings("esc again to clear", try barShows(held));
    try std.testing.expectEqualStrings("draft", self.input.composition().bytes);
    self.input.clear();
    self.submission.core.intent = .{ .decision = .{ .action = 1, .choice = .deny } };
    defer self.submission.core.intent = null;
    for ([_]struct { Submission.State, Submission.Publication, ?[]const u8 }{
        .{ .not_started, .not_sent, "Esc returns to the overview once Ctrl-R retries the original." },
        .{ .rejected, .published, null },
    }) |case| {
        self.submission.core.progress.state = case[0];
        self.submission.core.progress.publication = case[1];
        self.notice.update(.withdraw);
        self.notice.update(.dismiss);
        self.presence = .here;
        try held.keys("\x1b");
        if (case[2]) |why| {
            try std.testing.expect(self.presence == .here);
            try std.testing.expectEqualStrings(why, try barShows(held));
            try std.testing.expectEqualStrings(if (case[0] == .not_started) "Not sent" else "! Decision not confirmed", self.chrome.state.text);
            try std.testing.expectEqualStrings("ctrl+r retries original", self.chrome.status.key.label);
        } else try std.testing.expectEqual(departure.Presence{ .leaving = .returned }, self.presence);
    }
    self.presence = .here;
    self.submission.core.intent = null;
    self.submission.core.progress.state = .not_started;
    self.submission.core.progress.publication = .not_sent;
    self.inspection.update(.launched);
    try held.keys("\x1b");
    try std.testing.expect(self.presence == .here);
    self.inspection.update(.ended);
    const file = try held.adopt(4);
    defer file.close(std.testing.io);
    try held.keys("\x1b");
    try std.testing.expect(self.presence == .here);
    try std.testing.expectEqual(@as(?u64, 0xa), self.app_consent.request);
    self.live.work.first_action = null;
    try held.settle();
    try std.testing.expect(self.app_input.permission == null);
    try held.keys("\x1b");
    try std.testing.expectEqual(departure.Presence{ .leaving = .returned }, self.presence);
}

test "Up, Down and Enter take a row only from a list the latest frame drew" {
    const held = try HeldFrontend.withEmptySkills();
    defer held.destroy();
    try held.settle();
    try stepKeys(held, "/\x1b[B");
    try std.testing.expect(held.self.menu.current(held.self.menuSource()) == null);
    try std.testing.expectEqual(@as(usize, 0), held.self.menu.shown.?.highlight);
    try stepKeys(held, "\x15/un\r");
    try std.testing.expect(held.self.submission.core.intent.? == .message);
    try std.testing.expectEqualStrings("/un", try held.self.input.message(held.self.submission.core.intent.?.message));
}

test "Enter takes a drawn command through its existing conversation action" {
    const held = try HeldFrontend.withEmptySkills();
    defer held.destroy();
    const self = &held.self;
    try stepKeys(held, "/un");
    try held.settle();
    try std.testing.expectEqual(.drawn, held.self.menu.shown.?.seen);
    try stepKeys(held, "\r");
    try std.testing.expect(!std.mem.startsWith(u8, try barShows(held), "! Unknown command"));
    try std.testing.expectEqualStrings("", self.input.composition().bytes);
}

test "a key on a draft changed since the latest frame acts on that draft's list when the frame drew one" {
    {
        const held = try HeldFrontend.withEmptySkills();
        defer held.destroy();
        const self = &held.self;
        try held.settle();
        try stepKeys(held, "/u");
        try held.settle();
        try std.testing.expectEqual(.drawn, held.self.menu.shown.?.seen);
        try stepKeys(held, "n\r");
        try std.testing.expect(!std.mem.startsWith(u8, try barShows(held), "! Unknown command"));
        try std.testing.expectEqualStrings("", self.input.composition().bytes);
    }
    const held = try HeldFrontend.withEmptySkills();
    defer held.destroy();
    try stepKeys(held, "/");
    try held.settle();
    try stepKeys(held, "r\x1b[B");
    try std.testing.expectEqual(@as(usize, 1), held.self.menu.shown.?.highlight);
    try held.settle();
    try std.testing.expectEqualStrings("r", held.self.menu.shown.?.list.typed);
    try std.testing.expectEqual(@as(usize, 1), held.self.menu.shown.?.highlight);
    try stepKeys(held, "e\x1b");
    try std.testing.expectEqualStrings("", try barShows(held));
    try std.testing.expectEqualStrings("", held.self.input.composition().bytes);
    try held.settle();
    try std.testing.expect(held.self.menu.shown == null);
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
        .{ .text = "/r", .down = true, .draft = "", .command = "/reload-tools" },
        .{ .text = "/set", .draft = "", .command = "/setup" },
        .{ .text = "/setup --mo", .draft = "/setup --model " },
        .{ .text = "/setup --permission-mode a", .draft = "", .command = "/setup --permission-mode ask" },
        .{ .text = "/eff later", .caret = "/eff".len, .cursor = "/effort".len, .draft = "/effort later" },
    };
    for (cases) |case| for ([_][]const u8{ "\r", "\t", "\x1b[9u" }) |key| {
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

test "Tab accepts drawn skill names and arguments at the caret exactly as Enter" {
    const entries = [_]skill_suggestions.Entry{
        .{ .name = "recap", .description = "Summarise" },
        .{ .name = "review", .description = "Review a change" },
    };
    const Case = struct {
        text: []const u8,
        caret: ?usize = null,
        down: bool = false,
        draft: []const u8,
        cursor: usize,
    };
    for ([_]Case{
        .{ .text = "/rev", .draft = "/review ", .cursor = "/review ".len },
        .{ .text = "Use /re", .down = true, .draft = "Use /review ", .cursor = "Use /review ".len },
        .{ .text = "/rev this change", .caret = "/rev".len, .draft = "/review this change", .cursor = "/review".len },
        .{ .text = "please /rev now", .caret = "please /rev".len, .draft = "please /review now", .cursor = "please /review".len },
        .{ .text = "please /review now", .caret = "please /r".len, .draft = "please /review now", .cursor = "please /review".len },
    }) |case| for ([_][]const u8{ "\r", "\t", "\x1b[9u" }) |key| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        errdefer std.debug.print("skill row acceptance: text={s} key={any}\n", .{ case.text, key });
        defer _ = self.skills.reset();
        try std.testing.expect(self.skills.end(self.skills.next("", false).?, .{ .answered = .{ .entries = @constCast(&entries), .total = entries.len } }, "") == .none);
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
        try std.testing.expectEqual(case.cursor, self.input.composition().cursor);
        try std.testing.expectEqual(session_chrome.FooterFocus.input, self.app_hooks.root.input().field);
        try std.testing.expect(self.submission.core.intent == null);
        try std.testing.expect(self.pending.command() == null);
    };
}

test "Tab cannot take a stale row after draft caret or skill source changes" {
    const entries = [_]skill_suggestions.Entry{.{ .name = "review", .description = "Review" }};
    const Change = enum { narrowed, changed, caret, source };
    for ([_]Change{ .narrowed, .changed, .caret, .source }) |change| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        defer _ = self.skills.reset();
        try std.testing.expect(self.skills.end(self.skills.next("", false).?, .{ .answered = .{ .entries = @constCast(&entries), .total = entries.len } }, "") == .none);
        _ = self.input.append("please /rev");
        _ = try held.draw();
        try std.testing.expect(self.menu.accepting(self.menuSource(), .{ .pick = self.menu.drawnPick().? }) != null);
        switch (change) {
            .narrowed => _ = self.input.append("i"),
            .changed => {
                self.input.clear();
                _ = self.input.append("please /re");
            },
            .caret => self.input.editor().setCursor("please ".len),
            .source => _ = self.skills.reset(),
        }
        const draft = self.input.composition();
        const expected = try std.testing.allocator.dupe(u8, draft.bytes);
        defer std.testing.allocator.free(expected);
        try std.testing.expect(self.menu.accepting(self.menuSource(), .{ .pick = self.menu.drawnPick().? }) == null);
        try held.keys("\t");
        try std.testing.expectEqualStrings(expected, self.input.composition().bytes);
        try std.testing.expectEqual(draft.cursor, self.input.composition().cursor);
        try std.testing.expectEqual(session_chrome.FooterFocus.model, self.app_hooks.root.input().field);
        try std.testing.expect(self.submission.core.intent == null);
        try std.testing.expect(self.pending.command() == null);
    }
}

test "Tab takes the highlighted skill actually drawn while Enter retains pending arrow behavior" {
    const entries = [_]skill_suggestions.Entry{
        .{ .name = "recap", .description = "Summarise" },
        .{ .name = "review", .description = "Review" },
    };
    for ([_][]const u8{ "\r", "\t", "\x1b[9u" }) |key| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        defer _ = self.skills.reset();
        try std.testing.expect(self.skills.end(self.skills.next("", false).?, .{ .answered = .{ .entries = @constCast(&entries), .total = entries.len } }, "") == .none);
        _ = self.input.append("Use /re");
        _ = try held.draw();
        try held.keys("\x1b[B");
        try held.keys(key);
        try std.testing.expectEqualStrings(if (key[0] == '\r') "Use /review " else "Use /recap ", self.input.composition().bytes);
        try std.testing.expect(self.submission.core.intent == null);
        try std.testing.expectEqual(session_chrome.FooterFocus.input, self.app_hooks.root.input().field);
    }
}

test "Tab and pointer refuse effort rows from the previous model until repaint" {
    for ([_]bool{ false, true }) |pointer| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        self.line.read = .{ .revision = 1, .end = 1 };
        try self.line.model.set("unlisted-model");
        _ = self.input.append("/effort ");
        _ = try held.draw();
        const pick = self.menu.drawnPick().?;
        try std.testing.expectEqualStrings("none", self.menu.shown.?.list.entries[pick.index].word);
        try self.line.model.set("gpt-4o");
        if (pointer) {
            var ctx = held.context();
            try appSelectCommand(self, &ctx, pick);
        } else try held.keys("\t");
        try std.testing.expectEqualStrings("/effort ", self.input.composition().bytes);
        try std.testing.expect(self.pending.command() == null);
        try std.testing.expect(self.pending.edit() == null);
        try std.testing.expect(self.submission.core.intent == null);
        self.app_hooks.root.input().field = .input;
        _ = try held.draw();
        const fresh = self.menu.drawnPick().?;
        try std.testing.expectEqualStrings("default", self.menu.shown.?.list.entries[fresh.index].word);
        if (pointer) {
            var ctx = held.context();
            try appSelectCommand(self, &ctx, fresh);
        } else try held.keys("\t");
        try std.testing.expectEqualStrings("/effort default", self.pending.takeCommand().?);
        try std.testing.expectEqualStrings("", self.input.composition().bytes);
        try std.testing.expect(self.submission.core.intent == null);
    }
}

test "Tab outside a drawn slash row retains footer navigation and the draft" {
    const Case = struct { text: []const u8, draw: bool = true, closed: bool = false, rejected: bool = false };
    for ([_]Case{
        .{ .text = "" },
        .{ .text = "ordinary text" },
        .{ .text = "/genuinely-unknown" },
        .{ .text = "/rename my chat" },
        .{ .text = "/eff", .draw = false },
        .{ .text = "/eff", .closed = true },
        .{ .text = "/eff", .rejected = true },
    }) |case| {
        const held = try HeldFrontend.withEmptySkills();
        defer held.destroy();
        const self = &held.self;
        _ = self.input.append(case.text);
        if (case.draw) _ = try held.draw();
        if (case.closed) self.menu.shown.?.close();
        if (case.rejected) self.input.editor().rejected = .invalid;
        try std.testing.expect(self.acceptingRow(self.menuSource(), .enter) == null);
        try held.keys("\t");
        try std.testing.expectEqualStrings(case.text, self.input.composition().bytes);
        try std.testing.expectEqual(case.text.len, self.input.composition().cursor);
        try std.testing.expectEqual(session_chrome.FooterFocus.model, self.app_hooks.root.input().field);
        try std.testing.expect(self.submission.core.intent == null);
        try std.testing.expect(self.pending.command() == null);
    }
}

test "pasted Tab beside a drawn row stays in the draft" {
    const held = try HeldFrontend.withEmptySkills();
    defer held.destroy();
    _ = held.self.input.append("/eff");
    _ = try held.draw();
    try std.testing.expect(held.self.menu.accepting(held.self.menuSource(), .enter) != null);
    try held.keys("\x1b[200~\t\x1b[201~");
    try std.testing.expectEqualStrings("/eff\t", held.self.input.composition().bytes);
    try std.testing.expectEqual(session_chrome.FooterFocus.input, held.root.input.field);
    try std.testing.expect(held.self.submission.core.intent == null);
    try std.testing.expect(held.self.pending.command() == null);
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

test "a fresh Session draws its own command list after the first frame" {
    const held = try HeldFrontend.withEmptySkills();
    defer held.destroy();
    const self = &held.self;
    try stepKeys(held, "/set");
    try std.testing.expect(self.menu.accepting(self.menuSource(), .enter) == null);
    try held.frame();
    try std.testing.expect(self.menu.accepting(self.menuSource(), .enter) != null);
    try held.keys("\t");
    try std.testing.expectEqualStrings("/setup", self.pending.takeCommand().?);
    try std.testing.expectEqualStrings("", self.input.composition().bytes);
    try std.testing.expectEqual(session_chrome.FooterFocus.input, self.app_hooks.root.input().field);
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

test "Esc in an empty box leaves at once" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    try std.testing.expectEqualStrings("", self.input.composition().bytes);
    try held.keys("\x1b");
    try std.testing.expectEqual(departure.Presence{ .leaving = .returned }, self.presence);
}

test "Esc closes the command list first only when the latest frame drew it" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    try held.settle();
    held.self.line.read = .{ .revision = 1, .end = 1 };
    try held.self.line.model.set("gpt-6.1-sol");
    try stepKeys(held, "/effort ");
    try held.settle();
    try std.testing.expectEqual(.drawn, held.self.menu.shown.?.seen);
    try stepKeys(held, "\x1b");
    try std.testing.expectEqualStrings("", held.self.input.composition().bytes);
    try std.testing.expect(held.self.presence == .here);
    try std.testing.expect((try barShows(held)).len == 0);
    try held.settle();
    try std.testing.expect(held.self.menu.shown == null);
    try stepKeys(held, "/st\x1b");
    try std.testing.expectEqualStrings("/st", held.self.input.composition().bytes);
    try std.testing.expectEqualStrings("esc again to clear", try barShows(held));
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
    try held.screen.showFile(std.testing.io, page, .inspection);
    self.inspection.update(.{ .chose = .requests });
    try held.settle();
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
    // The way back to the feed's end sits on the composer's top edge, so Tab reaches it before the footer.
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
        try held.screen.showFile(std.testing.io, page, .inspection);
        self.inspection.update(.{ .chose = .requests });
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

test "Enter on a rejected draft clears it even while a skill list shows" {
    const Fake = struct {
        fn read(_: client.ReadContext, gpa: std.mem.Allocator, _: []const u8, _: []const u8, _: []const u8) !skill_suggestions.Page {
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
    const Host = struct {
        fn respond(listener: *std.Io.net.Server, route: []const u8, body: []const u8) !void {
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
            var header: [256]u8 = undefined;
            var writer = peer.writer(std.testing.io, &.{});
            try writer.interface.writeAll(try std.fmt.bufPrint(&header, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\nX-Rui-Wire-Version: " ++ protocol.wire_version ++ "\r\n\r\n", .{body.len}));
            try writer.interface.writeAll(body);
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
    try self.launch(self.freeze(.permission), reads.permission);
    var facts: protocol.ActivityFacts = .{ .end = 0, .aggregates = .{ .as_of = 0 }, .work = .{ .revision = 1, .work = .{ .state = .{ .approval = .{ .since = 1 } }, .turn = 1, .operation = 1, .first_action = 7 } } };
    try facts.work.workspace.set("/w");
    var page_buffer: [4096]u8 = undefined;
    var page = std.Io.Writer.fixed(&page_buffer);
    try activity_reply.writePage(&page, &facts);
    try Host.respond(&listener, "/v1/activity-page", page.buffered());
    try Host.respond(&listener, "/v1/inspect-session", idleCurrentForTest);
    try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(2)), self, struct {
        fn completed(frontend: *Self) !bool {
            return frontend.reader.completed();
        }
    }.completed);
    try self.settleReader();
    try std.testing.expect(self.presence == .here);
    try std.testing.expect(self.reading.diagnostic.owing() == null);
    try std.testing.expect(!self.app_consent.preparing());
    try std.testing.expect(self.job.result.action == null);
    try std.testing.expect(!self.sendFacts().preparing);
    try std.testing.expect(!held.self.app_consent.asking());
    try std.testing.expectEqual(@as(u64, 0), try action.length(io));
    try std.testing.expectEqualStrings("draft retained", self.input.composition().bytes);
    try self.launch(self.freeze(.activity), reads.scan);
    facts.work.work = .{ .state = .{ .idle = .{ .since = 1 } } };
    page = std.Io.Writer.fixed(&page_buffer);
    try activity_reply.writePage(&page, &facts);
    try Host.respond(&listener, "/v1/activity-page", page.buffered());
    try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(2)), self, struct {
        fn completed(frontend: *Self) !bool {
            return frontend.reader.completed();
        }
    }.completed);
    try self.settleReader();
    try held.settle();
    try std.testing.expect(self.presence == .here);
    try std.testing.expect(self.live.work.first_action == null);
    try std.testing.expect(!held.self.app_consent.asking());
    try held.keys("!");
    try std.testing.expectEqualStrings("draft retained!", self.input.composition().bytes);
}

test "Ctrl-R recovers only as Ctrl-R, never with Shift hidden by its reported text" {
    for ([_]struct { bytes: []const u8, recovery: bool }{
        .{ .bytes = "\x12", .recovery = true },
        .{ .bytes = "\x1b[114;5u", .recovery = true },
        .{ .bytes = "\x1b[114;69u", .recovery = true },
        .{ .bytes = "\x1b[27;5;114~", .recovery = true },
        .{ .bytes = "\x1b[114;6;114u", .recovery = false },
        .{ .bytes = "\x1b[114:114;6u", .recovery = false },
    }) |case| {
        errdefer std.debug.print("bytes={s}\n", .{case.bytes[1..]});
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        self.live.work.actions.retry_offer = 31;
        self.live.work.turn = 7;
        self.submission.core.intent = .{ .message = self.input.submitText("unconfirmed original") };
        self.submission.core.progress.state = .unconfirmed;
        self.submission.core.key = "01234567-89ab-4cde-8012-0123456789ab".*;
        try held.keys(case.bytes);
        try std.testing.expectEqual(case.recovery, self.submission.core.retry != null);
        try std.testing.expect(self.submission.core.intent.? == .message);
    }
}

const quiet_overview: Lender = .{ .context = undefined, .step = struct {
    fn step(_: *anyopaque, _: protocol.session_work.Kind, input: overview_view.ConversationInput) !overview_view.IntentAdmission {
        return if (input == .configure) .admitted else .refused;
    }
}.step, .service = struct {
    fn service(_: *anyopaque) !bool {
        return false;
    }
}.service, .line = struct {
    fn line(_: *anyopaque, _: bool) Lender.Said {
        return .{ .stoppable = false };
    }
}.line, .observed = struct {
    fn observed(_: *anyopaque, _: session_list.Snapshot, _: bool) !void {}
}.observed, .upgrade = struct {
    fn upgrade(_: *anyopaque) session_upgrade.Upgrade {
        return .{};
    }
}.upgrade };

fn heldUpgrade(hold: usize, afters: [2]session_upgrade.After) session_upgrade.Upgrade {
    return if (hold == 0) .{ .run = .checking } else .{ .after = afters[hold - 1] };
}

const FakeOverview = struct {
    stopping: bool = false,
    stops: usize = 0,

    fn step(raw: *anyopaque, work: protocol.session_work.Kind, input: overview_view.ConversationInput) !overview_view.IntentAdmission {
        const fake: *FakeOverview = @ptrCast(@alignCast(raw));
        if (input != .stop) return .refused;
        if (!fake.stopping and work == .working) {
            fake.stops += 1;
            fake.stopping = true;
        }
        return .refused;
    }

    fn service(_: *anyopaque) !bool {
        return false;
    }

    fn line(raw: *anyopaque, can_stop: bool) Lender.Said {
        const fake: *FakeOverview = @ptrCast(@alignCast(raw));
        return .{ .stoppable = can_stop and !fake.stopping };
    }

    fn lender(fake: *FakeOverview) Lender {
        return .{ .context = fake, .step = FakeOverview.step, .service = FakeOverview.service, .line = FakeOverview.line, .observed = quiet_overview.observed, .upgrade = quiet_overview.upgrade };
    }
};

test "Ctrl-X stops the open Session through the overview at once, asking nothing" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    var overview: FakeOverview = .{};
    held.self.lender = overview.lender();
    held.self.line = .{ .read = .{ .revision = 1, .end = 1 } };
    try held.self.line.model.set("gpt-6-sol");
    held.self.live.work.state = .{ .working = .{ .since = 1 } };
    held.self.live.work.actions.stop = true;
    try held.keys("x\x18");
    try std.testing.expectEqual(@as(usize, 1), overview.stops);
    try std.testing.expectEqualStrings("x", held.self.input.composition().bytes);
    try std.testing.expect(held.self.presence == .here);
    try std.testing.expect(!held.self.app_consent.asking());
    try held.keys("\x18");
    try std.testing.expectEqual(@as(usize, 1), overview.stops);
    overview = .{};
    held.self.reading.opening.owed = true;
    try held.keys("\x18");
    try std.testing.expectEqual(@as(usize, 0), overview.stops);
    try std.testing.expect(try rowWith(held, "Session is opening.") != null);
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
    self.pace.next_ns = std.math.maxInt(i96);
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
        measured: bool,
        unicode: bool,
        fn fail(_: *anyopaque, _: *Task) !void {
            return error.ConnectionResetByPeer;
        }
        pub fn run(case: *@This(), _: *Host, _: std.Io.Dir, store: []const u8) !void {
            {
                const cold = try FeedFixture.createWithDrafts("k7m2qx", null);
                defer cold.destroy();
                const held = cold.held;
                held.size = case.size;
                held.caps.unicode = case.unicode;
                held.self.reading.opening.owed = true;
                try held.self.launch(held.self.freeze(.activity), fail);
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
            held.caps.unicode = case.unicode;
            const self = &held.self;
            self.store = store;
            self.reading.opening.owed = true;
            try held.keys("draft");
            try self.launch(self.freeze(.activity), reads.scan);
            try self.settleReader();
            try std.testing.expect(!self.panel.open);
            try held.clickStatus();
            const warm = try held.shown();
            try std.testing.expect(std.mem.indexOf(u8, warm, "ask first") != null);
            try std.testing.expect(std.mem.indexOf(u8, warm, "gpt-5.5") != null);
            try std.testing.expect(std.mem.indexOf(u8, warm, "unavailable") == null);
            try std.testing.expectEqual(case.measured, std.mem.indexOf(u8, warm, "Context") != null);
            if (case.measured) try std.testing.expect(std.mem.indexOf(u8, warm, "0 of 64") != null);
            try self.launch(self.freeze(.activity), fail);
            try std.testing.expectError(error.ConnectionResetByPeer, self.settleReader());
            const stale = try held.shown();
            const refresh = if (case.unicode) " Couldn't refresh · esc" else " Couldn't refresh . esc";
            try std.testing.expect(std.mem.indexOf(u8, stale, refresh) != null);
            try std.testing.expect(std.mem.indexOf(u8, stale, "ask first") != null);
            try held.keys("\x1b");
            try std.testing.expectEqualStrings("draft", self.input.composition().bytes);
        }
    };
    for ([_]vxfw.MaxSize{ .{ .width = 46, .height = 30 }, .{ .width = 140, .height = 40 } }) |size| for ([_]bool{ false, true }) |measured| for ([_]bool{ false, true }) |unicode| {
        const measured_report = try std.mem.replaceOwned(u8, std.testing.allocator, idleCurrentForTest, "\"compaction_trigger\":null,\"context_estimate\":null", "\"compaction_trigger\":\"64\",\"context_estimate\":\"0\"");
        defer std.testing.allocator.free(measured_report);
        var host: Host = .{ .report = if (measured) measured_report else idleCurrentForTest };
        var open: Open = .{ .size = size, .measured = measured, .unicode = unicode };
        try wire.withHost(&host, &open);
    };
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
        // The panel sits inside the closed box: its columns are the feed column less the │ and one cell of ground on each side.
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

test "chat footer background click and the status click share natural panel opening and Escape restores the feed" {
    const picker = @import("model_picker.zig");
    const entries = comptime blk: {
        var result: [10]picker.Entry = undefined;
        for (&result, 0..) |*entry, index| entry.* = .{
            .id = if (index < 2) std.fmt.comptimePrint("luna-{d}", .{index}) else std.fmt.comptimePrint("model-{d}", .{index}),
            .known = false,
            .catalogued = false,
            .providers = connection_names.NameSet.of(&.{provider_route.nameOf(.codex)}),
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
    const Host = struct {
        stopped: bool,
        starts: usize = 0,
        fn held(raw: *anyopaque) bool {
            return @as(*@This(), @ptrCast(@alignCast(raw))).stopped;
        }
        fn lost(_: *anyopaque) void {
            @panic("modal input must not touch Host custody");
        }
        fn start(raw: *anyopaque, _: *vxfw.EventContext) !bool {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.starts += 1;
            return self.stopped;
        }
        fn notice(_: *anyopaque) ?vxfw.Widget {
            return null;
        }
    };
    const Mode = enum { rows, effort, permissions, tools, rename, model };
    for ([_]bool{ false, true }) |stopped| for ([_]bool{ false, true }) |draft| for (std.enums.values(Mode)) |mode| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        try captureInfo(held, "Before");
        if (draft) try held.keys("kept draft");
        var host: Host = .{ .stopped = stopped };
        held.self.app_hooks.host = .{ .context = &host, .held = Host.held, .lost = Host.lost, .startable = Host.held, .start = Host.start, .notice = Host.notice };
        defer held.self.app_hooks.host = null;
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
            try std.testing.expectEqual(stopped, host.stopped);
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
    };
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
            const info_count = std.mem.count(u8, shown, " · info");
            try std.testing.expectEqual(@intFromBool(std.mem.indexOf(u8, shown, "open chat · info actions") != null), info_count);
            for ([_][]const u8{ "Copy last answer", "/help", "Commands", "Marks", "Esc returns", "Ctrl-X twice", "ctrl+g", "ctrl+d", "ctrl+end", "ctrl+c/d", "pgup/pgdn", "first session", "latest / last", "scroll / select" }) |stale|
                try std.testing.expect(std.mem.indexOf(u8, shown, stale) == null);
            return shown;
        }
    };
    for ([_]vxfw.MaxSize{ .{ .width = 140, .height = 40 }, .{ .width = 46, .height = 30 } }) |size| {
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
        const job = self.freeze(.activity);
        try std.testing.expect(job.request.open_status and job.request.watch_status);
        status_page.sample(job.env.status_taken.?);
        try job.env.status_taken.?.label.set("Late inspection");
        job.result.status = true;
        try self.launch(job, struct {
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
    held.self.inspection.update(.launched);
    try held.keys("\r\r");
    try std.testing.expect((try rowWith(held, "couldn't save")) != null);
    try std.testing.expectEqualStrings("kept draft", held.self.input.composition().bytes);
    held.self.inspection.update(.ended);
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
        _ = try overview_view.step(&overview.state, .start_upgrade);
        try std.testing.expect(overview.state.upgrade.run.? == .checking);
        try std.testing.expectEqualStrings("", self.input.composition().bytes);
        try std.testing.expect(self.pending.command() == null);
        try std.testing.expectEqual(session_upgrade.Phase.quiescing, self.upgradePhase());
        try held.settle();
        try std.testing.expect(self.submission.core.retry == null);
        const said = self.lender.line(self.lender.context, false);
        try std.testing.expect(said.notice == null);
        _ = try overview_view.step(&overview.state, .start_upgrade);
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
    for ([_]bool{ false, true }) |typed| for ([_]bool{ false, true }) |command| for ([_]bool{ false, true }) |running| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        try held.keys("kept draft");
        if (typed) try self.pending.queueEdit(.{ .permission = .ask });
        if (command) self.pending.queueCommand("/requests");
        self.inspection.busy = running;
        try std.testing.expectEqual(!typed and !command and !running, self.admitsUpgrade());
        try std.testing.expectEqual(typed, self.pending.edit() != null);
        try std.testing.expectEqual(command, self.pending.command() != null);
        try std.testing.expectEqual(running, self.inspection.running());
        try std.testing.expectEqualStrings("kept draft", self.input.composition().bytes);
        _ = self.pending.takeEdit();
        self.inspection.update(.ended);
    };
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
    try self.reader.start(std.testing.io, self, Worker.read);
    try std.testing.expect(!self.atRest());
    self.reader.cancel();
    _ = self.joinReader();
    try std.testing.expect(self.atRest());
    try self.reader.start(std.testing.io, self, Worker.idle);
    try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), &self.reader, Worker.completed);
    try std.testing.expect(!self.atRest());
    _ = self.joinReader();
    try std.testing.expect(self.atRest());
}

test "an Upgrade hold refuses commands without losing their drafts" {
    const lines = [_][]const u8{ "/requests", "/copy", "/effort low", "/setup" };

    for (lines) |line| {
        errdefer std.debug.print("line={s}\n", .{line});
        const held = try HeldFrontend.create();
        defer held.destroy();
        var overview: ArchiveOverview = .{ .state = undefined };
        try overview.init();
        defer overview.deinit();
        held.self.lender = overview.lender();
        const self = &held.self;
        _ = try overview_view.step(&overview.state, .start_upgrade);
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
            try std.testing.expectEqual(@as(?u64, 0xa), self.app_consent.request);
        } else {
            self.app_consent.apply(.{ .prepared = 0xa });
            self.live.work.first_action = 0xa;
        }
        held.upgrade = heldUpgrade(hold, .{ .reobserving, .blocked });
        if (ticked) try held.settle();
        if (ticked) try std.testing.expect(self.app_input.permission == null and !self.app_consent.asking() and !self.app_consent.preparing());
        try stepKeys(held, "\r");
        try std.testing.expect(self.submission.facts().view == null and self.submission.task.thread == null);
        try held.settle();
        try std.testing.expect(self.app_input.permission == null and !self.app_consent.asking());
        try std.testing.expect(self.submission.facts().view == null and self.submission.task.thread == null);
    };
}

test "upgrade quiescing reobservation and protocol holds refuse a fresh Message without clearing its draft" {
    for (0..3) |hold| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        held.upgrade = heldUpgrade(hold, .{ .reobserving, .blocked });
        try held.keys("never send before safe reattachment\r");
        try std.testing.expect(held.self.submission.facts().view == null);
        try std.testing.expect(held.self.submission.task.thread == null);
        try std.testing.expectEqualStrings("never send before safe reattachment", held.self.input.composition().bytes);
    }
}

const ArchiveOverview = struct {
    state: overview_view.State,
    storage: *overview_view.Storage = undefined,
    archives: usize = 0,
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

    fn step(raw: *anyopaque, work: protocol.session_work.Kind, input: overview_view.ConversationInput) !overview_view.IntentAdmission {
        const self: *ArchiveOverview = @ptrCast(@alignCast(raw));
        switch (input) {
            .other, .configure, .chat_read, .cancel_upgrade, .upgrade_failed => {},
            .stop, .stop_action, .archive, .unarchive, .pin => self.host_inputs += 1,
        }
        const effects = try overview_view.step(&self.state, .{ .conversed = .{ .reference = "k7m2qx".*, .work = work, .input = input } });
        for (effects.slice()) |effect| switch (effect) {
            .archive => |request| {
                self.archives += 1;
                self.archived = request.reference;
                self.requested = request.archived;
            },
            .pin => |request| {
                try std.testing.expectEqualStrings("k7m2qx", &request.reference);
                self.pins += 1;
                self.pin_requested = request.pinned;
            },
            .stop => self.stops += 1,
            .stop_action => |request| {
                self.action_stops += 1;
                self.stopped_action = request.action;
            },
            .cancel_upgrade => self.cancels += 1,
            else => return error.TestUnexpectedEffect,
        };
        return effects.intent_admission;
    }

    fn line(raw: *anyopaque, can_stop: bool) Lender.Said {
        const self: *ArchiveOverview = @ptrCast(@alignCast(raw));
        return overview_view.conversation(&self.state, "k7m2qx".*, can_stop);
    }

    fn upgrade(raw: *anyopaque) session_upgrade.Upgrade {
        const self: *ArchiveOverview = @ptrCast(@alignCast(raw));
        return self.state.upgrade;
    }

    fn observed(raw: *anyopaque, snapshot: session_list.Snapshot, opening: bool) !void {
        const self: *ArchiveOverview = @ptrCast(@alignCast(raw));
        const effects = try overview_view.step(&self.state, .{ .observed = .{ .reference = "k7m2qx".*, .read_version = snapshot.read_version, .work = snapshot.work, .opening = opening } });
        try std.testing.expectEqual(@as(usize, 0), effects.len);
    }

    fn lender(self: *ArchiveOverview) Lender {
        return .{ .context = self, .step = ArchiveOverview.step, .line = ArchiveOverview.line, .service = quiet_overview.service, .observed = ArchiveOverview.observed, .upgrade = ArchiveOverview.upgrade };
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
    self.live.work.state = stopping;
    const job = self.freeze(.activity);
    const text = "▪ Stopped\n";
    try fixture.file.writePositionalAll(std.testing.io, text, 0);
    job.result = .{
        .work = .{ .read_version = .{ .instance = @splat(0xab), .generation = 2 }, .work = stopped },
        .row_count = 1,
        .new_rows = 1,
        .at_start = true,
        .at_end = true,
        .low = .{ .position = 1 },
        .high = .{ .position = 1 },
        .cursor = .{ .position = 1, .end = 1 },
    };
    job.result.rows[0] = .{ .key = .{ .position = 1 }, .offset = 0, .length = text.len, .tight = false, .provisional = false };
    try self.launch(job, struct {
        fn complete(_: *anyopaque, _: *Task) !void {}
    }.complete);
    try self.settleReader();
    const chat = try held.shown();
    try std.testing.expect(std.mem.indexOf(u8, chat, "▪ Stopped") != null);
    try std.testing.expect(std.mem.indexOf(u8, chat, "Stopping") == null);
    try std.testing.expectEqualDeep(stopped.state, self.live.work.state);
    const row = overview.state.find(ref).?;
    try std.testing.expectEqualDeep(stopped.state, overview.state.workOf(row).state);
    try std.testing.expectEqual(stopped.turn, overview.state.workOf(row).turn);
    try std.testing.expect(!ArchiveOverview.line(&overview, false).stoppable);
    try std.testing.expectEqual(@as(usize, 0), overview.state.summary.counts.working);
}

test "Ctrl-X during opening forwards no intent and keeps the draft" {
    for ([_][]const u8{"\x18"}) |chord| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        var overview: ArchiveOverview = .{ .state = undefined };
        try overview.init();
        defer overview.deinit();
        held.self.lender = overview.lender();
        try held.keys("keep draft\x1b[D");
        const revision = held.self.input.revision;
        const cursor = held.self.input.composition().cursor;
        held.self.reading.opening.owed = true;
        try held.keys(chord);
        try std.testing.expectEqual(@as(usize, 0), overview.host_inputs);
        try std.testing.expectEqual(@as(usize, 0), overview.archives);
        try std.testing.expectEqual(@as(usize, 0), overview.stops);
        try std.testing.expectEqualStrings("keep draft", held.self.input.composition().bytes);
        try std.testing.expectEqual(cursor, held.self.input.composition().cursor);
        try std.testing.expectEqual(revision, held.self.input.revision);
    }
}

const UnusedArchiveCommand = struct {
    var calls: usize = 0;

    fn command(_: std.process.Init, _: client.ReadContext, _: []const u8, _: []const u8, _: []u8) !void {
        calls += 1;
        return error.TestUnexpectedCommand;
    }
};

test "conversation slash archive archives a busy Session at once and consumes only its submitted command" {
    for ([_]bool{ false, true }) |completion| {
        const held = try HeldFrontend.withEmptySkills();
        defer held.destroy();
        var overview: ArchiveOverview = .{ .state = undefined };
        try overview.init();
        defer overview.deinit();
        held.self.lender = overview.lender();
        held.self.line.read = .{ .revision = 1, .end = 1 };
        held.self.command = UnusedArchiveCommand.command;
        UnusedArchiveCommand.calls = 0;
        held.self.live.work.state = .{ .working = .{ .since = 1 } };
        held.self.live.work.actions.stop = true;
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
    for ([_]bool{ false, true }) |restore| for ([_]bool{ false, true }) |unknown| {
        const held = try HeldFrontend.create();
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
        if (unknown) _ = try overview_view.step(&overview.state, .{ .archive = .{ .request = .{ .reference = "k7m2qx".*, .archived = !restore }, .outcome = .{ .unconfirmed = "saved-archive-handle" } } });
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
            try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "saved-archive-handle") != null);
        }
    };
}

test "Ctrl-X stops at once beside a typed slash archive, and Enter then archives" {
    for ([_][]const u8{"\r"}) |enter| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        var overview: ArchiveOverview = .{ .state = undefined };
        try overview.init();
        defer overview.deinit();
        held.self.lender = overview.lender();
        held.self.line.read = .{ .revision = 1, .end = 1 };
        held.self.live.work.state = .{ .working = .{ .since = 1 } };
        held.self.live.work.actions.stop = true;
        try held.keys("/archive\x18");
        try std.testing.expectEqual(@as(usize, 1), overview.stops);
        try std.testing.expectEqual(@as(usize, 0), overview.archives);
        try std.testing.expectEqualStrings("/archive", held.self.input.composition().bytes);
        try held.keys(enter);
        try std.testing.expectEqual(@as(usize, 1), overview.archives);
        try std.testing.expectEqualStrings("", held.self.input.composition().bytes);
    }
}

test "SUI-25 archive slash verbs follow observed chat state and preserve command custody" {
    const ArchiveState = protocol.SessionArchiveState;
    const Case = struct { state: ?ArchiveState, command: []const u8, accepted: bool, refusal: ?[]const u8 = null };
    const cases = [_]Case{
        .{ .state = .active, .command = "/archive", .accepted = true },
        .{ .state = .active, .command = "/unarchive", .accepted = false, .refusal = "Unarchive requires an archived chat." },
        .{ .state = .archiving, .command = "/archive", .accepted = false, .refusal = "This chat is still archiving." },
        .{ .state = .archiving, .command = "/unarchive", .accepted = false, .refusal = "This chat is still archiving." },
        .{ .state = .archived, .command = "/archive", .accepted = false, .refusal = "This chat is already archived." },
        .{ .state = .archived, .command = "/unarchive", .accepted = true },
        .{ .state = null, .command = "/archive", .accepted = false, .refusal = "Archive actions are available once the chat opens." },
        .{ .state = null, .command = "/unarchive", .accepted = false, .refusal = "Archive actions are available once the chat opens." },
    };
    for (cases) |case| {
        const held = try HeldFrontend.withEmptySkills();
        defer held.destroy();
        var overview: ArchiveOverview = .{ .state = undefined };
        try overview.init();
        defer overview.deinit();
        held.self.lender = overview.lender();
        held.self.reading.opening.owed = case.state == null;
        if (case.state) |state| {
            held.self.line.read = .{ .revision = 1, .end = 1 };
            held.self.line.archive_state = state;
        }
        try held.keys(case.command);
        try held.keys("\r");
        try std.testing.expectEqual(@as(usize, @intFromBool(case.accepted)), overview.archives);
        try std.testing.expectEqual(@as(usize, @intFromBool(case.accepted)), overview.host_inputs);
        if (case.accepted) try std.testing.expectEqual(std.mem.eql(u8, case.command, "/archive"), overview.requested);
        if (case.refusal) |expected| try std.testing.expectEqualStrings(expected, try barShows(held));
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
        fn step(_: *anyopaque, _: protocol.session_work.Kind, input: overview_view.ConversationInput) !overview_view.IntentAdmission {
            if (input == .archive or input == .unarchive) return error.TestArchiveDispatchFailed;
            return .refused;
        }
    };
    for ([_][]const u8{ "/archive\r", "/unarchive\r" }) |command| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        held.self.lender.step = Failed.step;
        held.self.line.read = .{ .revision = 1, .end = 1 };
        held.self.line.archive_state = if (std.mem.startsWith(u8, command, "/unarchive")) .archived else .active;
        const original = held.self.input.submitText("original");
        try std.testing.expectError(error.TestArchiveDispatchFailed, held.keys(command));
        try std.testing.expectEqualStrings("", held.self.input.composition().bytes);
        try std.testing.expectEqualStrings("original", try held.self.input.message(original));
        try std.testing.expect(held.self.pending.command() == null);
    }
}

test "upgrade holds classify every lender intent before forwarding and allow local cancellation" {
    const inputs: []const overview_view.ConversationInput = &.{ .{ .stop = true }, .{ .archive = .active }, .unarchive };
    for (0..3) |hold| for (inputs) |input| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        var overview: ArchiveOverview = .{ .state = undefined };
        try overview.init();
        defer overview.deinit();
        held.self.lender = overview.lender();
        overview.state.upgrade = heldUpgrade(hold, .{ .blocked, .reobserving });
        try held.self.converse(input);
        try std.testing.expectEqual(@as(usize, 0), overview.host_inputs);
        try std.testing.expectEqual(@as(usize, 0), overview.state.request_count);
        try say_text.expect(session_upgrade.refusal(held.self.upgradePhase()), held.self.notice.pending().?);
        try held.self.converse(.other);
        try std.testing.expectEqual(@as(usize, 0), overview.archives);
        try std.testing.expectEqual(@as(usize, 0), overview.stops);
    };
}

test "upgrade holds refuse slash archive commands without consuming custody" {
    const Path = enum { slash_archive, slash_unarchive };
    for (0..3) |hold| for ([_]protocol.session_work.Kind{ .idle, .working, .approval }) |work| for (std.enums.values(Path)) |path| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        var overview: ArchiveOverview = .{ .state = undefined };
        try overview.init();
        defer overview.deinit();
        held.self.lender = overview.lender();
        held.self.line.read = .{ .revision = 1, .end = 1 };
        held.self.live.work.state = switch (work) {
            .idle => .{ .idle = .{ .since = 1 } },
            .working => .{ .working = .{ .since = 1 } },
            .approval => .{ .approval = .{ .since = 1 } },
            else => unreachable,
        };
        if (path == .slash_unarchive) held.self.line.archive_state = .archived;
        const original = held.self.input.submitText("original request");
        held.self.submission.core.intent = .{ .message = original };
        held.self.submission.core.progress.state = .unconfirmed;
        held.self.submission.core.key = @splat('H');
        try held.keys(switch (path) {
            .slash_archive => "/archive",
            .slash_unarchive => "/unarchive",
        });
        const before = held.self.input.composition();
        const revision = held.self.input.revision;
        overview.state.upgrade = heldUpgrade(hold, .{ .blocked, .reobserving });
        try held.keys("\r");
        try std.testing.expectEqual(@as(usize, 0), overview.host_inputs);
        try std.testing.expectEqual(@as(usize, 0), overview.archives);
        try std.testing.expectEqual(@as(usize, 0), overview.stops);
        try std.testing.expectEqual(@as(usize, 0), overview.state.request_count);
        try std.testing.expectEqualStrings(switch (path) {
            .slash_archive => "/archive",
            .slash_unarchive => "/unarchive",
        }, held.self.input.composition().bytes);
        try std.testing.expectEqual(before.cursor, held.self.input.composition().cursor);
        try std.testing.expectEqual(revision, held.self.input.revision);
        try std.testing.expectEqualStrings("original request", try held.self.input.message(original));
        try std.testing.expectEqualStrings(&@as([36]u8, @splat('H')), &held.self.submission.facts().view.?.key);
        try std.testing.expect(held.self.pending.command() == null);
        try std.testing.expect(held.self.reader.thread == null and held.self.submission.task.thread == null);
    };
}

test "upgrade reobservation retains a refused archive command from the completion list" {
    for ([_][]const u8{ "/arch", "/unar" }) |line| {
        const held = try HeldFrontend.withEmptySkills();
        defer held.destroy();
        var overview: ArchiveOverview = .{ .state = undefined };
        try overview.init();
        defer overview.deinit();
        held.self.lender = overview.lender();
        held.self.line.read = .{ .revision = 1, .end = 1 };
        held.self.line.archive_state = if (std.mem.startsWith(u8, line, "/unar")) .archived else .active;
        try held.keys(line);
        try held.settle();
        overview.state.upgrade.after = .reobserving;
        try held.keys("\r");
        try std.testing.expectEqualStrings(if (std.mem.eql(u8, line, "/arch")) "/archive" else "/unarchive", held.self.input.composition().bytes);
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

test "Alt-J adds no line and keeps the draft; Ctrl-J, Shift-Enter and Alt-Enter each add one" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    try held.settle();
    const Case = struct { key: []const u8, draft: []const u8 };
    for ([_]Case{
        .{ .key = "\x1bj", .draft = "onetwo" },
        .{ .key = "\x1b[106;3u", .draft = "onetwo" },
        .{ .key = "\x1b[27;3;106~", .draft = "onetwo" },
        .{ .key = "\n", .draft = "one\ntwo" },
        .{ .key = "\x1b[13;2u", .draft = "one\ntwo" },
        .{ .key = "\x1b\r", .draft = "one\ntwo" },
        .{ .key = "\x1b[13;3u", .draft = "one\ntwo" },
        .{ .key = "\x1b[27;3;13~", .draft = "one\ntwo" },
    }) |case| {
        errdefer std.debug.print("key={any}\n", .{case.key});
        held.self.input.clear();
        try held.keys("one");
        try held.keys(case.key);
        try held.keys("two");
        try held.settle();
        try std.testing.expectEqualStrings(case.draft, held.self.input.composition().bytes);
        try std.testing.expect(!held.self.input.lent());
    }
}

test "unknown terminal sequences leave the Session draft usable" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    try held.settle();
    for ([_][]const u8{ "\x1b[1114112u", "\x1b[27;3;1114112~" }) |sequence| {
        errdefer std.debug.print("sequence={any}\n", .{sequence});
        held.self.input.clear();
        try held.keys("one");
        try held.keys(sequence);
        try held.keys("two");
        try held.settle();
        try std.testing.expectEqualStrings("onetwo", held.self.input.composition().bytes);
        try std.testing.expectEqual(null, held.self.input.snapshot().rejected);
        try std.testing.expect(std.mem.indexOf(u8, try held.shown(), "onetwo") != null);
        try std.testing.expect(std.mem.indexOf(u8, try held.shown(), "Input rejected") == null);
        try std.testing.expect(!held.self.input.lent());
    }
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
            _ = try requests.activityPage(store, session, .{});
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
        self.pace.cycle.cursor = .{ .position = 19 };
        self.reading.opening.owed = mode == .read_disconnect;
        _ = self.input.replace(.{ .start = 0, .end = 0, .text = "kept draft" });
        var discovery: Discovery = .{};
        self.app_hooks.host = .{ .context = &discovery, .held = Discovery.held, .lost = Discovery.lost, .startable = TestHost.always, .start = Discovery.start, .notice = Discovery.notice };
        self.command = Probe.command;
        self.inspection.update(.{ .chose = if (mode == .command_disconnect) .command else .{ .copy = if (mode == .temporary or mode == .rename) .file else .answer } });
        const job = self.freeze(if (mode == .read_disconnect) .activity else .inspection);
        try self.launch(job, if (mode == .read_disconnect) reads.scan else if (mode == .command_disconnect) reads.runCommand else reads.copyAnswer);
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
        try std.testing.expectEqual(mode == .read_disconnect, self.reading.opening.owing());
        try std.testing.expectEqual(@as(u64, 19), self.pace.cycle.cursor.?.position);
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

test "Host recovery joins unavailable reads in every phase without losing the Session" {
    const Fault = struct {
        failure: anyerror,
        origin: client.FailureOrigin = .local,
        lost: usize = 0,
        fenced: bool = false,
        fn run(raw: *anyopaque, task: *Task) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.fenced) {
                var failure: protocol_reply.ReadFailure = .{ .status = 503, .diagnostic = .{ .type = .{}, .code = .{} } };
                try failure.diagnostic.type.set("busy");
                try failure.diagnostic.code.set("dispatch_fenced");
                return task.requests().failRead(failure);
            }
            task.result.failure_origin = self.origin;
            return self.failure;
        }
        fn held(_: *anyopaque) bool {
            return false;
        }
        fn lose(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.lost += 1;
        }
        fn start(_: *anyopaque, _: *vxfw.EventContext) !bool {
            return false;
        }
        fn notice(_: *anyopaque) ?vxfw.Widget {
            return null;
        }
    };
    var fixture: ChromeFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const self = fixture.self;
    _ = self.input.replace(.{ .start = 0, .end = 0, .text = "kept draft" });
    // Every phase settles a lost Host the same way (session_reading's settle table); the shell
    // runs it once per phase.
    for (std.enums.values(ReadPhase)) |phase| {
        for ([_]anyerror{error.ConnectionRefused}) |failure| {
            var fault: Fault = .{ .failure = failure, .origin = .host_transport };
            self.app_hooks.host = .{ .context = &fault, .held = Fault.held, .lost = Fault.lose, .startable = TestHost.never, .start = Fault.start, .notice = Fault.notice };
            self.job.request.phase = phase;
            self.reading.opening.owed = true;
            self.inspection.busy = phase == .inspection;
            try self.reader.start(std.testing.io, &fault, Fault.run);
            try self.settleReader();
            try std.testing.expectEqual(@as(usize, 1), fault.lost);
            try std.testing.expect(self.reader.thread == null);
            try std.testing.expect(self.reading.opening.owing());
            try std.testing.expect(self.reading.diagnostic.owing() == null);
            try std.testing.expect(self.presence == .here);
            try std.testing.expectEqualStrings("kept draft", self.input.composition().bytes);
        }
    }
    {
        const key: feed_window.Key = .{ .position = 41, .ordinal = 1 };
        var fault: Fault = .{ .failure = error.ConnectionRefused, .origin = .host_transport };
        self.app_hooks.host = .{ .context = &fault, .held = Fault.held, .lost = Fault.lose, .startable = TestHost.never, .start = Fault.start, .notice = Fault.notice };
        self.reading.opening.on(.{ .landed = .opening });
        for (0..2) |round| {
            self.asks.reading = .{ .target = .{ .tool = .{ .key = key, .open = true } }, .asked = self.pageAsked() };
            self.job.request.phase = .tool;
            try self.reader.start(std.testing.io, &fault, Fault.run);
            try self.settleReader();
            try std.testing.expectEqual(round + 1, fault.lost);
            try std.testing.expect(self.asks.reading == null);
            try std.testing.expect(!fixture.screen.feed.tools.isOpen(key));
        }
    }
    var fenced: Fault = .{ .failure = error.HostInvocationFailed, .fenced = true };
    self.app_hooks.host = .{ .context = &fenced, .held = Fault.held, .lost = Fault.lose, .startable = TestHost.never, .start = Fault.start, .notice = Fault.notice };
    self.job.request.phase = .activity;
    try self.reader.start(std.testing.io, &fenced, Fault.run);
    try self.settleReader();
    try std.testing.expectEqual(@as(usize, 1), fenced.lost);
    try std.testing.expect(self.reading.diagnostic.owing() == null);
    var cancelled: Fault = .{ .failure = error.Cancelled, .origin = .host_transport };
    self.app_hooks.host = .{ .context = &cancelled, .held = Fault.held, .lost = Fault.lose, .startable = TestHost.never, .start = Fault.start, .notice = Fault.notice };
    self.job.request.phase = .activity;
    try self.reader.start(std.testing.io, &cancelled, Fault.run);
    try std.testing.expectError(error.Cancelled, self.settleReader());
    try std.testing.expectEqual(@as(usize, 0), cancelled.lost);
    for ([_]anyerror{ error.CanonicalStoreFailure, error.AccessDenied }) |failure| {
        var fault: Fault = .{ .failure = failure };
        self.app_hooks.host = .{ .context = &fault, .held = Fault.held, .lost = Fault.lose, .startable = TestHost.never, .start = Fault.start, .notice = Fault.notice };
        self.job.request.phase = .activity;
        try self.reader.start(std.testing.io, &fault, Fault.run);
        try std.testing.expectError(failure, self.settleReader());
        try std.testing.expectEqual(@as(usize, 0), fault.lost);
    }
}

/// Rendered test text tags a Message the model has not read yet: `faded_tag` goes before the first faint text cell on a User-message band
/// (tinted, or reversed without colour).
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
            fn line(_: *anyopaque, can_stop: bool) Lender.Said {
                return .{ .notice = ChromeFixture.overview_says, .stoppable = can_stop };
            }
        }.line;
        fixture.self.begin(init_, "unused", "k7m2qx", "unused", .{ .scratch = page, .action = page, .inspection = page, .details = page, .actions = .{ page, page }, .parts = page }, undefined, undefined, undefined, fixture.screen, &fixture.interrupted, lender);
        fixture.root = .{ .overview = empty_app_text.widget(), .list = empty_app_text.widget() };
        fixture.widget = fixture.self.attach(.{ .root = .of(&fixture.root), .context = fixture.self, .leave = Hooks.leave, .copy = Hooks.copy, .on_open = Hooks.open, .caps = &fixture.caps });
        fixture.self.reading.opening.on(.{ .landed = .opening });
        fixture.screen.feed.at_end = true;
        fixture.screen.feed.at_start = true;
        fixture.self.pace.next_ns = std.math.maxInt(i96);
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
        if (fixture.root.session == null) try fixture.root.openSession(&fixture.ctx, fixture.widget, fixture.self.keyOwner());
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

    fn clickDetails(fixture: *ChromeFixture) !void {
        testEnsureQueue(fixture.self);
        if (fixture.root.session == null) try fixture.root.openSession(&fixture.ctx, fixture.widget, fixture.self.keyOwner());
        try chromeClick(.details)(fixture.self, &fixture.ctx);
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
    try fixture.root.openSession(&fixture.ctx, fixture.widget, fixture.self.keyOwner());
    const arena = fixture.arena.allocator();
    // Hand-computed absolute column.x, text_x and right_x for the sent bubble "Build the docs…" (15 cells, so a 19-wide band). The feed
    // is a view exactly as wide as its column: the split pane starts at col 41 when wide, and the column is at most 84 wide, centred in
    // the room left after the inset (2 with the list, 1 without). The bubble hugs the column's right edge with its text 2 cells in:
    // 140 -> column 49..132, text 116; 100 -> column 43..99, text 83; 99 -> column 8..91, text 75; 46 -> column 1..45, text 29; 40 -> column
    // 1..39, text 23. The untinted checkmark line stays at column.x. The composer's box spans the same column.
    for ([_]struct { width: u16, column_x: u16, text_x: u16, right_x: u16 }{
        .{ .width = 140, .column_x = 49, .text_x = 116, .right_x = 132 },
        .{ .width = 46, .column_x = 1, .text_x = 29, .right_x = 45 },
        .{ .width = 100, .column_x = 43, .text_x = 83, .right_x = 99 },
        .{ .width = 99, .column_x = 8, .text_x = 75, .right_x = 91 },
        .{ .width = 40, .column_x = 1, .text_x = 23, .right_x = 39 },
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
        // The tinted message draws its lower cap on sent + 1, so the untinted checkmark line is on sent + 2.
        for (start..case.text_x) |col| {
            try std.testing.expectEqualStrings(" ", screen.readCell(@intCast(col), sent).?.char.grapheme);
            try std.testing.expectEqualStrings(" ", screen.readCell(@intCast(col), sent + 1).?.char.grapheme);
        }
        for (start..case.column_x) |col| try std.testing.expectEqualStrings(" ", screen.readCell(@intCast(col), sent + 2).?.char.grapheme);
        try std.testing.expectEqualStrings("✓", screen.readCell(case.column_x, sent + 2).?.char.grapheme);
        // The footer is inline on the composer's bottom edge: "╰" closes the box on the feed column, then "─ " and the back chip
        // (hidden list) and the model, closed by ─╯. The box's left edge is the checkmark line's column and its right side is the
        // bubble's last cell.
        const left = case.column_x;
        const right = case.right_x;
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
    for (running, 0..) |entry, index| self.live.calls.entries[index] = entry;
    self.live.calls.count = running.len;
    self.live.calls.total = 5;
    self.live.work.state = .{ .working = .{ .since = ChromeFixture.now() / 1000 - 12 } };
    self.live.work.actions.stop = true;
    const shown = try fixture.rows();
    // The model is thinking, so the calls still running run in the background: the work line is the only tail row, uncounted.
    const first = ChromeFixture.find(&shown, "◝ Thinking").?;
    try std.testing.expect(std.mem.eql(u8, shown[first], "◝ Thinking · 12s") or std.mem.eql(u8, shown[first], "◝ Thinking · 13s"));
    for ([_][]const u8{ "Read src/overview_view.zig", "Run zig build test", "Read docs/using-rui.md", "more running" }) |gone| {
        for (shown) |line| try std.testing.expect(std.mem.indexOf(u8, line, gone) == null);
    }
    try std.testing.expect(std.mem.startsWith(u8, shown[first + 1], "╭") and std.mem.endsWith(u8, shown[first + 1], "╮"));
    var waiting: usize = 0;
    for (shown) |line| waiting += @intFromBool(std.mem.startsWith(u8, line, "◝ Thinking"));
    try std.testing.expectEqual(@as(usize, 1), waiting);
    self.live.calls = .{};
    self.live.work.state = .{ .idle = .{ .since = 0 } };
    self.live.work.actions.stop = false;
    const idle = try fixture.rows();
    try std.testing.expect(ChromeFixture.find(&idle, "◝") == null and ChromeFixture.find(&idle, "+") == null);
}

test "App Session tail click opens its batch group and a click on the group closes it" {
    var fixture: ChromeFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const self = fixture.self;
    const calls = [_]View.Live.Entry{ ChromeFixture.call(9, 1, "Grep other"), ChromeFixture.call(7, 2, "Read a.zig"), ChromeFixture.call(7, 3, "Read b.zig") };
    for (calls, 0..) |entry, index| self.live.calls.entries[index] = entry;
    self.live.calls.count = calls.len;
    self.live.calls.total = calls.len;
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
    self.live.work.state = .{ .working = .{ .since = ChromeFixture.now() / 1000 } };
    self.live.work.actions.stop = true;
    self.queue.queued = .{ .count = 3, .oldest_position = 50, .newest_admission = 9, .newest_position = 70 };
    self.queue.line = .{ .admission = 9, .line = .{} };
    try self.queue.line.?.line.set("also update docs/using-rui.md");
    const three = try fixture.rows();
    const row = ChromeFixture.find(&three, "(faded)").?;
    try std.testing.expectEqualStrings("(faded) 3 · also update docs/using-rui.md", three[row]);
    // The bubble is the User band the Message becomes: a ground row and a tinted row above its line, a tinted row below it.
    try std.testing.expect(std.mem.startsWith(u8, three[row - 3], "◝ Thinking"));
    for ([_]usize{ row - 2, row - 1, row + 1 }) |blank| try std.testing.expectEqualStrings("", three[blank]);
    try std.testing.expect(std.mem.startsWith(u8, three[row + 2], "╭") and std.mem.endsWith(u8, three[row + 2], "╮"));
    for (three) |line| try std.testing.expect(std.ascii.findIgnoreCase(line, "queued") == null);
    self.queue.queued.count = 1;
    self.queue.queued.oldest_position = 70;
    try std.testing.expectEqualStrings("(faded) also update docs/using-rui.md", (try fixture.rows())[row]);
    self.queue.line.?.admission = 8;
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
        // From the box's top edge down nothing moves; the feed above it ends one row lower now that no row is reserved for the way back.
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
    self.submission.holdAccepted(original, @splat('K'), .{});
    self.submission.core.accepted = .{ .kind = .message, .key = @splat('K') };
    defer _ = self.submission.send(.dispose) catch unreachable;
    _ = self.input.append("next draft");
    self.screen.feed.at_end = false;
    self.reading.opening.on(.{ .landed = .opening });
    try fixture.press(.{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(self.reading.opening.owing());
    try std.testing.expectEqualStrings("next draft", self.input.composition().bytes);
    try std.testing.expectEqualStrings("accepted original", self.submission.message().?.text);
    try std.testing.expect(self.submission.core.intent == null and self.submission.task.thread == null);
    self.reading.opening.on(.{ .landed = .opening });
    try fixture.press(.{ .codepoint = 'r', .mods = .{ .ctrl = true } });
    try std.testing.expect(self.reading.opening.owing());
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
        _ = self.submission.send(.{ .observe = .{ .begin = .{ .key = key, .before = null } } }) catch unreachable;
        var store: protocol.Bounded(protocol.max_store_bytes) = .{};
        try store.set("/canonical-store");
        self.submission.holdAccepted(self.input.submitText("accepted original"), key, store);
        defer _ = self.submission.send(.dispose) catch unreachable;
        _ = self.input.append("next draft");
        self.reading.opening.on(.{ .landed = .opening });
        try std.testing.expect(self.freeze(.activity).request.accepted == null);
        self.reading.opening.owed = true;
        try std.testing.expectEqual(key, self.freeze(.activity).request.accepted.?.key);
        try std.testing.expectEqualStrings("/canonical-store", self.job.request.accepted.?.store.slice());
        self.notice.update(.withdraw);
        self.settleAccepted(.{ .store = store, .key = key }, verdict);
        const released = verdict == .taken or verdict == .stopped;
        try std.testing.expectEqual(!released, self.submission.facts().message_settled);
        const said: []const u8 = switch (verdict) {
            .taken => "Message sent earlier in the conversation",
            .queued => "Message accepted and still queued",
            .unverified => "Message accepted; could not confirm it yet · Enter asks again",
            .elsewhere => "Message accepted on another Store; reopen that Store to settle it",
            .stopped => "! Stopped before it ran · send it again to run it",
        };
        if (verdict == .stopped) {
            try say_text.expect(said, self.notice.current(self.nowMs()).?);
            self.notice.update(.dismiss);
        } else try say_text.expect(said, self.notice.pending().?);
        try std.testing.expectEqualStrings("next draft", self.input.composition().bytes);
        self.notice.update(.withdraw);
        self.settleAccepted(.{ .store = store, .key = key }, verdict);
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
    self.live.work.state = .{ .working = .{ .since = ChromeFixture.now() / 1000 } };
    self.live.work.actions.stop = true;
    self.queue.queued = .{ .count = 1, .oldest_position = 70, .newest_admission = 9, .newest_position = 70 };
    self.queue.line = .{ .admission = 9, .line = .{} };
    try self.queue.line.?.line.set("also update docs/using-rui.md");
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
        self.reading.opening.owed = true;
        const opening = try fixture.rowsAtWidth(width);
        try std.testing.expectEqual(@as(?usize, 23), ChromeFixture.findEnding(&opening, "Opening… ─╯"));
        try std.testing.expectEqualStrings("", self.chrome.status.bar.left.words);
        try fixture.press(.{ .codepoint = 'x', .mods = .{ .ctrl = true } });
        const stopped = try fixture.rowsAtWidth(width);
        try std.testing.expectEqual(@as(?usize, 23), ChromeFixture.findEnding(&stopped, "Session is opening. ─╯"));
        for (stopped) |line| try std.testing.expect(std.mem.indexOf(u8, line, "Opening…") == null);
        for (opening[0..23], stopped[0..23]) |before, during| try std.testing.expectEqualStrings(before, during);
        try std.testing.expect(self.reading.opening.owing());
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
        // The typing row closes on the box's right side, and the typed "a" is the last text before that side's padding.
        const idle = std.mem.trimEnd(u8, opening[22], " ");
        const typing = std.mem.trimEnd(u8, resumed[22], " ");
        try std.testing.expect(std.mem.endsWith(u8, idle, "│") and std.mem.endsWith(u8, typing, "│"));
        try std.testing.expect(!std.mem.endsWith(u8, std.mem.trimEnd(u8, idle[0 .. idle.len - "│".len], " "), "a"));
        try std.testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, typing[0 .. typing.len - "│".len], " "), "a"));
        try std.testing.expectEqualStrings("a", self.input.composition().bytes);
        try std.testing.expect(self.notice.current(self.nowMs()) == null);
        try std.testing.expect(self.reading.opening.owing());
    }
}

test "App Session's facts row ends with the archive badge while the Session is archived or archiving" {
    var fixture: ChromeFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const self = fixture.self;
    const facts = struct {
        // The facts sit on the composer's bottom row: "─ ‹ facts … status ─╯".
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
    self.line.archive_state = .archiving;
    try std.testing.expect(std.mem.indexOf(u8, facts(&try fixture.rows()), "‹ Stopping and archiving") != null);
    self.notice.update(.{ .show = .{ .say = Say.quiet("Copied 3 lines"), .now_ms = ChromeFixture.now() } });
    const shown = try fixture.rows();
    try std.testing.expect(std.mem.indexOf(u8, facts(&shown), "‹ Stopping and archiving") != null);
    try std.testing.expect(ChromeFixture.findEnding(&shown, "Copied 3 lines ─╯") != null);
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
    // The footer is inline on the box's bottom edge after the "╰": the "─ " lead, then the back chip and the model and effort.
    try std.testing.expect(std.mem.startsWith(u8, shown[23], "╰─ ‹ gpt-6-sol · low"));
    try std.testing.expect(std.mem.indexOf(u8, shown[23], "Port the overview") == null);
    try std.testing.expectEqualStrings("Port the overview to vxfw and keep its key table", self.titleName());
    try std.testing.expect(session_line.cells(shown[23], .unicode) <= 80);
}

test "App Session Footer notice replaces the stop hint without changing stoppability" {
    var fixture: ChromeFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const self = fixture.self;
    self.live.work.state = .{ .working = .{ .since = ChromeFixture.now() / 1000 } };
    self.live.work.actions.stop = true;
    ChromeFixture.overview_says = Say.quiet("Port overview to vxfw finished");
    defer ChromeFixture.overview_says = null;
    const shown = try fixture.rows();
    try std.testing.expect(ChromeFixture.findEnding(&shown, "Port overview to vxfw finished ─╯") != null);
    try std.testing.expect(std.mem.startsWith(u8, shown[23], "╰─ ‹"));
    try std.testing.expect(std.mem.indexOf(u8, shown[23], "k7m2qx") == null);
    try std.testing.expect(std.mem.endsWith(u8, shown[23], "Port overview to vxfw finished ─╯"));
    try std.testing.expect(std.mem.indexOf(u8, shown[23], "ctrl+x stop") == null);
    try std.testing.expect(self.chrome.stoppable);
    self.live.work.state = .{ .idle = .{ .since = 0 } };
    self.live.work.actions.stop = false;
    try std.testing.expect(ChromeFixture.findEnding(&try fixture.rows(), "Port overview to vxfw finished ─╯") != null);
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

test "SessionFrontend submission presentation domain keeps Message notes separate from Decision state" {
    const Case = struct { state: Submission.State, rejection: bool = false, environment: bool = false };
    const cases = [_]Case{
        .{ .state = .not_started },
        .{ .state = .submitting },
        .{ .state = .unconfirmed },
        .{ .state = .rejected },
        .{ .state = .rejected, .rejection = true },
        .{ .state = .not_started, .environment = true },
    };
    for ([_]u16{ 46, 140 }) |width| for ([_]Submission.Kind{ .message, .decision }) |kind| for (cases) |case| {
        errdefer std.debug.print("presentation width={d} kind={s} state={s} rejection={} environment={}\n", .{ width, @tagName(kind), @tagName(case.state), case.rejection, case.environment });
        var fixture: ChromeFixture = undefined;
        try fixture.init();
        defer fixture.deinit();
        const self = fixture.self;
        const original = if (kind == .message) self.input.submitText("matrix original") else null;
        self.submission.core.intent = if (original) |ticket|
            .{ .message = ticket }
        else
            .{ .decision = .{ .action = 19, .choice = .allow_once } };
        self.submission.core.progress.state = case.state;
        self.submission.core.key = @splat('K');
        if (case.rejection) {
            var code: protocol.Bounded(protocol.max_code_bytes) = .{};
            try code.set("x\x1b");
            try self.presentAdmission(.{ .rejected = .{ .kind = kind, .code = code } });
        } else if (case.environment) {
            try self.presentAdmission(.{ .failed = .{ .err = error.EnvironmentTooLarge } });
        }
        _ = self.input.append("next draft");
        self.input.editor().setCursor(4);
        const cursor = self.input.composition().cursor;
        const shown = try fixture.rowsAtWidth(width);
        const expected: ?[]const u8 = if (case.environment)
            "! Environment too large; nothing sent"
        else if (case.rejection)
            (if (kind == .message) "! Input rejected: x\\x1b" else "! Decision rejected: x\\x1b")
        else switch (case.state) {
            .not_started => "Not sent",
            .submitting => if (kind == .message) null else "Sending…",
            .unconfirmed => if (kind == .message) "Not confirmed" else "! Decision not confirmed",
            .rejected => "Rejected",
        };
        if (kind == .message) {
            const message_row = ChromeFixture.find(&shown, "(faded) matrix original");
            try std.testing.expect(message_row != null);
            var copies: usize = 0;
            for (shown) |line| {
                copies += std.mem.count(u8, line, "matrix original");
                try std.testing.expect(std.mem.indexOf(u8, line, "Sending") == null);
            }
            try std.testing.expectEqual(@as(usize, 1), copies);
            try std.testing.expectEqualStrings("", self.chrome.status.bar.left.words);
            try std.testing.expectEqualStrings("", self.chrome.status.key.label);
            if (expected) |prefix| {
                const note_row = ChromeFixture.find(&shown, prefix);
                try std.testing.expect(note_row != null);
                try std.testing.expect(note_row.? > message_row.?);
            }
        } else {
            for (shown) |line| try std.testing.expect(std.mem.indexOf(u8, line, "matrix original") == null);
            if (expected) |prefix| {
                var found = false;
                for (shown) |line| if (std.mem.indexOf(u8, line, prefix) != null) {
                    found = true;
                };
                try std.testing.expect(found);
                if (case.state != .submitting) {
                    var drawn: [session_notice.max_line_bytes + 2]u8 = undefined;
                    const left = self.chrome.status.bar.left;
                    try std.testing.expect(std.mem.startsWith(u8, try std.fmt.bufPrint(&drawn, "{s}{s}", .{ left.sign(), left.words }), prefix));
                }
            }
        }
        if (case.environment) for (shown) |line| try std.testing.expect(std.mem.indexOf(u8, line, "ctrl+r") == null);
        if (case.rejection) {
            var codes: usize = 0;
            for (shown) |line| codes += std.mem.count(u8, line, "x\\x1b");
            try std.testing.expectEqual(@as(usize, 1), codes);
        }
        if (case.state == .submitting) try std.testing.expectEqualStrings("", self.chrome.details.label);
        if (case.environment) try std.testing.expectEqualStrings("details", self.chrome.details.label);
        try fixture.clickDetails();
        try std.testing.expectEqual(Screen.ViewKind.details, self.screen.view);
        try std.testing.expectEqualStrings("next draft", self.input.composition().bytes);
        try std.testing.expectEqual(cursor, self.input.composition().cursor);
        if (original) |ticket| try std.testing.expectEqualStrings("matrix original", try self.input.message(ticket));
    };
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
    for ([_]u16{ 46, 140 }) |width| for ([_]Submission.Kind{ .message, .decision }) |kind| {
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
            try std.testing.expect(std.mem.indexOf(u8, repair, "Ctrl-R retries this exact original") == null);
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
    };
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
    try std.testing.expect((try rowWith(held, "Ctrl-R retries this exact original")) == null);
}

test "App Session shows a command's two-line result as a page, both lines whole" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    held.self.files.inspection = try held.tmp.dir.createFile(std.testing.io, "inspection", .{ .read = true });
    defer held.self.files.inspection.close(std.testing.io);
    try held.self.files.inspection.writePositionalAll(std.testing.io, "Rui: Saved defaults.\nrui: Host unavailable; the Session keeps its settings\n", 0);
    held.self.inspection.update(.{ .chose = .command });
    held.self.job.request.phase = .inspection;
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
    try self.chrome.status.key.on_click(self.chrome.status.key.userdata, &fixture.ctx);
    try std.testing.expectEqualStrings("/requests", self.pending.command().?);
    try std.testing.expectEqual(Submission.State.rejected, self.submission.facts().view.?.state);
    _ = self.pending.takeCommand();
    self.submission.core.progress.state = .not_started;
    self.holdFailure(.{ .too_large = null });
    self.files.details = try fixture.tmp.dir.createFile(std.testing.io, "repair-details", .{ .read = true });
    defer self.files.details.close(std.testing.io);
    try self.chrome.status.key.on_click(self.chrome.status.key.userdata, &fixture.ctx);
    try std.testing.expect(self.pending.command() == null);
    try std.testing.expectEqual(Screen.ViewKind.details, self.screen.view);
    try std.testing.expectEqual(Submission.State.not_started, self.submission.facts().view.?.state);
}

test "App Session draws the board's notice and a key dismisses it" {
    var fixture: ChromeFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const self = fixture.self;
    self.notice.update(.{ .show = .{ .say = Say.quiet("Copied 12 lines"), .now_ms = ChromeFixture.now() } });
    _ = try fixture.draw();
    try say_text.expect("Copied 12 lines", self.chrome.status.bar.notice.?);
    try fixture.press(.{ .codepoint = 'a', .text = "a" });
    _ = try fixture.draw();
    try std.testing.expect(self.chrome.status.bar.notice == null);
}

test "App Session question mark encodings append ordinary text to empty and nonempty drafts" {
    var fixture: ChromeFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const self = fixture.self;
    const keys = [_]vaxis.Key{
        .{ .codepoint = '?', .text = "?" },
        .{ .codepoint = '/', .text = "?", .mods = .{ .shift = true } },
        .{ .codepoint = '?', .text = "?", .mods = .{ .shift = true } },
    };
    for (keys) |key| {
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
}

test "App Session copy notices are compact state phrases" {
    var fixture: ChromeFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const self = fixture.self;
    for ([_]struct { result: reads.Copied, words: []const u8 }{
        .{ .result = .no_answer, .words = "No answer to copy" },
        .{ .result = .no_code, .words = "No code block" },
        .{ .result = .too_large, .words = TerminalText.clipboard_too_large },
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
    try fixture.root.openSession(&fixture.ctx, fixture.widget, fixture.self.keyOwner());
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
        // The caret sits after the four typed cells, which start two cells in from the box's left │ on the feed column's left edge in the absolute frame: col 49 at 140
        // (the 99-cell pane at 41, column x 8), col 43 at 100 (the 59-cell pane, column x 2), col 8 at 99 and col 1 at 46.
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
    try fixture.root.openSession(&fixture.ctx, fixture.widget, fixture.self.keyOwner());
    const height = 30;
    // The feed column's right edge in the absolute frame: 132 at 140 (column 49..132), 99 at 100 (43..99), 91 at 99 (8..91), 45 at 46 (1..45).
    for ([_]struct { width: u16, list: bool, right: u16 }{
        .{ .width = 140, .list = true, .right = 132 },
        .{ .width = 46, .list = false, .right = 45 },
        .{ .width = Root.split_at, .list = true, .right = 99 },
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
        // The typing row sits immediately above the footer and closes at the feed column's right edge.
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
        self.pace.next_ns = std.math.maxInt(i96);
        try std.testing.expectEqual(read, FeedPolicy.nextRead(self.feedState(), .allow_margin).?);
        const cycle = self.pace.cycle;
        const text = try std.testing.allocator.dupe(u8, held.screen.feed.document.text());
        defer std.testing.allocator.free(text);
        const job = self.freeze(.fill);
        self.job.request.feed_read = read;
        job.request.feed_page = FeedPolicy.request(read, self.feedState());
        try self.launch(job, Worker.fail);
        try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(2)), self, Worker.complete);
        var ctx = held.context();
        try self.readerWake(&ctx);
        try std.testing.expect(ctx.redraw);
        try std.testing.expectEqual(ReadPhase.fill, self.job.request.phase);
        try std.testing.expectEqualDeep(cycle, self.pace.cycle);
        try std.testing.expectEqualStrings(text, held.screen.feed.document.text());
        try say_text.expect("! Messages unavailable; scroll to retry. HTTP 503; type: busy; code: feed_busy", self.notice.current(self.nowMs()).?);
        try std.testing.expect(self.reading.fills.blocked != null);
        for (0..3) |_| {
            _ = try held.draw();
            try std.testing.expect(FeedPolicy.nextRead(self.feedState(), .allow_margin) == null);
        }
        try fixture.page(.scan, &.{}, false, !down);
        self.pace.next_ns = std.math.maxInt(i96);
        try std.testing.expect(FeedPolicy.nextRead(self.feedState(), .allow_margin) == null);
        self.pace.next_ns = 0;
        try std.testing.expectEqual(feed_reads.Read.scan, FeedPolicy.nextRead(self.feedState(), .allow_margin).?);
        self.live.work.first_action = 1;
        try std.testing.expectEqual(feed_reads.Read.scan, FeedPolicy.nextRead(self.feedState(), .allow_margin).?);
        self.pace.next_ns = std.math.maxInt(i96);
        try std.testing.expectEqual(feed_reads.Read.permission, FeedPolicy.nextRead(self.feedState(), .allow_margin).?);
        self.live.work.first_action = null;
        try self.scroll(!down, 1);
        try std.testing.expect(FeedPolicy.nextRead(self.feedState(), .allow_margin) == null);
        try self.scroll(down, 1);
        try std.testing.expectEqual(read, FeedPolicy.nextRead(self.feedState(), .allow_margin).?);
        self.reading.fills = self.reading.fills.failed(read, FeedPolicy.request(read, self.feedState()).?);
        try self.jumpToEnd();
        try std.testing.expect(self.reading.fills.blocked == null);
    }
}

/// A lender that records the answers the chat gives host_link.
const ChatLink = struct {
    count: usize = 0,
    last: @FieldType(overview_view.ConversationInput, "chat_read") = undefined,
    reads: bool = true,
    owed: ?host_link.Ticket = null,

    fn chatReads(raw: *anyopaque) overview_view.ChatReads {
        const link: *ChatLink = @ptrCast(@alignCast(raw));
        if (link.owed != null) return .owed;
        return if (link.reads) .linked else .own;
    }

    fn take(raw: *anyopaque) ?host_link.Ticket {
        const link: *ChatLink = @ptrCast(@alignCast(raw));
        defer link.owed = null;
        return link.owed;
    }

    fn step(raw: *anyopaque, _: protocol.session_work.Kind, input: overview_view.ConversationInput) !overview_view.IntentAdmission {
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
        lent.chat_reads = ChatLink.chatReads;
        lent.take_chat_read = ChatLink.take;
        return lent;
    }
};

test "a scan answers the read host_link owes only if it started after host_link asked and is no catch-up page, a departing chat drops it, and the next scan waits for host_link while it reads" {
    const fixture = try FeedFixture.create();
    defer fixture.destroy();
    const self = &fixture.held.self;
    var link: ChatLink = .{};
    self.lender = link.lender();
    try fixture.page(.opening, &.{}, true, true);
    // A scan nobody owed answers nothing, and no scan falls due after it on the chat's own clock.
    try fixture.page(.scan, &.{}, true, true);
    try std.testing.expectEqual(@as(usize, 0), link.count);
    try std.testing.expect((FeedPolicy.nextRead(self.feedState(), .allow_margin) orelse .permission) != .scan);
    // host_link asks while a scan is under way: that scan carries nothing.
    const ticket: host_link.Ticket = .{ .slot = .target0, .epoch = 2 };
    try self.launch(self.freeze(.activity), struct {
        fn complete(_: *anyopaque, _: *Task) !void {}
    }.complete);
    link.owed = ticket;
    try self.settleReader();
    try std.testing.expectEqual(@as(usize, 0), link.count);
    // The next scan is due at once and answers the ticket, once.
    try std.testing.expectEqual(feed_reads.Read.scan, FeedPolicy.nextRead(self.feedState(), .allow_margin).?);
    try fixture.page(.scan, &.{}, true, true);
    try std.testing.expectEqual(@as(usize, 1), link.count);
    try std.testing.expectEqualDeep(ticket, link.last.ticket);
    try std.testing.expect(link.last.read);
    try fixture.page(.scan, &.{}, true, true);
    try std.testing.expectEqual(@as(usize, 1), link.count);
    try std.testing.expectEqual(@as(i96, std.math.maxInt(i96)), self.feedState().scan_due_ns);
    // A scan that left a catch-up unfinished keeps sweeping on the chat's own pace, owed or not.
    self.pace.cycle.catchup = .{ .end = 40, .novelty_after = null };
    try std.testing.expectEqual(self.pace.next_ns, self.feedState().scan_due_ns);
    try std.testing.expect(self.pace.next_ns < std.math.maxInt(i96));
    // Its pages read only up to the end frozen before the news, so they leave an owed read owed
    // until the sweep finishes and a fresh scan takes it.
    link.owed = .{ .slot = .target0, .epoch = 3 };
    try std.testing.expectEqual(self.pace.next_ns, self.feedState().scan_due_ns);
    try self.launch(self.freeze(.activity), struct {
        fn complete(_: *anyopaque, _: *Task) !void {}
    }.complete);
    try self.settleReader();
    try std.testing.expectEqual(@as(usize, 1), link.count);
    try std.testing.expect(link.owed != null);
    self.pace.cycle.catchup = null;
    try std.testing.expectEqual(@as(i96, 0), self.feedState().scan_due_ns);
    // A chat that departs while a scan carries the ticket drops it: leaving host_link's interest
    // drops the read, and the Overview is not stepped while the chat goes away.
    try self.launch(self.freeze(.activity), struct {
        fn complete(_: *anyopaque, _: *Task) !void {}
    }.complete);
    try std.testing.expect(link.owed == null);
    _ = self.settle({});
    try std.testing.expectEqual(@as(usize, 1), link.count);
    try std.testing.expect(self.answering_read == null);
    // When host_link stops reading (dialing, held, a lost Host), the chat's own poll is due again.
    link.reads = false;
    try std.testing.expect(self.feedState().scan_due_ns < std.math.maxInt(i96));
}

const FeedFixture = struct {
    held: *HeldFrontend,
    file: std.Io.File,
    const Row = struct { key: u64, text: []const u8, provisional: bool = false, target: ?View.Collapsed = null, message_key: ?[36]u8 = null, excluded_key: ?[36]u8 = null, queue_terminal: bool = false };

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
        if (read == .opening) frontend.reading.opening.on(.created);
        const job = frontend.freeze(if (read == .fill_above or read == .fill_below) .fill else .activity);
        frontend.job.request.feed_read = read;
        job.request.feed_page = FeedPolicy.request(read, frontend.feedState());
        frontend.job.result.row_count = rows.len;
        if (snapshot) |value| {
            frontend.job.result.queued = value.queued;
            frontend.job.result.queued_line = value.shown;
        }
        frontend.job.result.at_start = start;
        frontend.job.result.at_end = end;
        frontend.job.result.low = if (rows.len == 0) null else .{ .position = rows[0].key };
        frontend.job.result.high = if (rows.len == 0) frontend.screen.feed.high else .{ .position = rows[rows.len - 1].key, .ordinal = if (end) std.math.maxInt(u64) else 0 };
        if (read == .opening or read == .scan) frontend.job.result.queue_cutoff = if (frontend.job.result.high) |high| high.position else 0;
        if (frontend.job.result.high) |high| frontend.job.result.cursor = .{ .position = high.position, .ordinal = if (high.ordinal == std.math.maxInt(u64)) null else high.ordinal };
        var offset: u64 = 0;
        for (rows, 0..) |row, i| {
            try self.file.writePositionalAll(std.testing.io, row.text, offset);
            frontend.job.result.rows[i] = .{ .key = .{ .position = row.key }, .offset = offset, .length = row.text.len, .tight = false, .provisional = row.provisional, .message_key = row.message_key, .excluded_key = row.excluded_key, .queue_terminal = row.queue_terminal };
            if (row.target) |target| {
                frontend.job.result.rows[i].collapsed_targets[0] = target;
                frontend.job.result.rows[i].collapsed_count = 1;
            }
            if (row.text.len != 0 and FeedPolicy.isNew(frontend.job.request.feed_page.?, .{ .position = row.key })) frontend.job.result.new_rows += 1;
            offset += row.text.len;
        }
        try frontend.launch(job, struct {
            fn complete(_: *anyopaque, _: *Task) !void {}
        }.complete);
        try frontend.settleReader();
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

test "SUI-166 an attached terminal row hides the queued row it ends" {
    const fixture = try FeedFixture.create();
    defer fixture.destroy();
    const self = &fixture.held.self;
    try fixture.page(.opening, &.{.{ .key = 24, .text = "earlier\n" }}, true, false);
    self.queue.queued = .{ .count = 20, .oldest_position = 5, .newest_admission = 21, .newest_position = 24 };
    self.queue.line = .{ .admission = 21, .line = .{} };
    try self.queue.line.?.line.set("queued-19");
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
    _ = self.submission.send(.{ .observe = .{ .begin = .{ .key = @splat('K'), .before = null } } }) catch unreachable;
    _ = self.submission.send(.{ .observe = .{ .receipt = .{ .key = @splat('K'), .admission = 7 } } }) catch unreachable;
    self.submission.holdAccepted(ticket, @splat('K'), .{});
    defer _ = self.submission.send(.dispose) catch unreachable;
    try fixture.page(.opening, &.{.{ .key = 1, .text = "earlier\n" }}, true, true);
    self.queue.update(.{ .landed = .{ .cutoff = 100, .queued = .{}, .line = null } });
    self.queue.queued = .{ .count = 2, .oldest_position = 3, .newest_admission = 7, .newest_position = 50 };
    self.queue.line = .{ .admission = 7, .line = .{} };
    try self.queue.line.?.line.set("local input");
    try fixture.page(.scan, &.{.{ .key = 3, .text = "", .provisional = true, .message_key = @splat('K') }}, false, false);
    try std.testing.expect(self.queue.through == 100);
    try std.testing.expectEqual(queue_lifecycle.Phase.represented, self.submission.core.queue.message.?.phase);
}

fn queuedAndTakenAcrossWork() !void {
    for ([_]u16{ 46, 140 }) |width| {
        const fixture = try FeedFixture.create();
        defer fixture.destroy();
        const self = &fixture.held.self;
        fixture.held.size.width = width;
        try fixture.page(.opening, &.{.{ .key = 9, .text = "first request\n" }}, true, true);
        self.live.work.state = .{ .working = .{ .since = 1 } };
        const working = try fixture.held.shown();
        try std.testing.expect(std.mem.indexOf(u8, working, "first request") != null);
        try std.testing.expect(std.mem.indexOf(u8, working, "Thinking") != null);
        const ticket = self.input.submitText("waiting one");
        self.submission.holdAccepted(ticket, @splat('K'), .{});
        defer _ = self.submission.send(.dispose) catch unreachable;
        var first_line: queued_line.Line = .{};
        try first_line.set("waiting one");
        try fixture.pageWithQueue(.scan, &.{.{ .key = 10, .text = "", .provisional = true, .message_key = @splat('K') }}, true, true, .{
            .queued = .{ .count = 1, .oldest_position = 10, .newest_admission = 1, .newest_position = 10 },
            .shown = .{ .admission = 1, .line = first_line },
        });
        try std.testing.expect(!self.submission.facts().message_settled);
        self.live.work.state = .{ .working = .{ .since = 1 } };
        const queued = try fixture.held.shown();
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, queued, "waiting one"));
        try std.testing.expect(std.mem.indexOf(u8, queued, "(faded) waiting one") != null);
        self.live.work.state = .{ .working = .{ .since = 1, .compaction = true } };
        const compacting = try fixture.held.shown();
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, compacting, "waiting one"));
        try std.testing.expect(std.mem.indexOf(u8, compacting, "(faded) waiting one") != null);
        try std.testing.expect(std.mem.indexOf(u8, compacting, "Compacting") != null);
        try fixture.page(.scan, &.{.{ .key = 11, .text = "× Tool call · rejected\n" }}, true, true);
        self.queue.queued = .{ .count = 1, .oldest_position = 10, .newest_admission = 1, .newest_position = 10 };
        self.queue.line = .{ .admission = 1, .line = .{} };
        try self.queue.line.?.line.set("waiting one");
        self.live.work.state = .{ .working = .{ .since = 1 } };
        const rejected = try fixture.held.shown();
        try std.testing.expect(std.mem.indexOf(u8, rejected, "Tool call · rejected") != null);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, rejected, "waiting one"));
        try std.testing.expect(std.mem.indexOf(u8, rejected, "(faded) waiting one") != null);
        try fixture.page(.scan, &.{.{ .key = 12, .text = "waiting one\n", .message_key = @splat('K') }}, true, true);
        self.live.work.state = .{ .working = .{ .since = 1 } };
        self.queue.queued = .{ .count = 1, .oldest_position = 13, .newest_admission = 2, .newest_position = 13 };
        self.queue.line = .{ .admission = 2, .line = .{} };
        try self.queue.line.?.line.set("waiting two");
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
        self.live.work.state = .{ .working = .{ .since = 1 } };
        if (rejection_first) {
            try fixture.page(.scan, &.{.{ .key = 10, .text = "× Tool call · rejected\n" }}, true, true);
            self.live.work.state = .{ .working = .{ .since = 1 } };
            const rejected = try held.shown();
            try std.testing.expect(std.mem.indexOf(u8, rejected, "Tool call · rejected") != null);
            try std.testing.expect(std.mem.indexOf(u8, rejected, "Thinking") != null);
            try std.testing.expect(std.mem.indexOf(u8, rejected, "MIDTURN-HI") == null);
        }
        self.queue.queued = .{ .count = 1, .oldest_position = 11, .newest_admission = 1, .newest_position = 11 };
        self.queue.line = .{ .admission = 1, .line = .{} };
        try self.queue.line.?.line.set("MIDTURN-HI");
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
            self.queue.queued = .{};
            self.queue.line = null;
            self.live.work.state = .{ .working = .{ .since = 1 } };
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
            self.queue.queued = .{};
            self.queue.line = null;
            self.live.work.state = .{ .working = .{ .since = 1 } };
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
        self.live.work.state = .{ .working = .{ .since = 1 } };
        self.queue.queued = .{ .count = 1, .oldest_position = 1, .newest_admission = 8, .newest_position = 1 };
        self.queue.line = .{ .admission = 8, .line = .{} };
        try self.queue.line.?.line.set("unrelated queued");
        _ = self.submission.send(.{ .observe = .{ .begin = .{ .key = @splat('K'), .before = self.queue.facts() } } }) catch unreachable;
        const local = try held.shown();
        try std.testing.expect(std.mem.indexOf(u8, local, "(faded) unrelated queued") != null);
        try std.testing.expect(std.mem.indexOf(u8, local, "(faded) 2 ·") == null);
        try std.testing.expect(std.mem.indexOf(u8, local, "(faded) queued original") != null);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, local, "queued original"));
        self.queue.queued = .{ .count = 2, .oldest_position = 1, .newest_admission = 9, .newest_position = 2 };
        self.queue.line = .{ .admission = 9, .line = .{} };
        try self.queue.line.?.line.set("queued original");
        const ambiguous = try held.shown();
        try std.testing.expect(std.mem.indexOf(u8, ambiguous, "(faded) 2 · in Host queue") != null);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, ambiguous, "queued original"));
        try fixture.page(.scan, &.{.{ .key = 2, .text = "", .provisional = true, .message_key = @splat('K') }}, true, true);
        const partial = try held.shown();
        try std.testing.expect(std.mem.indexOf(u8, partial, "(faded) queued original") != null);
        try std.testing.expect(self.submission.facts().queueView(null, true).held);
        self.queue.queued = .{ .count = 1, .oldest_position = 2, .newest_admission = 9, .newest_position = 2 };
        self.queue.line = .{ .admission = 9, .line = .{} };
        try self.queue.line.?.line.set("queued original");
        const pending = try held.shown();
        try std.testing.expect(std.mem.indexOf(u8, pending, "(faded) queued original") != null);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, pending, "queued original"));
        self.queue.queued = .{};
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
    _ = self.submission.send(.{ .observe = .{ .begin = .{ .key = @splat('K'), .before = null } } }) catch unreachable;
    _ = self.submission.send(.{ .observe = .{ .receipt = .{ .key = @splat('K'), .admission = 7 } } }) catch unreachable;
    self.submission.holdAccepted(ticket, @splat('K'), .{});
    defer _ = self.submission.send(.dispose) catch unreachable;
    try fixture.page(.opening, &.{}, true, true);
    self.queue.queued = .{ .count = 2, .oldest_position = 1, .newest_admission = 7, .newest_position = 2 };
    self.queue.line = .{ .admission = 7, .line = .{} };
    try self.queue.line.?.line.set("local input");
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
        // The status row repeats the hint only when the feed bubble does not draw it; the frame check below is the contract.
        if (!self.chrome.noteVisible()) try say_text.expect(action, self.chrome.status.bar.notice.?);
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
    // The composer's footer closes its right side with " ─╯" after the action.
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
    _ = self.submission.send(.{ .observe = .{ .begin = .{ .key = @splat('K'), .before = null } } }) catch unreachable;
    _ = self.submission.send(.{ .observe = .{ .receipt = .{ .key = @splat('K'), .admission = 7 } } }) catch unreachable;
    self.submission.holdAccepted(original, @splat('K'), .{});
    defer _ = self.submission.send(.dispose) catch unreachable;
    try fixture.page(.opening, &.{}, true, true);
    const before = try fixture.held.shown();
    try std.testing.expect(std.mem.indexOf(u8, before, "(faded) local original") != null);
    var other: queued_line.Line = .{};
    try other.set("newer input");
    try fixture.pageWithQueue(.scan, &.{
        .{ .key = 2, .text = "", .provisional = true, .message_key = @splat('K') },
        .{ .key = 4, .text = "", .provisional = true, .message_key = @splat('J') },
    }, true, true, .{
        .queued = .{ .count = 2, .oldest_position = 2, .newest_admission = 8, .newest_position = 4 },
        .shown = .{ .admission = 8, .line = other },
    });
    try std.testing.expect(!self.submission.facts().message_settled);
    const after = try fixture.held.shown();
    try std.testing.expect(std.mem.indexOf(u8, after, "(faded) 2 · newer input") != null);
    try std.testing.expect(std.mem.indexOf(u8, after, "local original") == null);
    _ = self.input.append("next draft");
    try std.testing.expectEqualStrings("next draft", self.input.composition().bytes);
}

fn stoppedQueueHandoff() !void {
    const fixture = try FeedFixture.create();
    defer fixture.destroy();
    const self = &fixture.held.self;
    const ticket = self.input.submitText("stopped original");
    self.submission.holdAccepted(ticket, @splat('K'), .{});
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
    try fixture.page(.opening, &.{.{ .key = 10, .text = "", .provisional = true, .message_key = @splat('K') }}, true, true);
    self.live.work.state = .{ .working = .{ .since = 1 } };
    self.queue.queued = .{ .count = 1, .oldest_position = 10, .newest_admission = 1, .newest_position = 10 };
    self.queue.line = .{ .admission = 1, .line = .{} };
    try self.queue.line.?.line.set("uncertain queued input");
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
    self.submission.holdAccepted(original, @splat('K'), .{});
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

fn uncertainAppliedHandoff() !void {
    const fixture = try FeedFixture.create();
    defer fixture.destroy();
    const self = &fixture.held.self;
    const original = self.input.submitText("keyed original");
    self.submission.core.intent = .{ .message = original };
    self.submission.core.key = @splat('K');
    self.submission.core.progress.state = .unconfirmed;
    self.submission.core.progress.update(.published);
    defer {
        self.submission.core.intent = null;
        self.input.release(original) catch unreachable;
    }
    try fixture.page(.opening, &.{.{ .key = 10, .text = "keyed original\n", .message_key = @splat('K') }}, true, true);
    try std.testing.expect(!self.submission.facts().queueView(null, true).held);
    try std.testing.expect(self.submission.facts().view != null);
    const shown = try fixture.held.shown();
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, shown, "keyed original"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, shown, "Not confirmed · ctrl+r retries original"));
    self.screen.feed.trim(self.screen.feed.count, 0);
    self.screen.feed.at_end = true;
    const evicted = try fixture.held.shown();
    try std.testing.expect(std.mem.indexOf(u8, evicted, "keyed original") == null);
    try std.testing.expectEqualStrings("keyed original", try self.input.message(original));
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
    _ = try held.shown();
    held.screen.height = 500;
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
            // "fresh start" shows once as the message and once inside the answer, and the message comes first.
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
    try std.testing.expectEqual(@as(u32, 0), held.screen.anchor.visible(held.screen.feed.layoutEntries(held.screen.textLayout()), held.screen.height).pad);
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
        .{ .up = "\x1b[1;2A", .back = "\x1b[1;5F" },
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
    try std.testing.expectEqual(@as(usize, 2), held.self.unseen.rows());
    const after = try held.shown();
    try std.testing.expectEqual(feed_height, held.screen.height);
    try std.testing.expectEqualStrings(firstRows(before, feed_height), firstRows(after, feed_height));
    try std.testing.expect(std.mem.indexOf(u8, after, "↓ 2 new") != null);
    try std.testing.expect(std.mem.indexOf(u8, firstRows(after, feed_height), "new settled row") == null);
    try std.testing.expectEqualStrings("", held.self.input.composition().bytes);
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
    try std.testing.expect(held.self.reading.opening.owing());
    try std.testing.expectEqualDeep(anchor, held.screen.anchor.anchor);
    try std.testing.expectEqual(feed_reads.Read.opening, FeedPolicy.nextRead(held.self.feedState(), .allow_margin).?);
    const opening = try held.shown();
    try std.testing.expectEqualStrings(firstRows(old, held.screen.height), firstRows(opening, held.screen.height));
    try fixture.longPage(.opening, 300);
    try std.testing.expect(held.screen.anchor.following());
    try std.testing.expect(std.mem.indexOf(u8, try held.shown(), "entry 315 line 7") != null);
}

test "SessionFrontend feed reload restores keyed Ctrl-O target and replaces a provisional suffix once" {
    const fixture = try FeedFixture.create();
    defer fixture.destroy();
    const held = fixture.held;
    const target: View.Collapsed = .{ .position = 40, .ordinal = 0, .content = .{ .text = .{ .length = 2000, .digest = @splat(7) } }, .row = false };
    const summary = "preview\n" ++ View.Mark.summary ++ "┄ 9 more lines" ++ View.Mark.reset ++ "\n";
    try fixture.page(.opening, &.{ .{ .key = 40, .text = summary, .target = target }, .{ .key = 50, .text = "settled\n" } }, true, true);
    _ = try held.draw();
    _ = try held.self.expand();
    try std.testing.expectEqualDeep(target, held.self.asks.queued.ready.target.message);
    held.screen.feed.tools.setOpen(.{ .position = 40 }, true);
    held.screen.feed.trim(1, 0);
    held.screen.anchor.anchor = .{ .at = .{ .key = .{ .position = 50 } } };
    try fixture.page(.fill_above, &.{.{ .key = 40, .text = summary, .target = target }}, true, false);
    held.screen.anchor.follow();
    _ = try held.draw();
    _ = try held.self.expand();
    try std.testing.expectEqualDeep(target, held.self.asks.queued.ready.target.message);
    try std.testing.expect(held.screen.feed.tools.isOpen(.{ .position = 40 }));
    try fixture.page(.scan, &.{ .{ .key = 60, .text = "provisional\n", .provisional = true }, .{ .key = 61, .text = "between\n" } }, false, true);
    try fixture.page(.scan, &.{ .{ .key = 61, .text = "between\n" }, .{ .key = 62, .text = "applied\n" } }, false, true);
    try std.testing.expect(held.screen.feed.firstProvisional() == null);
    try std.testing.expectEqual(@as(usize, 4), held.screen.feed.count);
    try std.testing.expect(std.mem.indexOf(u8, held.screen.feed.document.text(), "provisional") == null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, held.screen.feed.document.text(), "applied"));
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

fn backwardReplayHandoff() !void {
    for ([_][]const u8{ "", "queued\n" }) |pending| {
        const fixture = try FeedFixture.create();
        defer fixture.destroy();
        const held = fixture.held;
        try fixture.page(.opening, &.{ .{ .key = 100, .text = "older answer\n" }, .{ .key = 110, .text = "settled turn\n" } }, false, true);
        const scan = held.self.pace.cycle;
        try fixture.page(.fill_above, &.{.{ .key = 90, .text = pending, .provisional = true }}, true, false);
        try std.testing.expectEqualDeep(scan, held.self.pace.cycle);
        const replay: feed_window.Key = .{ .position = 90 };
        try std.testing.expectEqualDeep(@as(?feed_window.Key, replay), held.screen.feed.firstProvisional());
        const planned = FeedPolicy.request(.scan, held.self.feedState()).?;
        try std.testing.expectEqualDeep(@as(?feed_window.Key, replay), planned.from);
        try std.testing.expectEqualDeep(@as(?feed_window.Key, replay), planned.replace_from);
        try fixture.page(.scan, &.{ .{ .key = 100, .text = "older answer\n" }, .{ .key = 110, .text = "settled turn\n" }, .{ .key = 120, .text = "applied\n" }, .{ .key = 130, .text = "new assistant answer\n" } }, true, true);
        try std.testing.expect(held.screen.feed.firstProvisional() == null);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, held.screen.feed.document.text(), "older answer"));
        try std.testing.expectEqual(@as(usize, 4), held.screen.feed.count);
        try std.testing.expect(held.screen.feed.at_end);
        try std.testing.expectEqual(@as(usize, 0), held.self.unseen.rows());
        try std.testing.expect(std.mem.indexOf(u8, try held.shown(), "new assistant answer") != null);
    }
}

fn provisionalEvictionReplay() !void {
    const fixture = try FeedFixture.create();
    defer fixture.destroy();
    const held = fixture.held;
    try fixture.page(.opening, &.{ .{ .key = 100, .text = "older answer\n" }, .{ .key = 110, .text = "settled turn\n" } }, false, true);
    try fixture.page(.fill_above, &.{.{ .key = 90, .text = "", .provisional = true }}, true, false);
    const high = held.screen.feed.high;
    held.screen.feed.trim(1, 0);
    try std.testing.expect(held.screen.feed.firstProvisional() == null);
    try std.testing.expectEqualDeep(high, held.screen.feed.high);
    const planned = FeedPolicy.request(.scan, held.self.feedState()).?;
    try std.testing.expect(planned.replace_from == null);
    try std.testing.expectEqualDeep(high, planned.from);
    try fixture.page(.scan, &.{.{ .key = 120, .text = "answer after eviction\n" }}, false, true);
    try std.testing.expectEqual(@as(usize, 3), held.screen.feed.count);
    try std.testing.expect(held.screen.feed.at_end);
    try std.testing.expect(std.mem.indexOf(u8, try held.shown(), "answer after eviction") != null);
}

test "SUI-160 SessionFrontend selection holds edge fills from press through drag until release" {
    for (std.enums.values(feed_window.Feed.Side)) |edge| {
        const fixture = try FeedFixture.create();
        defer fixture.destroy();
        const held = fixture.held;
        var words: [2048]u8 = undefined;
        var out = std.Io.Writer.fixed(&words);
        for (0..60) |line| try out.print("selection line {d:0>2}\n", .{line});
        try fixture.page(.opening, &.{.{ .key = 100, .text = out.buffered() }}, edge == .below, edge == .above);
        _ = try held.draw();
        if (edge == .above) {
            try held.self.scroll(false, 1000);
            _ = try held.draw();
        }
        held.self.pace.next_ns = std.math.maxInt(i96);
        const need: feed_window.Feed.Need = if (edge == .above) .{ .viewport = edge } else .{ .margin = edge };
        try std.testing.expectEqualDeep(need, held.self.feedState().need);
        const fill: feed_reads.Read = if (edge == .above) .fill_above else .fill_below;
        try std.testing.expectEqual(fill, FeedPolicy.nextRead(held.self.feedState(), .allow_margin).?);
        var ctx = held.context();
        for ([_]vaxis.Mouse{
            .{ .col = 0, .row = 1, .button = .left, .mods = .{}, .type = .press },
            .{ .col = 4, .row = 2, .button = .left, .mods = .{}, .type = .drag },
            .{ .col = 4, .row = 2, .button = .left, .mods = .{}, .type = .release },
        }) |mouse| {
            try held.self.app_content.widget().handleEvent(&ctx, .{ .mouse = mouse });
            try std.testing.expectEqual(mouse.type == .drag, held.self.app_content.dragging());
            try std.testing.expectEqual(mouse.type != .release, held.self.app_content.selectionHeld());
            try std.testing.expectEqual(if (mouse.type == .release) @as(?feed_reads.Read, fill) else null, FeedPolicy.nextRead(held.self.feedState(), .allow_margin));
            held.self.pace.next_ns = 0;
            try std.testing.expectEqual(feed_reads.Read.scan, FeedPolicy.nextRead(held.self.feedState(), .allow_margin).?);
            held.self.pace.next_ns = std.math.maxInt(i96);
            held.self.live.work.first_action = 17;
            try std.testing.expectEqual(feed_reads.Read.permission, FeedPolicy.nextRead(held.self.feedState(), .allow_margin).?);
            held.self.live.work.first_action = null;
        }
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
    self.pace.next_ns = std.math.maxInt(i96);
    try std.testing.expectEqual(@as(?feed_reads.Read, .fill_above), FeedPolicy.nextRead(self.feedState(), .defer_margin));
    self.reader.on_complete = .{ .context = &wake, .notify = Wake.notify };
    var ctx = held.context();
    try held.deliver(&ctx, .tick);

    // Hold layout and further ticks until both older pages have been requested and joined.
    const page_items = @import("activity_read.zig").ActivityPage.items;
    for ([_]u64{ 99, 99 - page_items }, [_][]const u8{ "Earlier answer", "Oldest answer" }) |position, text| {
        const more = position == 99;
        var facts: protocol.ActivityFacts = .{ .end = 115, .direction = .backward, .more = more, .count = if (more) page_items else 1, .work = .{ .revision = 1 } };
        facts.work.work.state = .{ .idle = .{ .since = 1 } };
        try facts.work.workspace.set("/");
        facts.items[0] = .{ .position = position, .at = 1, .value = .{ .assistant = .{ .content = .{ .value = .{ .text = .{ .length = text.len, .digest = protocol.contentDigest(text) } } }, .final = true } } };
        // More requires a full wire page. Label changes advance the cursor without adding rows.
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
        // A duplicate wake while the next page is outstanding or after the final join is idle.
        ctx.redraw = false;
        try self.readerWake(&ctx);
        try std.testing.expect(!ctx.redraw);
    }
    try std.testing.expect(held.screen.feed.at_start);
    try std.testing.expect(self.reader.thread == null);
}

test "SessionFrontend capped answer Ctrl-O opens the whole authenticated source" {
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
    const scratch = try held.tmp.dir.createFile(io, "message-source", .{ .read = true });
    defer scratch.close(io);
    const inspection = try held.tmp.dir.createFile(io, "inspection", .{ .read = true });
    defer inspection.close(io);
    self.files = .{ .scratch = scratch, .action = inspection, .inspection = inspection, .details = inspection, .actions = .{ inspection, inspection }, .parts = inspection };
    self.store = root;
    self.session = "k7m2qx";
    self.line.read = .{ .revision = 1, .end = 1 };
    self.reading.opening.owed = true;
    defer {
        self.reader.cancel();
        self.reader.join() catch |err| switch (err) {
            error.Cancelled => {},
            else => @panic(@errorName(err)),
        };
    }
    const source = try std.testing.allocator.alloc(u8, feed_window.row_capacity + 500);
    defer std.testing.allocator.free(source);
    @memset(source, 'x');
    @memcpy(source[source.len - 12 ..], "WHOLE answer");
    var hash = protocol.contentHasher();
    hash.update(source);
    const reference: content_value.Reference = .{ .length = source.len, .digest = hash.finalResult() };
    var facts: protocol.ActivityFacts = .{ .end = 1, .aggregates = .{ .as_of = 1 }, .direction = .backward, .work = .{ .revision = 1, .work = .{ .state = .{ .idle = .{ .since = 1 } } } } };
    try facts.work.workspace.set("/");
    facts.items[0] = .{ .position = 1, .ordinal = 0, .at = 1, .value = .{ .assistant = .{ .content = .{ .value = .{ .text = reference } }, .final = true } } };
    facts.count = 1;
    var page_buffer: [4096]u8 = undefined;
    var page = std.Io.Writer.fixed(&page_buffer);
    try activity_reply.writePage(&page, &facts);
    var extra_buffer: [128]u8 = undefined;
    const extra = try std.fmt.bufPrint(&extra_buffer, "X-Rui-Content-Bytes: {d}\r\nX-Rui-Next-Offset: {d}\r\n", .{ source.len, source.len });
    _ = try self.update(.allow_margin);
    try FakeHost.respond(&listener, "/v1/activity-page", "application/json", "", page.buffered());
    try FakeHost.respond(&listener, "/v1/activity-content", "application/octet-stream", extra, source);
    try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(2)), self, FakeHost.completed);
    try self.settleReader();
    self.pace.next_ns = std.math.maxInt(i96);
    try std.testing.expect(held.screen.feed.at_start and held.screen.feed.at_end);
    try std.testing.expect(std.mem.indexOf(u8, try held.shown(), "More") != null);
    try std.testing.expect(std.mem.indexOf(u8, held.screen.feed.document.text(), "WHOLE answer") == null);
    try held.keys("\x0f");
    try held.settle();
    try std.testing.expect(self.asks.queued == .ready);
    try std.testing.expectEqualDeep(content_value.Value{ .text = reference }, self.asks.queued.ready.target.message.content);
    _ = try self.update(.allow_margin);
    try std.testing.expectEqual(ReadPhase.message, self.job.request.phase);
    try FakeHost.respond(&listener, "/v1/activity-content", "application/octet-stream", extra, source);
    try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(2)), self, FakeHost.completed);
    try self.settleReader();
    try std.testing.expectEqual(.message, held.screen.view);
    try std.testing.expect(std.mem.indexOf(u8, held.screen.staging.text(), source) != null);
}

test "SessionFrontend steps fold: a group toggle starts no read and a step toggle queues its tool read" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    const self = &held.self;
    const group: feed_window.Key = .{ .position = 20 };
    const step: feed_window.Key = .{ .position = 40 };

    self.foldOpen(.{ .group = group });
    try std.testing.expect(self.screen.feed.groupOpen(group));
    try std.testing.expect(self.asks.queued == .none);

    self.foldOpen(.{ .group = group });
    try std.testing.expect(!self.screen.feed.groupOpen(group));
    try std.testing.expect(self.asks.queued == .none);

    self.foldOpen(.{ .step = step });
    try std.testing.expect(self.asks.queued == .ready);
    const opened = self.asks.queued.ready.target.tool;
    try std.testing.expect(opened.open);
    try std.testing.expectEqual(step, opened.key);
}

test "SUI-126 SessionFrontend tool row Ctrl-O opens saved output in place, closes it, and reloads it open" {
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
    self.files = .{ .scratch = scratch, .action = inspection, .inspection = inspection, .details = inspection, .actions = .{ inspection, inspection }, .parts = inspection };
    self.store = root;
    self.session = "k7m2qx";
    self.line.read = .{ .revision = 1, .end = 2 };
    self.reading.opening.owed = true;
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
    const tool: protocol.ActivityItem = .{ .position = 1, .ordinal = 1, .at = 1, .value = .{ .tool_result = .{ .content = .{ .value = .{ .text = .{ .length = saved.len, .digest = protocol.contentDigest(saved) } } }, .presentation = .{ .line = description, .code = .failed, .sign = .failed, .publication_position = 1 } } } };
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
        fn open(frontend: *Self, server: *std.Io.net.Server, page: []const u8, tool_extra: ?[]const u8, text_extra: []const u8) !void {
            _ = try frontend.update(.allow_margin);
            try FakeHost.respond(server, "/v1/activity-page", "application/json", "", page);
            if (tool_extra) |extra| try FakeHost.respond(server, "/v1/activity-content", "application/octet-stream", extra, saved);
            try FakeHost.respond(server, "/v1/activity-content", "application/octet-stream", text_extra, answer);
            try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(2)), frontend, FakeHost.completed);
            try frontend.settleReader();
            frontend.pace.next_ns = std.math.maxInt(i96);
        }
        fn toggle(frontend: *Self, server: *std.Io.net.Server, page: []const u8, body: ?struct { extra: []const u8, bytes: []const u8 }) !void {
            _ = try frontend.update(.allow_margin);
            try std.testing.expectEqual(ReadPhase.tool, frontend.job.request.phase);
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
    try appClick(self, &ctx, .{ .key = key, .offset = 0 });
    try std.testing.expectEqualDeep(reads.Target{ .tool = .{ .key = key, .open = true } }, self.asks.queued.ready.target);
    self.dropMessageRequest();
    try held.keys("\x0f");
    try held.settle();
    try std.testing.expectEqualDeep(reads.Target{ .tool = .{ .key = key, .open = true } }, self.asks.queued.ready.target);
    try std.testing.expect(!window.tools.isOpen(key));
    const resident = try std.testing.allocator.dupe(u8, window.text(key).bytes);
    defer std.testing.allocator.free(resident);
    var corrupt = saved.*;
    corrupt[corrupt.len - 1] ^= 1;
    try Step.toggle(self, &listener, row.buffered(), .{ .extra = saved_extra, .bytes = &corrupt });
    try std.testing.expect(!window.tools.isOpen(key));
    try std.testing.expectEqualStrings(resident, window.text(key).bytes);
    try held.keys("\x0f");
    try held.settle();
    try Step.toggle(self, &listener, row.buffered(), .{ .extra = saved_extra, .bytes = saved });
    try std.testing.expect(window.tools.isOpen(key));
    try std.testing.expect(window.document.toolIsOpen(window.entries[window.indexOf(key).?].offset));
    const opened = try std.testing.allocator.dupe(u8, try held.shown());
    defer std.testing.allocator.free(opened);
    try std.testing.expect(std.mem.indexOf(u8, opened, "    Bash failed. Exit code: 7.") != null);
    try std.testing.expect(std.mem.indexOf(u8, opened, "    README.md") != null);
    try std.testing.expect(std.mem.indexOf(u8, opened, "    bad \\x1b[2J") != null);
    try std.testing.expect(std.mem.indexOf(u8, opened, "    README.md").? < std.mem.indexOf(u8, opened, answer).?);
    try std.testing.expect(held.screen.anchor.following());
    window.trim(window.count, 0);
    self.reading.opening.owed = true;
    try Step.open(self, &listener, opening.buffered(), saved_extra, answer_extra);
    try std.testing.expectEqualStrings(opened, try held.shown());
    try held.keys("\x0f");
    try held.settle();
    try std.testing.expectEqualDeep(reads.Target{ .tool = .{ .key = key, .open = false } }, self.asks.queued.ready.target);
    try Step.toggle(self, &listener, row.buffered(), null);
    try std.testing.expect(!window.tools.isOpen(key));
    try std.testing.expectEqualStrings(closed, try held.shown());
    try held.keys("\x0f");
    try held.settle();
    _ = try self.update(.allow_margin);
    try self.beginMessage(.{ .message = self.input.submitText("sent while the row was read") });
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
    var position: u64 = 100;
    while (!window.tools.openFull()) : (position += 1) window.tools.setOpen(.{ .position = position }, true);
    try held.keys("\x0f");
    try held.settle();
    try std.testing.expect(self.asks.queued == .none);
    try std.testing.expect(!window.tools.isOpen(key));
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

test "SessionFrontend End encodings return to end only when the editor delegates them" {
    const cases = [_]struct { bytes: []const u8, ctrl: bool = false }{
        .{ .bytes = "\x1b[F" },                  .{ .bytes = "\x1bOF" },                  .{ .bytes = "\x1b[4~" },
        .{ .bytes = "\x1b[1;5F", .ctrl = true }, .{ .bytes = "\x1b[4;5~", .ctrl = true },
    };
    for (cases) |encoded| {
        for ([_][]const u8{ "", "single line", "first line\nsecond line" }) |draft| {
            const fixture = try FeedFixture.create();
            defer fixture.destroy();
            const held = fixture.held;
            try fixture.longPage(.opening, 100);
            _ = try held.draw();
            try held.self.scroll(false, 9);
            try std.testing.expect(!held.screen.anchor.following());
            if (draft.len != 0) {
                try held.keys("\x1b[200~");
                try held.keys(draft);
                try held.keys("\x1b[201~\x1b[H");
            }
            const before = held.self.input.composition();
            const anchor = held.screen.anchor.anchor;
            try held.keys(encoded.bytes);
            try std.testing.expectEqualStrings(draft, held.self.input.composition().bytes);
            if (!encoded.ctrl and draft.len != 0) {
                try std.testing.expectEqual(draft.len, held.self.input.composition().cursor);
                try std.testing.expectEqualDeep(anchor, held.screen.anchor.anchor);
            } else {
                try std.testing.expect(held.screen.anchor.following());
                try std.testing.expectEqual(before.cursor, held.self.input.composition().cursor);
                try held.keys(encoded.bytes);
            }
            try std.testing.expect(held.self.presence == .here);
            try std.testing.expect(held.self.pending.command() == null);
            try std.testing.expect(held.self.submission.facts().view == null);
        }
    }
}

test "SessionFrontend Esc from browsed feed returns to end, Esc there asks before clearing, and Left at the draft's start leaves keeping it" {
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
            try std.testing.expectEqual(@as(?Outcome, .returned), held.left);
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
    for ([_]u16{ 28, 140 }) |width| for ([_]bool{ false, true }) |click| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        held.size = .{ .width = width, .height = 30 };
        const self = &held.self;
        try held.screen.feed.append(&.{.{ .key = .{ .position = 3 }, .ended_turn = 7, .text = .{ .bytes = "× The model's reply didn't come through\n" } }});
        self.live.work.turn = 7;
        self.live.work.actions.retry_offer = 91;
        try held.keys("draft éZ\x1b[D");
        const before = self.input.snapshot();
        _ = try held.draw();
        // A read can finish between the displayed frame and its input event.
        self.live.work.actions.retry_offer = 92;
        if (click) {
            const at = try self.retryCellForTest();
            var ctx = held.context();
            for ([_]vaxis.Mouse.Type{ .press, .release }) |event| {
                try self.app_content.widget().handleEvent(&ctx, .{ .mouse = .{ .row = at.row, .col = at.col, .button = .left, .mods = .{}, .type = event } });
            }
        } else try held.keys("\x12");
        try std.testing.expectEqualDeep(Submission.Intent{ .session_retry = 91 }, self.submission.core.intent orelse return error.MissingRetry);
        try std.testing.expectEqualDeep(before, self.input.snapshot());
        try std.testing.expect(self.submission.facts().message_key == null);
    };
}

test "Ctrl-R after the retry hint leaves the Session or root frame only recovers an original" {
    const Cover = enum { message, settings, sign_in, overview, held_frame };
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
        self.live.work.turn = 7;
        self.live.work.actions.retry_offer = 91;
        try held.keys("keep this draft");
        const feed = try held.shownThroughRoot();
        if (std.mem.indexOf(u8, feed, "ctrl+r retries") == null) return error.RetryHintMissing;

        var ctx = held.context();
        switch (cover) {
            .message => {
                const file = try held.tmp.dir.createFile(std.testing.io, "message", .{ .read = true });
                defer file.close(std.testing.io);
                try file.writeStreamingAll(std.testing.io, "Expanded message\n");
                try held.screen.showMessage(std.testing.io, file);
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
        if (cover == .message and std.mem.indexOf(u8, shown, "Expanded message") == null) return error.ExpandedMessageMissing;
        try std.testing.expect(std.mem.indexOf(u8, shown, "ctrl+r retries") == null);
        // Input may return to the Session before a fresh feed has drawn.
        switch (cover) {
            .message => {},
            .settings => try held.root.showMain(&ctx),
            .sign_in => try held.root.closeSignIn(&ctx),
            .overview => try held.root.focusChat(&ctx),
            .held_frame => held.root.presentation_hold = null,
        }
        try held.keys("\x12");
        try std.testing.expectEqual(@as(?Submission.Intent, null), self.submission.core.intent);
        try std.testing.expectEqualStrings("keep this draft", self.input.composition().bytes);
        if (cover == .message) try held.screen.leaveMessage();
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
    try std.testing.expectEqual(@as(i96, 0), self.pace.next_ns);
    try std.testing.expect(self.submission.facts().view == null);
    try std.testing.expect(self.sendFacts().allowed());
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

fn paginatedReplayCount() !void {
    const Host = struct {
        fn respond(listener: *std.Io.net.Server, bytes: []const u8) !void {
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
            try std.testing.expectStringStartsWith(request[0..used], "POST /v1/activity-page HTTP/1.1\r\n");
            var header: [256]u8 = undefined;
            var writer = peer.writer(io, &.{});
            try writer.interface.writeAll(try std.fmt.bufPrint(&header, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\nX-Rui-Wire-Version: " ++ protocol.wire_version ++ "\r\n\r\n", .{bytes.len}));
            try writer.interface.writeAll(bytes);
        }
        fn page(frontend: *Self, listener: *std.Io.net.Server, read: feed_reads.Read, first: u64, last: u64, end: u64) !void {
            const content: content_value.Value = .{ .text = .{ .length = 0, .digest = protocol.contentDigest("") } };
            var facts: protocol.ActivityFacts = .{ .end = end, .direction = if (read == .opening or read == .fill_above) .backward else .forward, .count = @intCast(last - first + 1), .work = .{ .revision = 1, .work = .{ .state = .{ .working = .{ .since = 1 } }, .turn = 1, .operation = 1 } } };
            facts.more = if (facts.direction == .backward) first != 1 else last < end;
            try facts.work.workspace.set("/");
            var peer: protocol.NamedPeer = .{ .session = .{} };
            try peer.session.set("9f8e7d");
            for (facts.items[0..facts.count], 0..) |*item, i| {
                const position = if (facts.direction == .backward) last - i else first + i;
                item.* = .{ .position = position, .ordinal = 0, .at = 1, .value = if (position == 1) .{ .admission = .{ .admission = 1, .key = .{}, .turn = null, .state = .queued, .content = .{ .value = content }, .admitted_at = 1 } } else .{ .received = .{ .admission = position, .key = .{}, .turn = null, .state = .queued, .content = .{ .value = content }, .admitted_at = 1, .origin = .{ .peer = peer } } } };
            }
            const job = frontend.freeze(.activity);
            frontend.job.request.feed_read = read;
            job.request.feed_page = FeedPolicy.request(read, frontend.feedState());
            job.request.line_read = .{ .revision = 1, .end = end };
            job.request.queued_line = 1;
            if (job.request.feed_page.?.kinds == .all) facts.aggregates = .{ .as_of = activity_facts.Aggregates.position(end, facts.direction == .forward, facts.more, last), .queued = .{ .count = 1, .oldest_position = 1, .newest_admission = 1, .newest_position = 1, .newest_content = .{ .value = content } } };
            try frontend.launch(job, reads.scan);
            var buffer: [16384]u8 = undefined;
            var out = std.Io.Writer.fixed(&buffer);
            try activity_reply.writePage(&out, &facts);
            try respond(listener, out.buffered());
            try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(2)), frontend, struct {
                fn complete(self: *Self) bool {
                    return self.reader.completed();
                }
            }.complete);
            try frontend.settleReader();
        }
    };
    for ([_]bool{ false, true }) |growing| {
        const io = std.testing.io;
        const fixture = try FeedFixture.create();
        defer fixture.destroy();
        const held = fixture.held;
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
        self.store = root;
        self.session = "k7m2qx";
        self.reading.opening.owed = true;
        defer {
            self.reader.cancel();
            self.reader.join() catch |err| switch (err) {
                error.Cancelled => {},
                else => @panic(@errorName(err)),
            };
        }
        try Host.page(self, &listener, .opening, 33, 48, 48);
        try Host.page(self, &listener, .fill_above, 17, 32, 48);
        try Host.page(self, &listener, .fill_above, 1, 16, 48);
        _ = try held.draw();
        try self.scroll(false, 12);
        try std.testing.expect(!held.screen.anchor.following());
        var watermark: u64 = 48;
        const ends: [2]u64 = if (growing) .{ 52, 54 } else .{ 48, 48 };
        var expected_new: usize = 0;
        for (ends) |frozen_end| {
            var first: u64 = 1;
            while (first <= frozen_end) : (first += 16) {
                const last = @min(first + 15, frozen_end);
                try Host.page(self, &listener, .scan, first, last, frozen_end);
                try std.testing.expectEqualDeep(@as(?feed_window.Key, .{ .position = watermark, .ordinal = std.math.maxInt(u64) }), self.job.request.feed_page.?.novelty_after);
                expected_new += @intCast(last - @min(last, @max(first - 1, watermark)));
                try std.testing.expectEqual(expected_new, self.unseen.rows());
                if (last < frozen_end) {
                    try std.testing.expectEqual(frozen_end, self.pace.cycle.catchup.?.end);
                } else try std.testing.expect(self.pace.cycle.catchup == null);
            }
            watermark = frozen_end;
        }
        try std.testing.expectEqual(@as(usize, if (growing) 6 else 0), self.unseen.rows());
    }
}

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
    self.files = .{ .scratch = scratch, .inspection = inspection, .action = inspection, .details = inspection, .actions = .{ inspection, inspection }, .parts = inspection };
    self.store = root;
    self.session = "k7m2qx";
    self.line.read = .{ .revision = 1, .end = 2 };
    self.reading.opening.owed = true;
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
    self.pace.next_ns = std.math.maxInt(i96);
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
        // The feed's one blank row under the answer follows it, so the answer sits one row above the bottom-anchored end.
        try std.testing.expectEqual(@as(?usize, held.screen.height - 2), answer_line);
        // The open composer box is drawn below the answer: its top rule closes at ╮ and its footer row at ╯.
        try std.testing.expect(std.mem.indexOf(u8, frame, "─╮") != null);
        try std.testing.expect(std.mem.indexOf(u8, frame, "─╯") != null);
    }
}

test "SessionFrontend summary bounds keep Ctrl-O and clicks exact across sixteen and five hundred twelve targets" {
    const Domain = struct {
        const line_length = "┄ item 00\n".len;
        fn target(key: u64, index: usize) View.Collapsed {
            return .{ .position = key * 1000 + index, .ordinal = index, .content = .{ .text = .{ .length = 100 + index, .digest = @splat(@intCast(index)) } }, .row = index % 2 != 0 };
        }
        fn page(fixture: FeedFixture, key: u64, aggregate: bool) !void {
            const frontend = &fixture.held.self;
            errdefer std.debug.print("boundary page {d} failed; rows {d}, targets {d}\n", .{ key, frontend.screen.feed.count, frontend.screen.feed.target_count });
            const read: feed_reads.Read = if (key == 1) .opening else .scan;
            if (read == .opening) frontend.reading.opening.on(.created);
            const job = frontend.freeze(.activity);
            frontend.job.request.feed_read = read;
            job.request.feed_page = FeedPolicy.request(read, frontend.feedState());
            var bytes: [2048]u8 = undefined;
            var out = std.Io.Writer.fixed(&bytes);
            for (0..16) |index| try out.print(View.Mark.summary ++ "┄ item {d:0>2}" ++ View.Mark.reset ++ "\n", .{index});
            if (aggregate) try out.writeAll(View.Mark.summary ++ "┄ 9 more summaries" ++ View.Mark.reset ++ "\n");
            try fixture.file.writePositionalAll(std.testing.io, out.buffered(), 0);
            job.result.row_count = 1;
            job.result.rows[0] = .{ .key = .{ .position = key }, .offset = 0, .length = out.end, .tight = false, .provisional = false, .collapsed_count = 16 };
            for (job.result.rows[0].collapsed_targets[0..16], 0..) |*item, index| item.* = target(key, index);
            job.result.at_start = read == .opening;
            job.result.at_end = true;
            job.result.low = .{ .position = key };
            job.result.high = .{ .position = key, .ordinal = std.math.maxInt(u64) };
            job.result.cursor = .{ .position = key };
            job.result.new_rows = 1;
            try frontend.launch(job, struct {
                fn complete(_: *anyopaque, _: *Task) !void {}
            }.complete);
            try frontend.settleReader();
        }
        fn ctrlO(held: *HeldFrontend, expected: ?View.Collapsed) !void {
            held.self.dropMessageRequest();
            _ = try held.draw();
            try held.keys("\x0f");
            try held.settle();
            errdefer std.debug.print("boundary Ctrl-O expected {any}, got {s}\n{s}\n", .{ expected, @tagName(held.self.asks.queued), held.shown() catch "frame unavailable" });
            if (expected) |value| {
                try std.testing.expect(held.self.asks.queued == .ready);
                try std.testing.expectEqualDeep(value, held.self.asks.queued.ready.target.message);
            } else try std.testing.expect(held.self.asks.queued == .none);
            held.self.dropMessageRequest();
        }
        fn click(held: *HeldFrontend, key: u64, index: usize, expected: ?View.Collapsed) !void {
            held.self.dropMessageRequest();
            var ctx = held.context();
            try appClick(&held.self, &ctx, .{ .key = .{ .position = key }, .offset = index * line_length });
            errdefer std.debug.print("boundary click key {d} summary {d}, expected {any}, got {s}\n", .{ key, index, expected, @tagName(held.self.asks.queued) });
            if (expected) |value| {
                try std.testing.expect(held.self.asks.queued == .ready);
                try std.testing.expectEqualDeep(value, held.self.asks.queued.ready.target.message);
            } else try std.testing.expect(held.self.asks.queued == .none);
            held.self.dropMessageRequest();
        }
    };
    const fixture = try FeedFixture.create();
    defer fixture.destroy();
    const held = fixture.held;
    for (1..33) |key| try Domain.page(fixture, key, false);
    try std.testing.expectEqual(@as(usize, 32), held.screen.feed.count);
    try std.testing.expectEqual(@as(usize, 512), held.screen.feed.target_count);
    try Domain.ctrlO(held, Domain.target(32, 15));
    try Domain.click(held, 32, 0, Domain.target(32, 0));
    try Domain.click(held, 32, 15, Domain.target(32, 15));
    try Domain.page(fixture, 33, false);
    try std.testing.expect(held.screen.feed.count < 33);
    try std.testing.expect(held.screen.feed.target_count <= 512);
    try std.testing.expect(held.screen.feed.indexOf(.{ .position = 33 }) != null);
    try std.testing.expect(held.screen.feed.messageAt(.{ .key = .{ .position = 1 }, .offset = 0 }) == null);
    try Domain.click(held, 1, 0, null);
    try Domain.ctrlO(held, Domain.target(33, 15));
    try Domain.click(held, 33, 0, Domain.target(33, 0));
    try Domain.click(held, 33, 15, Domain.target(33, 15));
    try Domain.page(fixture, 34, true);
    try Domain.ctrlO(held, null);
    try Domain.click(held, 34, 16, null);
    try Domain.click(held, 34, 0, Domain.target(34, 0));
    try Domain.click(held, 34, 15, Domain.target(34, 15));
    try std.testing.expect(held.screen.anchor.following());
}

test "chat info captures keys before a waiting permission card without deciding it" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    try captureInfo(held, "Fix retry deadline");
    held.self.app_consent.apply(.{ .adopt = 10 });
    held.self.app_input.permission = &held.self.app_card;
    held.self.live.work.first_action = 10;
    const choice = held.self.app_consent.highlight;
    try held.clickStatus();
    try held.keys("\x1b[B\r");
    try held.keys("\x1b");
    try held.keys("\x1b");
    try std.testing.expect(!held.self.panel.open);
    try std.testing.expectEqual(choice, held.self.app_consent.highlight);
    try std.testing.expectEqual(@as(?u64, 10), held.self.app_consent.request);
    try std.testing.expect(held.self.submission.core.intent == null);
    try std.testing.expect(held.left == null);
}

test "chat info Archive delegates once and settles only its exact Session answer" {
    for (0..3) |ending| {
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
            0 => .{ .requested = .pending },
            1 => .{ .failed = "refused" },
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
    for ([_]bool{ false, true }) |full| for (std.enums.values(Existing)) |existing| {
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
        const result: overview_view.ArchiveResult = .{ .request = .{ .reference = "k7m2qx".* }, .outcome = .{ .requested = .completed } };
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
    };
}

test "chat info archive owner errors propagate instead of becoming ordinary admission refusals" {
    const Failed = struct {
        fn step(_: *anyopaque, _: protocol.session_work.Kind, _: overview_view.ConversationInput) !overview_view.IntentAdmission {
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
    const Host = struct {
        stopped: bool,
        reads: usize = 0,
        fn held(raw: *anyopaque) bool {
            return @as(*@This(), @ptrCast(@alignCast(raw))).stopped;
        }
        fn lost(raw: *anyopaque) void {
            @as(*@This(), @ptrCast(@alignCast(raw))).reads += 1;
        }
        fn start(_: *anyopaque, _: *vxfw.EventContext) !bool {
            return error.UnexpectedHostStart;
        }
        fn notice(_: *anyopaque) ?vxfw.Widget {
            return null;
        }
    };
    for ([_]bool{ false, true }) |stopped| for ([_]bool{ false, true }) |opening| for ([_]bool{ false, true }) |accepted| {
        if (!stopped and !opening) continue;
        const held = try HeldFrontend.create();
        defer held.destroy();
        var host: Host = .{ .stopped = stopped };
        held.self.app_hooks.host = .{ .context = &host, .held = Host.held, .lost = Host.lost, .startable = TestHost.never, .start = Host.start, .notice = Host.notice };
        defer held.self.app_hooks.host = null;
        held.self.reading.opening.owed = opening;
        defer held.self.reading.opening.on(.{ .landed = .opening });
        if (accepted) held.self.submission.holdAccepted(held.self.input.submitText("accepted earlier"), @splat('K'), .{});
        defer if (accepted) {
            _ = held.self.submission.send(.dispose) catch unreachable;
        };
        try held.keys("sent right after a restart\r");
        try std.testing.expect(held.self.submission.core.intent == null);
        if (!accepted) try std.testing.expect(!held.self.input.lent());
        try std.testing.expectEqualStrings("sent right after a restart", held.self.input.composition().bytes);
        try say_text.expect(if (stopped) session_notice.host_not_ready else session_notice.opening_not_ready, held.self.notice.current(held.self.nowMs()).?);
        try std.testing.expectEqual(@as(usize, @intFromBool(stopped)), host.reads);
    };
}

test "chat info Configure and Copy admission either owns work or refuses before publishing pending" {
    const Hold = enum { none, host, upgrade_running, upgrade_blocked, upgrade_reobserving, opening, queued_command, running_command, typed_edit, message, decision };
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
    const edits: []const ChatInfo.Edit = &.{ .{ .effort = .low }, .{ .permission = .ask }, .{ .tools = .{ .allowed = try .of(&.{ "bash", "none" }), .loaded = try .of(&.{"none"}) } }, .{ .model = "gpt-6-luna" }, .{ .label = "Renamed" } };
    for (std.enums.values(Hold)) |hold| for (0..edits.len + 1) |effect| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        try captureInfo(held, "Fix retry deadline");
        switch (hold) {
            .none => {},
            .host => self.app_hooks.host = .{ .context = held, .held = Host.held, .lost = Host.lost, .startable = TestHost.always, .start = Host.start, .notice = Host.notice },
            .upgrade_running => held.upgrade = .{ .run = .checking },
            .upgrade_blocked => held.upgrade = .{ .after = .blocked },
            .upgrade_reobserving => held.upgrade = .{ .after = .reobserving },
            .opening => self.reading.opening.owed = true,
            .queued_command => self.pending.queueCommand("/requests"),
            .running_command => self.inspection.busy = true,
            .typed_edit => {
                try self.pending.queueEdit(.{ .permission = .bypass });
                self.panel.save = .configure;
            },
            .message => self.submission.core.intent = .{ .message = self.input.submitText("original") },
            .decision => self.submission.core.intent = .{ .decision = .{ .action = 10, .choice = .allow_once } },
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
            try std.testing.expectEqual(overview_view.IntentAdmission.refused, try backend.archive(backend.context));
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
    self.panel.save = .configure;
    try self.finishConfigure(.{ .outcome = .{ .unconfirmed = .{ .key = key, .store = try .from("/store-a") } } });
    try std.testing.expectEqualStrings("Updating…", self.footerFacts().?.model);
    try std.testing.expect(info_save.awaitingCurrent(self.panel.saveEffect()) and self.panel.status.owed);
    try std.testing.expectEqual(ChatInfo.SaveState.unconfirmed, self.infoProps(self.nowMs()).save);
    self.job.result.status = true;
    self.job.request.open_status = true;
    self.job.env.status_taken = &self.panel.status.pages[1];
    try self.line.model.set("gpt-5.5");
    self.line.effort = .medium;
    try self.applyStatus();
    try std.testing.expectEqualStrings("gpt-5.5", self.footerFacts().?.model);
    try std.testing.expectEqual(model_capability.ReasoningEffort.medium, self.footerFacts().?.effort.?);
    try std.testing.expectEqual(info_save.Effect.unconfirmed, self.panel.saveEffect());
    try std.testing.expectEqualStrings("next draft", self.input.composition().bytes);
    const backend = self.infoBackend();
    try backend.configure(backend.context, .{ .effort = .high });
    try std.testing.expectEqual(ChatInfo.Edit{ .effort = .high }, self.pending.edit().?);
    try std.testing.expectEqualStrings("next draft", self.input.composition().bytes);
}

test "SUI-136 an unconfirmed panel save keeps the latest Configure until its receipt" {
    const Latest = struct {
        fn read(_: *anyopaque) ?@import("configure_outcome.zig").Original {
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
    const original = Latest.read(undefined).?;
    try std.testing.expectEqual(original.key, self.app_info.rows.unconfirmed[0].?.key);
    try std.testing.expect(self.app_info.standaloneUnconfirmed());
    self.app_info.clearUnconfirmed(.{ .original = original, .accepted = true });
    try std.testing.expect(self.app_info.rows.unconfirmed[0] == null and self.app_info.rows.notes[0] == null);
}

test "SUI-136 a configuring slash line never overwrites a save that awaits Current" {
    for ([_]info_save.Effect{ .refreshing, .refreshing_unconfirmed, .copy, .archive }) |effect| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        self.panel.save = effect;
        try held.keys("/effort high");
        try self.runLine();
        try std.testing.expectEqual(effect, self.panel.saveEffect());
        try std.testing.expect(self.pending.command() == null);
        try say_text.expect("! Busy; try again shortly.", self.notice.pending().?);
    }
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
        held.self.inspection.update(.{ .chose = .command });
        held.self.panel.save = .configure;
        Configure.accepted = accepted;
        const job = held.self.freeze(.inspection);
        try job.request.setInfoEdit(.{ .permission = .ask });
        try held.self.launch(job, reads.runInfoConfigure);
        held.self.inspection.update(.launched);
        try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(2)), &held.self, struct {
            fn done(self: *Self) !bool {
                return self.reader.completed();
            }
        }.done);
        try held.self.settleReader();
        try std.testing.expect(!held.self.inspection.running());
        try std.testing.expectEqual(@as(@TypeOf(held.self.panel.saveEffect()), if (accepted) .refreshing else .failed), held.self.panel.saveEffect());
        try std.testing.expectEqual(@as(usize, 0), held.self.job.request.command_text_length);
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
        .{ .edit = ChatInfo.Edit{ .effort = null }, .default_effort = @as(EffortEdit, .keep) },
        .{ .slash = "/effort high", .default_effort = EffortEdit{ .set = .high } },
        .{ .slash = "/effort default", .default_effort = @as(EffortEdit, .clear) },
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
        fn step(raw: *anyopaque, work: protocol.session_work.Kind, input: overview_view.ConversationInput) !overview_view.IntentAdmission {
            const fixture: *@This() = @ptrCast(@alignCast(raw));
            const effects = try overview_view.step(&fixture.overview, .{ .conversed = .{ .reference = "k7m2qx".*, .work = work, .input = input } });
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
                .slash => |line| if (std.mem.eql(u8, line, "/effort high")) .{ .set = .high } else edit: {
                    try std.testing.expectEqualStrings("/effort default", line);
                    break :edit .clear;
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
                    try self.runLine();
                }
                try self.startQueuedCommand();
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
    for ([_][]const u8{ "\x03", "\x04", "\x1b[99;5u", "\x1b[100;5u" }) |bytes| for (0..6) |choice| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        try captureInfo(held, "Fix retry deadline");
        try held.keys("kept draft");
        if (choice >= 4) {
            var ctx = held.context();
            try held.self.footerClick(&ctx, if (choice == 4) .effort else .model);
            try std.testing.expect(held.self.app_info.standaloneOpen());
        } else try held.clickStatus();
        _ = try held.draw();
        if (choice != 0 and choice < 4) {
            held.self.app_info.panel.cursor.selected = switch (choice) {
                1 => 0,
                2 => 4,
                else => 7,
            };
            try held.keys("\r");
            try std.testing.expect(held.self.app_info.hasChoice());
        }
        try held.keys(bytes);
        try std.testing.expectEqual(@as(?Outcome, .detached), held.left);
        try std.testing.expectEqualStrings("kept draft", held.self.input.composition().bytes);
        try std.testing.expect(held.self.submission.core.intent == null);
    };
}

test "chat info retains the Session stop binding in full-page and standalone choices" {
    for ([_][]const u8{"\x18"}) |bytes| for ([_]bool{ false, true }) |standalone| {
        const held = try HeldFrontend.createWithDrafts("k7m2qx", null);
        defer held.destroy();
        var overview: ArchiveOverview = .{ .state = undefined };
        try overview.init();
        defer overview.deinit();
        held.self.lender = overview.lender();
        held.self.live.work.state = .{ .working = .{ .since = 1 } };
        held.self.live.work.actions.stop = true;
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
            return self.reader.thread == null and !self.inspectionQueued() and !self.inspection.running();
        }
    };
    for ([_]ReadPhase{ .activity, .permission, .fill, .message }) |phase| {
        errdefer std.debug.print("superseded read: {s}\n", .{@tagName(phase)});
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        try captureInfo(held, "Fix retry deadline");
        self.files.inspection = try held.tmp.dir.createFile(std.testing.io, "configure-cancel", .{ .read = true });
        defer self.files.inspection.close(std.testing.io);
        self.app_hooks.configure = Configure.run;
        Configure.calls = 0;
        try self.launch(self.freeze(phase), CancelledRead.cancelled);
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
        .{ .key = 'K', .state = .not_started, .page = null, .body = "Publication/admission may be incomplete; Ctrl-R retries this exact original." },
        .{ .key = 'K', .state = .not_started, .page = &long_page, .body = &long_page },
        .{ .key = 'K', .state = .rejected, .page = null, .body = "Submission rejected; /discard releases only this original, retaining the next draft.", .replace_failure = false },
        .{ .key = 'L', .state = .not_started, .page = null, .body = "Publication/admission may be incomplete; Ctrl-R retries this exact original.", .replace_failure = false },
        .{ .key = 'L', .state = .rejected, .page = "Changed refusal: inspect this original before discarding.", .body = "Changed refusal: inspect this original before discarding.", .last_error = error.RequestBindingMismatch, .error_line = "Last submission error: RequestBindingMismatch\n" },
        .{ .key = 'L', .state = .rejected, .page = null, .body = "Submission rejected; /discard releases only this original, retaining the next draft." },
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
            for (0..3) |opening| {
                errdefer std.debug.print("repair entry={s}, key={c}, page_bytes={d}, opening={d}\n", .{ @tagName(entry), case.key, case.body.len, opening });
                switch (entry) {
                    .owner => try self.showSubmissionFailure(),
                    .details_control => {
                        var ctx = held.context();
                        try chromeClick(.details)(self, &ctx);
                    },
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
    const Prior = enum { initial, requests_page, command_read, copy_read };
    const Original = enum { unconfirmed_message, rejected_message, unsaved_message, decision };
    const Entry = enum { owner, details_control };
    const original_key = "01234567-89ab-4cde-8012-0123456789ab";
    for (std.enums.values(Prior)) |prior| for (std.enums.values(Original)) |original| {
        for ([_]bool{ false, true }) |saved| for ([_][]const u8{ "", "kept draft" }) |draft| {
            const held = try HeldFrontend.create();
            defer held.destroy();
            const self = &held.self;
            self.files.details = try held.tmp.dir.createFile(std.testing.io, "repair-details", .{ .read = true });
            defer self.files.details.close(std.testing.io);
            const requests = try held.tmp.dir.createFile(std.testing.io, "requests", .{ .read = true });
            defer requests.close(std.testing.io);
            try requests.writePositionalAll(std.testing.io, "Local recovery handles\n", 0);
            const message = self.input.submitText("exact original");
            self.submission.core.intent = if (original == .decision)
                .{ .decision = .{ .action = 7, .choice = .deny } }
            else
                .{ .message = message };
            self.submission.core.key = original_key.*;
            self.submission.core.progress.state = switch (original) {
                .unconfirmed_message, .decision => .unconfirmed,
                .rejected_message => .rejected,
                .unsaved_message => .not_started,
            };
            self.submission.core.last_error = error.RequestBindingMismatch;
            if (saved) self.saved_requests.offer(.{ .nanoseconds = 1 }, "09:00", "22222222-89ab-4cde-8012-0123456789ab");
            self.inspection.update(.{ .chose = switch (prior) {
                .initial, .requests_page => .requests,
                .command_read => .command,
                .copy_read => .{ .copy = .answer },
            } });
            const read_kind = self.inspection.kind();
            if (draft.len != 0) try held.keys(draft);
            const cursor = self.input.composition().cursor;
            for (std.enums.values(Entry)) |entry| for ([_][]const u8{"\x1b"}) |close| {
                errdefer std.debug.print("repair close prior={s} original={s} saved={} draft={s} entry={s} key={x}\n", .{ @tagName(prior), @tagName(original), saved, draft, @tagName(entry), close[0] });
                if (prior == .requests_page) {
                    try self.screen.showFile(std.testing.io, requests, .inspection);
                    _ = try held.draw();
                    if (draft.len == 0 and (saved or original == .unconfirmed_message))
                        try std.testing.expect(self.requestList() != null);
                }
                switch (entry) {
                    .owner => try self.showSubmissionFailure(),
                    .details_control => {
                        var ctx = held.context();
                        try chromeClick(.details)(self, &ctx);
                    },
                }
                try std.testing.expectEqualDeep(read_kind, self.inspection.kind());
                try std.testing.expect(self.requestList() == null);
                _ = try held.draw();
                try std.testing.expect(self.menu.shown == null);
                try held.keys(close);
                try std.testing.expectEqual(Screen.ViewKind.feed, self.screen.view);
                try std.testing.expect(self.presence == .here and held.left == null);
                try std.testing.expectEqualStrings(draft, self.input.composition().bytes);
                try std.testing.expectEqual(cursor, self.input.composition().cursor);
                try std.testing.expectEqualStrings(original_key, &self.submission.core.key);
                try std.testing.expectEqualStrings("exact original", try self.input.message(message));
                try std.testing.expect(self.submission.core.intent != null and self.submission.core.retry == null);
                try std.testing.expect(self.pending.command() == null);
            };
        };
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
        const consent = self.screen.consent;
        try held.keys("\x1b");
        try std.testing.expectEqual(if (action) Screen.ViewKind.action else Screen.ViewKind.feed, self.screen.view);
        try std.testing.expectEqualDeep(consent, self.screen.consent);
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
    try self.launch(self.freeze(.activity), Staging.run);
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
                        // The box sits on the feed column; its rules and right side use the same glyphs and ink as the composer.
                        // The session draws alone here, so the box spans exactly the feed column the chrome placed.
                        const column = held.self.app_screen.column.?;
                        const left: u16 = column.x;
                        const right: u16 = column.x + column.width - 1;
                        // The top rule runs from the left corner to ╮ at the right; │ closes each typing row; ╯ closes the footer row.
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
                        // The open box has no fill: the ground shows on every row of the screen, the rules and typing rows included.
                        for (0..size.width) |col| {
                            for (first - 1..size.height) |row| try std.testing.expectEqual(plain.bg, rendered.readCell(@intCast(col), @intCast(row)).?.style.bg);
                        }
                        // The text starts two cells in, after the box's left "│" and one padding cell, and keeps its ink in both focus states. This fixture has no placeholder, so an empty draft leaves that cell blank.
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
            // The open box's bottom row carries the info footer on its edge, closed by ╯; its top row is the rule closed by ╮.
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
                // The panel sits inside the closed box: its blank row above the actions opens and closes with the box's │ and holds nothing between them.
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
    for ([_]struct { width: u16, height: u16 }{ .{ .width = 140, .height = 40 }, .{ .width = 46, .height = 30 } }) |size| {
        for ([_][]const u8{ "/", "/ne" }) |draft| for ([_]bool{ false, true }) |new_skills| {
            const held = try HeldFrontend.withEmptySkills();
            defer held.destroy();
            held.size = .{ .width = size.width, .height = size.height };
            held.root.size = .{ .width = size.width, .height = size.height };
            try held.frame();
            try held.keys(draft);
            try held.frame();
            try std.testing.expectEqual(.drawn, held.self.menu.shown.?.seen);
            if (new_skills) {
                _ = held.self.dropSkills();
                const ask = held.self.skills.next(draft[1..], false).?;
                try std.testing.expect(held.self.skills.end(ask, .{ .answered = .{} }, draft[1..]) == .none);
                try std.testing.expect(held.self.menu.current(held.self.menuSource()) == null);
            }
            try held.keys("\x1b");
            try std.testing.expectEqual(@as(?Outcome, null), held.left);
            try std.testing.expect(held.root.session != null);
            try std.testing.expect(held.root.input.mainFocused());
            try std.testing.expectEqualStrings("", held.self.input.composition().bytes);
            try held.frame();
            try std.testing.expect(held.self.menu.current(held.self.menuSource()) == null);
            try held.keys("\x1b");
            try std.testing.expectEqual(@as(?Outcome, .returned), held.left);
        };
    }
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
        .{ .width = 140, .height = 40, .more = "2 more" },
        .{ .width = 46, .height = 30, .more = "5 more" },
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
        .{ .draft = "/setup ", .word = "--model ", .after = "/setup --model " },
        .{ .draft = "/effort ", .word = "low", .after = "", .queued = "/effort low" },
        .{ .draft = "/ren", .word = "rename ", .after = "/rename " },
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
    held.root.input.pasting = true;
    events.consume_event = false;
    try held.root.widget().captureEvent(&events, click);
    try std.testing.expect(events.consume_event);
    try std.testing.expectEqualStrings("/ren", held.self.input.composition().bytes);
    held.root.input.pasting = false;
    held.self.app_consent.apply(.{ .adopt = 41 });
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
        _ = try held.draw();
        self.input.editor().rejected = case.reason;
        if (pointer) {
            var ctx = held.context();
            try appSelectCommand(self, &ctx, self.menu.drawnPick().?);
        } else try held.keys("\r");
        try std.testing.expectEqualStrings(if (case.clears) "" else "/eff", self.input.composition().bytes);
        try std.testing.expectEqualStrings(case.notice, try barShows(held));
        try std.testing.expect(self.pending.command() == null);
        try std.testing.expect(self.submission.core.intent == null);
    };
}

test "App Session palette clicks requests rows with an empty draft as Enter does" {
    const held = try HeldFrontend.create();
    defer held.destroy();
    const older = "01234567-89ab-4cde-8012-0123456789ab";
    const newer = "01234567-89ab-4cde-8012-0123456789ac";
    held.screen.view = .inspection;
    held.self.inspection.update(.{ .chose = .requests });
    held.self.saved_requests.offer(.{ .nanoseconds = 1 }, "09:00", older);
    held.self.saved_requests.offer(.{ .nanoseconds = 2 }, "09:05", newer);
    _ = try held.draw();
    var events = held.context();
    const widget_ = held.self.app_palette.widget();
    const index = for (held.self.menu.shown.?.list.shown(), 0..) |entry, index| {
        if (std.mem.indexOf(u8, entry.word, older) != null) break index;
    } else return error.TestExpectedRow;
    const target = held.self.app_palette.hover.targets[index - held.self.app_palette.first];
    try widget_.handleEvent(&events, .mouse_enter);
    try widget_.handleEvent(&events, .{ .mouse = .{ .col = @intCast(target.col), .row = @intCast(target.row), .button = .none, .type = .motion, .mods = .{} } });
    try std.testing.expectEqual(@as(usize, 0), held.self.menu.shown.?.highlight);
    try widget_.handleEvent(&events, .mouse_leave);
    try widget_.handleEvent(&events, .{ .mouse = .{ .col = @intCast(target.col), .row = @intCast(target.row), .button = .left, .type = .press, .mods = .{} } });
    try std.testing.expectEqualStrings("/result " ++ older, held.self.pending.command().?);
    try std.testing.expectEqualStrings("", held.self.input.composition().bytes);
}

test "App Session palette clicks replace the caret skill without sending or moving focus on hover" {
    const Fake = struct {
        fn read(_: client.ReadContext, gpa: std.mem.Allocator, _: []const u8, _: []const u8, _: []const u8) !skill_suggestions.Page {
            const entries = try gpa.alloc(skill_suggestions.Entry, 2);
            entries[0] = .{ .name = try gpa.dupe(u8, "recap"), .description = try gpa.dupe(u8, "Summarise") };
            entries[1] = .{ .name = try gpa.dupe(u8, "review"), .description = try gpa.dupe(u8, "Review a change") };
            return .{ .entries = entries, .total = 2 };
        }
        fn completed(self: *Self) bool {
            return self.skill_task.completed();
        }
    };
    const held = try HeldFrontend.create();
    defer held.destroy();
    held.self.skill_read = Fake.read;
    try held.keys("please /re");
    try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), &held.self, Fake.completed);
    try held.settle();
    try held.keys(" now\x1b[D\x1b[D\x1b[D\x1b[D");
    _ = try held.draw();
    try std.testing.expectEqualStrings("/review", held.self.menu.shown.?.list.entries[1].shown);
    const widget_ = held.self.app_palette.widget();
    var events = held.context();
    const target = held.self.app_palette.hover.targets[1 - held.self.app_palette.first];
    try widget_.handleEvent(&events, .mouse_enter);
    try widget_.handleEvent(&events, .{ .mouse = .{ .col = @intCast(target.col), .row = @intCast(target.row), .button = .none, .type = .motion, .mods = .{} } });
    _ = try held.draw();
    try std.testing.expectEqual(@as(usize, 0), held.self.menu.shown.?.highlight);
    try std.testing.expectEqualStrings("please /re now", held.self.input.composition().bytes);
    for (events.cmds.items) |command| try std.testing.expect(command != .request_focus);
    try widget_.handleEvent(&events, .mouse_leave);
    try widget_.handleEvent(&events, .{ .mouse = .{ .col = @intCast(target.col), .row = @intCast(target.row), .button = .left, .type = .press, .mods = .{} } });
    try std.testing.expectEqualStrings("please /review now", held.self.input.composition().bytes);
    try std.testing.expectEqual("please /review".len, held.self.input.composition().cursor);
    try std.testing.expectEqual(null, held.self.pending.command());
    try std.testing.expectEqual(null, held.self.submission.facts().view);
}

test "chat footer navigation opens existing standalone choices and preserves draft cursor and paste" {
    for ([_]?model_capability.ReasoningEffort{ null, .high }) |effort| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        try captureInfo(held, "Chat");
        self.line.read = .{ .revision = 1, .end = 1 };
        try self.line.model.set("gpt-5.5");
        self.line.effort = effort;
        try held.keys("kept draft\x1b[D\x1b[D");
        const cursor = self.input.composition().cursor;
        try held.frame();
        try held.keys("\t\t");
        try std.testing.expectEqual(session_chrome.FooterFocus.model, self.app_hooks.root.input().field);
        try std.testing.expectEqualStrings("kept draft", self.input.composition().bytes);
        try std.testing.expectEqual(cursor, self.input.composition().cursor);
        try held.keys("\x1b[Z\x1b[Z");
        try std.testing.expectEqual(session_chrome.FooterFocus.input, self.app_hooks.root.input().field);
        if (effort != null) {
            try held.keys("\t\t\t");
            try std.testing.expectEqual(session_chrome.FooterFocus.effort, self.app_hooks.root.input().field);
        }
        try held.keys("\x1b");
        try std.testing.expectEqual(session_chrome.FooterFocus.input, self.app_hooks.root.input().field);
        try std.testing.expect(held.left == null);
        try held.keys("\t\t\r");
        try std.testing.expect(!self.panel.open and self.app_info.standaloneOpen() and self.app_info.model_choice.state.active);
        try std.testing.expectEqualStrings("kept draft", self.input.composition().bytes);
        try held.keys("\x1b");
        try std.testing.expect(!self.app_info.standaloneOpen());
        try std.testing.expectEqual(cursor, self.input.composition().cursor);
        if (effort != null) {
            try held.frame();
            try held.keys("\t\t\t\r");
            try std.testing.expect(self.app_info.standaloneOpen() and self.app_info.panel.cursor.choice != null);
            try std.testing.expectEqual(@as(usize, 0), self.app_info.panel.cursor.choice.?.field);
            try held.keys("\x1b");
        }
        try held.keys("\t!");
        try std.testing.expectEqual(session_chrome.FooterFocus.input, self.app_hooks.root.input().field);
        try std.testing.expectEqualStrings("kept dra!ft", self.input.composition().bytes);
        try held.keys("\t\x1b[200~\t\x1b[201~");
        try std.testing.expectEqual(session_chrome.FooterFocus.input, self.app_hooks.root.input().field);
        try std.testing.expectEqualStrings("kept dra!\tft", self.input.composition().bytes);
    }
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
        try std.testing.expectEqualStrings("Updating…", self.footerFacts().?.model);
        try std.testing.expectEqual(@as(?model_capability.ReasoningEffort, null), self.footerFacts().?.effort);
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

test "chat footer facts use current Session permission and applied default or explicit effort at both widths" {
    for ([_]u16{ 140, 46 }) |width| for ([_]bool{ false, true }) |explicit| for ([_]bool{ false, true }) |ask| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        try captureInfo(held, "Chat");
        const inspected = &self.panel.status.pages[self.panel.status.shown.?];
        inspected.effort = if (explicit) .low else .high;
        inspected.effort_override = explicit;
        inspected.permission = if (ask) .bypass else .ask;
        self.line.read = .{ .revision = 1, .end = 1 };
        try self.line.model.set("model");
        self.line.label = .{ .len = 0 };
        try self.line.label.?.set("Chat");
        self.line.effort = inspected.effort;
        self.line.context = session_line.Context.atLeft(62);
        var buffer: [session_chrome.facts_bytes]u8 = undefined;
        const text = session_chrome.factsRow(&buffer, self.line.facts(self.home), null, width, .unicode);
        const want = if (explicit) "model · low" else "model · high";
        try std.testing.expectEqualStrings(want, text);
        try std.testing.expectEqualStrings("Chat", self.titleName());
    };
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
    // Each run waits for one thing: the model list when chat info read the page first, else the page.
    for ([_]bool{ false, true }) |read_first| for ([_]bool{ false, true }) |cancel| {
        errdefer std.debug.print("read_first={} cancel={}\n", .{ read_first, cancel });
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
    };
    const held = try HeldFrontend.create();
    defer held.destroy();
    try captureInfo(held, "Chat");
    var source: Source = .{};
    held.self.lender = quiet_overview;
    held.self.lender.context = &source;
    held.self.lender.models = Source.snapshot;
    var ctx = held.context();
    try chromeClick(.{ .footer = .effort })(&held.self, &ctx);
    try std.testing.expect(held.self.app_info.standaloneOpen());
    try std.testing.expectEqual(@as(?session_chrome.FooterField, null), held.self.footer.pending);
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

test "chat footer deferred model choice is cancelled by text paste tab or background click without losing input" {
    const Source = struct {
        ready: bool = false,
        fn snapshot(raw: *anyopaque) ModelChoice.Snapshot {
            return .{ .ready = @as(*@This(), @ptrCast(@alignCast(raw))).ready };
        }
    };
    for (0..4) |interaction| {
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
        switch (interaction) {
            0 => try held.keys("!"),
            1 => try held.keys("\x1b[200~!\t\x1b[201~"),
            2 => {
                self.line.read = .{ .revision = 1, .end = 1 };
                try self.line.model.set("gpt-5.5");
                try held.frame();
                try held.keys("\t\t");
            },
            else => {
                for ([_]u16{ 46, 140 }) |width| {
                    held.size = .{ .width = width, .height = 24 };
                    try self.footerClick(&ctx, .model);
                    try std.testing.expectEqual(@as(?session_chrome.FooterField, .model), self.footer.pending);
                    const frame = try held.root.widget().draw(.{ .arena = held.arena.allocator(), .cell_arena = held.arena.allocator(), .min = .{}, .max = held.size, .cell_size = .{} });
                    try @import("testing/app_events.zig").mouse(&ctx, frame, .{ .row = 10, .col = if (width >= Root.split_at) 60 else 10, .button = .left, .type = .press, .mods = .{} });
                    try std.testing.expectEqual(@as(?session_chrome.FooterField, null), self.footer.pending);
                    try std.testing.expectEqual(@import("app_input.zig").Target.input, @import("app_input.zig").currentFocus(held.root.input));
                }
            },
        }
        try std.testing.expectEqual(@as(?session_chrome.FooterField, null), self.footer.pending);
        source.ready = true;
        try self.openFooterChoice(&ctx);
        try std.testing.expect(!self.app_info.standaloneOpen());
        try std.testing.expectEqualStrings(switch (interaction) {
            0 => "draft!",
            1 => "draft!\t",
            else => "draft",
        }, self.input.composition().bytes);
        try std.testing.expectEqual(if (interaction == 2) session_chrome.FooterFocus.model else .input, self.app_hooks.root.input().field);
    }
}

test "clipboard read drops when focus leaves for a drawn model choice and returns before synchronization" {
    for ([_]bool{ false, true }) |prospective| {
        const held = try HeldFrontend.createWithDrafts(if (prospective) "" else "unused", null);
        defer held.destroy();
        const self = &held.self;
        if (prospective) {
            self.openDraft(.{
                .route = .{ .connection = @import("connection_name.zig").Name.parse("codex").?, .model = try .from("gpt-5.5") },
                .workspace = try .from("/workspace"),
                .preferences = .{},
            }, null);
        } else {
            try captureInfo(held, "Chat");
            self.line.read = .{ .revision = 1, .end = 1 };
            try self.line.model.set("gpt-5.5");
        }
        try held.keys("kept draft");
        const frame = try held.root.widget().draw(.{ .arena = held.arena.allocator(), .cell_arena = held.arena.allocator(), .min = .{}, .max = held.size, .cell_size = .{} });
        const button = std.mem.indexOfScalar(@import("app_input.zig").Target, held.root.focus_frame.slice(), .model) orelse return error.TestExpectedModelButton;
        const rect = held.root.focus_rects[button] orelse return error.TestExpectedModelButton;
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
}

test "chat footer permission transitions follow the current line with absent current or stale inspection" {
    const InspectionState = enum { absent, current, stale };
    for ([_]bool{ true, false }) |before| for (std.enums.values(InspectionState)) |inspection| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        if (inspection != .absent) {
            try captureInfo(held, "Cached name");
            const cached = &self.panel.status.pages[self.panel.status.shown.?];
            cached.permission = if (before) .ask else .bypass;
            try cached.model.set("cached-model");
            cached.effort = .high;
        }
        self.line.read = .{ .revision = 1, .end = 1 };
        self.line.label = .{ .len = 0 };
        try self.line.label.?.set("Chat");
        try self.line.model.set("model");
        self.line.effort = .low;
        self.line.context = session_line.Context.atLeft(62);
        for ([_]bool{ before, !before }) |ask| {
            self.line.read.?.revision += 1;
            if (inspection == .current) self.panel.status.pages[self.panel.status.shown.?].permission = if (ask) .ask else .bypass;
            const facts = self.line.facts(self.home).?;
            try std.testing.expectEqualStrings("Chat", self.titleName());
            try std.testing.expectEqualStrings("model", facts.model);
            try std.testing.expectEqual(@as(?model_capability.ReasoningEffort, .low), facts.effort);
            try std.testing.expectEqual(@as(?u8, 62), if (facts.context) |reading| reading.left() else null);
            for ([_]u16{ 140, 46 }) |width| {
                var buffer: [session_chrome.facts_bytes]u8 = undefined;
                const text = session_chrome.factsRow(&buffer, facts, null, width, .unicode);
                try std.testing.expectEqualStrings("model · low", text);
            }
        }
        self.line.read = null;
        if (self.panel.status.shown) |index| self.panel.status.pages[index].permission = .ask;
        try std.testing.expect(self.line.facts(self.home) == null);
        for ([_]u16{ 140, 46 }) |width| {
            var buffer: [session_chrome.facts_bytes]u8 = undefined;
            try std.testing.expectEqualStrings("", session_chrome.factsRow(&buffer, self.line.facts(self.home), null, width, .unicode));
            try std.testing.expectEqualStrings(self.session, self.titleName());
        }
        var ctx = held.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        const focus = @import("app_input.zig");
        try held.frame();
        try std.testing.expect(std.mem.indexOfScalar(focus.Target, held.root.focus_frame.slice(), .effort) == null);
        self.line.read = .{ .revision = 4, .end = 1 };
        if (self.panel.status.shown) |index| self.panel.status.pages[index].effort = null;
        try held.frame();
        try std.testing.expect(std.mem.indexOfScalar(focus.Target, held.root.focus_frame.slice(), .effort) != null);
    };
}

test "chat standalone footer close clicks match Escape preserve paste and preserve admitted saves" {
    const Rejected = struct {
        fn configure(_: *anyopaque, _: ChatInfo.Edit) !void {
            return error.AccessDenied;
        }
    };
    for ([_]u16{ 140, 46 }) |width| for ([_]ChatInfo.Row{ .model, .effort }) |row| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        try captureInfo(held, "Chat");
        held.size = .{ .width = width, .height = 40 };
        try held.keys("kept draft\x1b[D");
        const cursor = self.input.composition().cursor;
        var ctx = held.context();
        for ([_]bool{ false, true }) |failed| {
            try self.app_info.openStandaloneChoice(&ctx, row);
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
            self.app_hooks.root.input().pasting = true;
            for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| {
                ctx.consume_event = false;
                try held.root.widget().captureEvent(&ctx, .{ .mouse = .{ .row = 0, .col = @intCast(close.origin.col), .button = .left, .mods = .{}, .type = kind } });
                try std.testing.expect(ctx.consume_event);
            }
            try std.testing.expect(self.app_info.standaloneOpen());
            self.app_hooks.root.input().pasting = false;
            for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| try @import("testing/app_events.zig").mouse(&ctx, footer, .{ .row = 0, .col = @intCast(close.origin.col), .button = .left, .mods = .{}, .type = kind });
            try std.testing.expect(!self.app_info.standaloneOpen() and !self.panel.open);
            try std.testing.expectEqual(session_chrome.FooterFocus.input, self.app_hooks.root.input().field);
            try std.testing.expectEqualStrings("kept draft", self.input.composition().bytes);
            try std.testing.expectEqual(cursor, self.input.composition().cursor);
            try std.testing.expect(self.pending.edit() == null);
            try self.app_info.openStandaloneChoice(&ctx, row);
            try held.keys("\x1b");
            try std.testing.expect(!self.app_info.standaloneOpen());
        }
        try self.app_info.openStandaloneChoice(&ctx, row);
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
    };
}

test "chat standalone lifetime shared domain closes every phase through real screen endings" {
    const Cases = session_chrome.StandaloneCases;
    const Fault = struct {
        fn read(_: *anyopaque, _: *status_page.Session) !void {
            return error.AccessDenied;
        }
        fn configure(_: *anyopaque, _: ChatInfo.Edit) !void {
            return error.AccessDenied;
        }
        fn close(raw: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            self.closePresentation();
        }
    };
    for (Cases.all) |case| {
        if (case.screen != .chat) continue;
        errdefer std.debug.print("Chat lifecycle {s}/{s}/{s}\n", .{ @tagName(case.field), @tagName(case.phase), @tagName(case.ending) });
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        try captureInfo(held, "Chat");
        held.root.main_presentation = .{ .context = self, .close = Fault.close };
        try held.keys("kept draft");
        const cursor = self.input.composition().cursor;
        const row: ChatInfo.Row = if (case.field == .model) .model else .effort;
        var ctx = held.context();
        if (case.phase == .read_failed) self.app_info.backend.read = Fault.read;
        if (case.phase == .save_failed) self.app_info.backend.configure = Fault.configure;
        try self.app_info.openStandaloneChoice(&ctx, row);
        _ = try held.draw();
        const footer = try self.app_input.facts.draw(.{ .arena = held.arena.allocator(), .cell_arena = held.arena.allocator(), .min = .{}, .max = .{ .width = 46, .height = 1 }, .cell_size = .{} });
        const close = for (footer.children) |child| {
            if (child.surface.widget.eql(self.chrome.close.widget())) break child;
        } else return error.TestExpectedCloseTarget;
        if (case.phase == .pending or case.phase == .save_failed) try self.app_info.standaloneWidget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.enter } });
        try std.testing.expectEqual(@as(?ChatInfo.Row, row), self.app_info.standaloneField());
        try std.testing.expectEqual(case.phase == .pending, self.app_info.rows.saving != null);
        try std.testing.expectEqual(case.phase != .pending, self.app_info.standaloneOpen());
        switch (case.ending) {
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
        try std.testing.expectEqualStrings("kept draft", self.input.composition().bytes);
        try std.testing.expectEqual(cursor, self.input.composition().cursor);
        if (case.phase == .pending) {
            try std.testing.expect(self.app_info.rows.saving != null);
            self.panel.save = .failed;
            self.app_info.present(self.infoProps(self.nowMs()));
            try self.app_info.widget().handleEvent(&ctx, .tick);
            try std.testing.expect(self.app_info.rows.saving == null);
            try std.testing.expect(!self.app_info.standaloneOpen() and self.app_info.standaloneField() == null);
        }
        try held.keys("!");
        try std.testing.expectEqualStrings("kept draft!", self.input.composition().bytes);
        try std.testing.expectEqual(cursor, self.input.composition().cursor - 1);
    }
}

test "chat standalone accepted departure ends presentation before handing back an intact draft" {
    for ([_]ChatInfo.Row{ .model, .effort }) |row| for ([_]bool{ false, true }) |pending| {
        var drafts: session_drafts.Drafts = .{};
        defer drafts.deinit(std.testing.allocator);
        const held = try HeldFrontend.createWithDrafts("aaaaaa", &drafts);
        defer held.destroy();
        const self = &held.self;
        try captureInfo(held, "Chat");
        try held.keys("kept draft");
        var ctx = held.context();
        try self.app_info.openStandaloneChoice(&ctx, row);
        if (pending) try self.app_info.standaloneWidget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.enter } });
        const admitted = self.app_info.rows.saving;
        try held.keys("\x03");
        try std.testing.expectEqual(@as(?Outcome, .detached), held.left);
        try std.testing.expect(self.app_info.standaloneField() == null);
        try std.testing.expectEqual(admitted, self.app_info.rows.saving);
        try std.testing.expect(self.footer.pending == null);
        try std.testing.expectEqualStrings("kept draft", self.input.composition().bytes);
        const saved = drafts.take(std.testing.allocator, "aaaaaa").?;
        defer saved.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("kept draft", saved.snapshot.bytes);
    };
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
            self.inspection.update(.{ .chose = .{ .copy = copy } });
            self.panel.save = effect;
            result = copied;
            try self.launch(self.freeze(.inspection), read);
            self.inspection.update(.launched);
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
        for ([_]reads.Copy{ .code, .answer }) |copy| {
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

test "App Session Left at the draft's start focuses the list when wide and leaves when narrow, while Esc leaves only an empty draft" {
    const Key = enum { left, escape };
    for ([_]u16{ 46, 140 }) |width| for ([_]struct { bytes: []const u8, cursor: usize }{
        .{ .bytes = "", .cursor = 0 },
        .{ .bytes = "draft", .cursor = 5 },
        .{ .bytes = "draft", .cursor = 0 },
    }) |draft| for (std.enums.values(Key)) |key| {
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
        const to_list = at_start and width >= Root.split_at;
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
            // This fixture has no draft store, so a typed draft cannot leave with the chat and Left at its start stays.
            try std.testing.expectEqual(if (key == .left and !at_start) draft.cursor - 1 else draft.cursor, held.self.input.composition().cursor);
        }
    };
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
        try std.testing.expectEqualStrings("gpt-6.1-sol · low", session_chrome.factsRow(&buffer, self.line.facts(self.home), null, width, .unicode));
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
    fixture.self.line.folder = .{};
    try fixture.self.line.folder.?.set("/work");
    for ([_]u16{ 46, 140 }) |width| {
        const ctx: vxfw.DrawContext = .{ .arena = fixture.arena.allocator(), .cell_arena = fixture.arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 24 }, .cell_size = .{} };
        _ = try fixture.widget.draw(ctx);
        const shown = try composerPromptRow(fixture.arena.allocator(), &fixture.self.app_input.composer, width);
        try std.testing.expect(std.mem.indexOf(u8, shown, "What shall we work on?") != null);
        fixture.self.line.folder = null;
        _ = try fixture.widget.draw(ctx);
        const hidden = try composerPromptRow(fixture.arena.allocator(), &fixture.self.app_input.composer, width);
        try std.testing.expect(std.mem.indexOf(u8, hidden, "What shall we work on?") == null);
        fixture.self.line.folder = .{};
        try fixture.self.line.folder.?.set("/work");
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
            try std.testing.expectEqual(@as(u64, 1), held.self.asks.sent);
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

test "App Session Tab encodings preserve drafts except when accepting a drawn row" {
    const entries = [_]skill_suggestions.Entry{.{ .name = "review", .description = "Review a change" }};
    const Case = struct { text: []const u8, caret: ?usize = null, row: ?[]const u8 = null };
    const cases = [_]Case{
        .{ .text = "" },
        .{ .text = "plain text" },
        .{ .text = "/eff", .row = "/effort " },
        .{ .text = "/review", .row = "/review " },
        .{ .text = "please /review now", .caret = "please /review".len, .row = "please /review now" },
        .{ .text = "/unknown" },
        .{ .text = "//copy" },
    };
    const Tab = struct { bytes: []const u8, accepts: bool = true };
    const tabs = [_]Tab{
        .{ .bytes = "\t" },
        .{ .bytes = "\x1b[9u" },
        .{ .bytes = "\x1b[9;1u" },
        .{ .bytes = "\x1b[9;1:1u" },
        .{ .bytes = "\x1b[9;1:2u" },
        .{ .bytes = "\x1b[27;1;9~" },
        .{ .bytes = "\x1b[Z", .accepts = false },
        .{ .bytes = "\x1b[9;2u", .accepts = false },
        .{ .bytes = "\x1b[27;2;9~", .accepts = false },
        .{ .bytes = "\x1b[9;1:3u", .accepts = false },
    };
    for ([_]u16{ 46, 140 }) |width| for ([_]bool{ false, true }) |drawn| for (tabs) |tab| for (cases) |case| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        defer _ = self.skills.reset();
        errdefer std.debug.print("Tab domain: width={d} drawn={} key={any} draft={s}\n", .{ width, drawn, tab.bytes, case.text });
        held.size = .{ .width = width, .height = 30 };
        try std.testing.expect(self.skills.end(self.skills.next("", false).?, .{ .answered = .{ .entries = @constCast(&entries), .total = entries.len } }, "") == .none);
        _ = self.input.append(case.text);
        const caret = case.caret orelse case.text.len;
        self.input.editor().setCursor(caret);
        if (drawn) try held.frame();
        try held.keys(tab.bytes);
        const accepted = drawn and tab.accepts and case.row != null;
        try std.testing.expectEqualStrings(if (accepted) case.row.? else case.text, self.input.composition().bytes);
        try std.testing.expectEqual(if (accepted) (case.caret orelse case.row.?.len) else caret, self.input.composition().cursor);
        try std.testing.expect(self.submission.core.intent == null and !self.input.lent());
        try std.testing.expect(held.left == null);
    };
}

test "App Session bracketed paste keeps Tab literal with drawn command and skill rows" {
    const entries = [_]skill_suggestions.Entry{.{ .name = "review", .description = "Review a change" }};
    for ([_]u16{ 46, 140 }) |width| for ([_]bool{ false, true }) |drawn| for ([_][]const u8{ "", "plain", "/eff", "/review" }) |draft| for (0..draft.len + 1) |caret| for ([_][]const u8{ "", "\t", "\n", "a\tb\n/review" }) |paste| {
        const held = try HeldFrontend.create();
        defer held.destroy();
        const self = &held.self;
        defer _ = self.skills.reset();
        errdefer std.debug.print("paste domain: width={d} drawn={} caret={d} draft={s} paste={any}\n", .{ width, drawn, caret, draft, paste });
        held.size = .{ .width = width, .height = 30 };
        try std.testing.expect(self.skills.end(self.skills.next("", false).?, .{ .answered = .{ .entries = @constCast(&entries), .total = entries.len } }, "") == .none);
        _ = self.input.append(draft);
        self.input.editor().setCursor(caret);
        if (drawn) try held.frame();
        var bytes: [128]u8 = undefined;
        try held.keys(try std.fmt.bufPrint(&bytes, "\x1b[200~{s}\x1b[201~", .{paste}));
        var expected: [128]u8 = undefined;
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "{s}{s}{s}", .{ draft[0..caret], paste, draft[caret..] }), self.input.composition().bytes);
        try std.testing.expectEqual(caret + paste.len, self.input.composition().cursor);
        try std.testing.expect(!held.root.input.pasting and !self.input.editor().pasting());
        try std.testing.expect(self.submission.core.intent == null and !self.input.lent());
        try std.testing.expect(held.left == null);
    };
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
        try std.testing.expect(!held.root.input.pasting);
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
        // Left at the draft's start would go back to the list, so the caret moves left only when it can.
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
        const work = held.self.live.work;
        const line = held.self.line;
        try held.keys(name);
        try held.keys(" foo\r");
        try std.testing.expect(held.left == null and held.self.submission.core.intent == null);
        try std.testing.expect(std.mem.indexOf(u8, try held.shown(), "! Usage:") != null);
        try held.keys(name);
        try held.keys("\r");
        try std.testing.expectEqual(@as(?Outcome, .new_session), held.left);
        try std.testing.expect(held.self.submission.core.intent == null and held.self.pending.command() == null);
        try std.testing.expectEqual(work, held.self.live.work);
        try std.testing.expectEqual(line, held.self.line);
        try std.testing.expect(std.mem.indexOf(u8, try held.shown(), "OLD ANSWER") != null);
    }
}

test "conversation slash pin and unpin share organization admission without model or command dispatch" {
    for ([_]bool{ false, true }) |pinned| for ([_]bool{ false, true }) |completion| {
        const held = try HeldFrontend.withEmptySkills();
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
        _ = try overview_view.step(&overview.state, .{ .pin = .{ .request = .{ .reference = "k7m2qx".*, .pinned = pinned }, .outcome = .{ .unconfirmed = "saved-pin-handle" } } });
        try held.keys(if (pinned) "/unpin\r" else "/pin\r");
        try std.testing.expectEqual(@as(usize, 1), overview.pins);
        try std.testing.expectEqual(@as(usize, 1), overview.state.request_count);
        var buffer: [1024]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        try overview_view.writeDeparture(&overview.state, null, &writer);
        try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "rui request recover saved-pin-handle") != null);
    };
}

test "App Session quote gesture preserves the caret and cancels under Escape modal and footer input" {
    const Pointer = @import("testing/app_events.zig");
    const Case = enum { insert, escape, modal, footer, input };
    for (std.enums.values(Case)) |case| {
        var fixture: ChromeFixture = undefined;
        try fixture.init();
        defer fixture.deinit();
        try fixture.root.openSession(&fixture.ctx, fixture.widget, fixture.self.keyOwner());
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
        try std.testing.expectEqualStrings(if (case == .insert) "left\n> quoted source\nRIGHT" else "leftRIGHT", self.input.composition().bytes);
        try std.testing.expect(!self.input.lent());
        try std.testing.expectEqual(null, self.submission.core.intent);
        try std.testing.expectEqual(departure.Presence.here, self.presence);
        for (fixture.ctx.cmds.items) |command| try std.testing.expect(command != .copy_to_clipboard);
        if (case == .insert) try std.testing.expectEqual(@as(usize, "left\n> quoted source\n".len), self.input.composition().cursor);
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
        try std.testing.expectEqual(@as(?u64, 0xa), held.self.app_consent.request);
        try std.testing.expect(held.self.app_input.permission == &held.self.app_card);
        // An open panel covers the approval: Settings clears the screen, and chat info takes the composer's place.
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
        try std.testing.expectEqual(@as(?u64, 0xa), held.self.app_consent.request);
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
        backwardReplayHandoff,
        provisionalEvictionReplay,
        paginatedReplayCount,
    };
    for (cases) |case| try case();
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
    for (cases) |case| try case();
}

test "SUI-248 Enter or a click on a row's stop asks the overview once per tool; every chat over it shows the stop until the Host answers" {
    var overview: ArchiveOverview = .{ .state = undefined };
    try overview.init();
    defer overview.deinit();
    const Chat = struct {
        fn open(lender: Lender) !*HeldFrontend {
            const held = try HeldFrontend.create();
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

        /// The row actions that still offer a click on their stop.
        fn offered(held: *HeldFrontend) ![]const u64 {
            _ = try held.shown();
            const tools = &held.self.app_tools;
            var actions: [background_list.max_rows]u64 = undefined;
            for (tools.stops[0..tools.stop_count], 0..) |offer, at| actions[at] = offer.action;
            return std.testing.allocator.dupe(u64, actions[0..tools.stop_count]);
        }
    };
    const held = try Chat.open(overview.lender());
    defer held.destroy();
    // Enter stops the highlighted tool; a second Enter while that stop is out sends nothing.
    try held.keys("\r\r");
    try std.testing.expectEqual(@as(usize, 1), overview.action_stops);
    try std.testing.expectEqual(@as(u64, 7), overview.stopped_action);
    var offered = try Chat.offered(held);
    try std.testing.expectEqualSlices(u64, &.{9}, offered);
    std.testing.allocator.free(offered);
    try std.testing.expect(std.mem.indexOf(u8, try held.shown(), "stopping") != null);
    // A click on the other row's stop stops that tool.
    var ctx = held.context();
    const click = held.self.app_tools.stops[0];
    try held.self.app_tools.widget().handleEvent(&ctx, .{ .mouse = .{ .col = @intCast(click.rect.col), .row = @intCast(click.rect.row), .button = .left, .type = .press, .mods = .{} } });
    try std.testing.expectEqual(@as(usize, 2), overview.action_stops);
    try std.testing.expectEqual(@as(u64, 9), overview.stopped_action);
    // A chat opened again over the same overview still shows both stops out, and sends nothing for them.
    const again = try Chat.open(overview.lender());
    defer again.destroy();
    offered = try Chat.offered(again);
    try std.testing.expectEqualSlices(u64, &.{}, offered);
    std.testing.allocator.free(offered);
    try again.keys("\r");
    try std.testing.expectEqual(@as(usize, 2), overview.action_stops);
    // The Host refuses tool 9's stop and is unsure of tool 7's: both rows offer their stop again.
    _ = try overview_view.step(&overview.state, .{ .stop_action = .{ .request = .{ .reference = "k7m2qx".*, .action = 9 }, .outcome = .{ .failed = "action_finished" } } });
    offered = try Chat.offered(held);
    try std.testing.expectEqualSlices(u64, &.{9}, offered);
    std.testing.allocator.free(offered);
    _ = try overview_view.step(&overview.state, .{ .stop_action = .{ .request = .{ .reference = "k7m2qx".*, .action = 7 }, .outcome = .{ .unconfirmed = "stop-handle" } } });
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
    // A click on `& 2`, or Enter while the keyboard is on it, opens the list over the draft.
    var ctx = held.context();
    try @import("Chip.zig").activate(&held.self.chrome.tools, &ctx);
    try std.testing.expect(held.self.tools.open);
    shown = try held.shown();
    try std.testing.expect(std.mem.indexOf(u8, shown, "Watch the release · 3 of 10 built") != null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "Read the docs page") != null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "draft words") == null);
    // Keys belong to the list: Down moves the highlight; typing and pasting leave the hidden draft alone.
    try held.keys("\x1b[Bx\x1b[200~pasted\x1b[201~");
    var pasted: vxfw.clipboard.Result = .{ .generation = 1, .outcome = .{ .text = "clipboard" } };
    try pasteClipboard(&held.self, &ctx, &pasted);
    try std.testing.expectEqual(@as(?u64, 9), held.self.tools.highlight);
    // Each read while the list is open takes the rows again.
    try std.testing.expect(held.self.freeze(.activity).request.read_tools);
    held.self.job = .{};
    // Esc closes the list and the draft returns unchanged.
    try held.keys("\x1b");
    try std.testing.expect(!held.self.tools.open);
    shown = try held.shown();
    try std.testing.expectEqualStrings("draft words", held.self.input.composition().bytes);
    try std.testing.expectEqual(0, held.self.input.images().len);
    try std.testing.expect(std.mem.indexOf(u8, shown, "draft words") != null);
}
