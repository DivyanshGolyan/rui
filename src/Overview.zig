const std = @import("std");
const terminal = @import("terminal.zig");
const Caps = terminal.Caps;
const provider_route = @import("provider_route.zig");
const session_list = @import("session_list.zig");
const model_catalog = @import("model_catalog.zig");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const TerminalApp = @import("TerminalApp.zig");
const Root = @import("Root.zig");
const AppSettings = @import("app_settings.zig");
const connection_editor = @import("connection_edit_job.zig");
const SavedConnections = @import("host_start.zig").SavedConnections;
const ConnectionChange = @import("host_start.zig").ConnectionChange;
const ConnectionFailure = @import("host_start.zig").ConnectionFailure;
const ConnectionName = @import("connection.zig").Name;
const SignIn = @import("SignIn.zig");
const AppScreen = @import("AppScreen.zig");
const GroupedList = @import("GroupedList.zig");
const Hover = @import("widgets/Hover.zig");
const host_identity = @import("host_identity.zig");
const platform = @import("platform.zig");
const host_facts = @import("host_facts.zig");
const host_restart = @import("host_restart.zig");
const host_restart_all = @import("host_restart_all.zig");
const host_link = @import("host_link.zig");
const line_client = @import("line_client.zig");
const OverviewLines = @import("OverviewLines.zig");
const client = @import("client.zig");
const process_memory = @import("process_memory.zig");
const protocol = @import("protocol.zig");
const protocol_reply = @import("protocol_reply.zig");
const content_value = @import("content_value.zig");
const value_reads = @import("value_reads.zig");
const model_list = @import("model_list.zig");
const model_picker = @import("model_picker.zig");
const stderr = @import("stderr.zig");
const test_poll = @import("test_poll");
const app_events = @import("testing/app_events.zig");
const view = @import("overview_view.zig");
const overview_search = @import("overview_search.zig");
const SearchWorker = @import("overview_search_worker.zig");
const configure_outcome = @import("configure_outcome.zig");
const say_text = @import("testing/say_text.zig");
const provider_selection = @import("provider_selection.zig");
const connection_names = @import("connection_names.zig");
const ClientTask = @import("ClientTask.zig");
const UpgradeJob = @import("UpgradeJob.zig");
const ReleaseWatch = @import("ReleaseWatch.zig");
const session_upgrade = @import("session_upgrade.zig");
const upgrade_status = @import("upgrade_status.zig");
const session_chrome = @import("session_chrome.zig");
const SessionFrontend = @import("SessionFrontend.zig");
const session_reads = @import("session_reads.zig");
const SessionInput = @import("SessionInput.zig");
const SessionScreen = @import("SessionScreen.zig");
const session_id = @import("session_id.zig");
const Follow = @import("session_follow.zig").Follow;
const TerminalText = @import("TerminalText.zig");
const keymap = @import("keymap.zig");
const keypress = @import("keypress.zig");
const model_capability = @import("model_capability.zig");
const new_session_selection = @import("new_session_selection.zig");
const preferences = @import("preferences.zig");
const marks = @import("marks.zig");
const handoff = @import("relaunch_handoff.zig");
const draft_image_store = @import("draft_image_store.zig");
const feed_window = @import("feed_window.zig");

const Self = @This();

pub const Options = struct {
    store: []const u8,
    workspace: []const u8,
    home: []const u8,
    directory: []const u8,
    provider: ?[]const u8 = null,
    model: ?[]const u8 = null,
    login_at: ?u64 = null,
    sign_in: bool = false,
    selectors: new_session_selection.Intent = .{},
    open: ?view.Reference = null,
    restoration: ?*const handoff.Payload = null,
    /// The start New Session already tried and the person can retry from the Host line.
    launch: ?HostLaunch = null,
};

pub const Relaunch = struct {
    executable: []const u8,
    handoff: []const u8,
    receipt: []const u8,
    open: ?view.Reference,
    departed: bool = false,

    pub fn deinit(self: Relaunch, gpa: std.mem.Allocator) void {
        gpa.free(self.executable);
        gpa.free(self.handoff);
        gpa.free(self.receipt);
    }

    pub fn writeFallback(self: Relaunch, store: []const u8) void {
        if (self.departed) return;
        _ = stderr.writeReceipt(self.receipt);
        TerminalApp.detached(store, if (self.open) |*id| id else null, null);
    }
};

pub const Hooks = struct {
    scratch: *const fn (std.process.Init) anyerror!std.Io.File,
    command: SessionFrontend.Command,
    configure: ?session_reads.Configure = null,
    requests: SessionFrontend.Requests,
    status: SessionFrontend.Status,
    confirm: *const fn (std.process.Init, client.ReadContext, []const u8, []const u8) anyerror!void,
    activate: ?SignIn.Activate = null,
    ready: ?SignIn.Ready = null,
    start_host: *const fn (std.process.Init, []const u8) HostLaunch,
};

pub const HostLaunch = host_facts.Launch;

pub const HostRead = struct {
    observation: host_facts.Observation = .unavailable,
    memory: ?view.Memory = null,
    connections: ?AppSettings.ConnectionsSnapshot = null,
};

const Refresh = @import("model_refresh_state.zig");
const ModelWork = union(enum) { list, refresh: Refresh.Work };
const ModelBody = union(enum) {
    ready: struct { menu: model_picker.Menu },
    refresh: client.ModelRefreshReply,
};

pub const Operations = struct {
    host: *const fn (*Self) HostRead,
    start_host: *const fn (*Self) HostLaunch,
    list: *const fn (*Self, client.Requests, protocol_reply.SessionListCursor, protocol.SessionArchiveFilter, *protocol_reply.SessionListPage) anyerror!?protocol_reply.ReadFailure,
    window: *const fn (*Self, client.Requests, session_list.ArchivedWindow, *protocol_reply.ArchivedWindowPage) anyerror!?protocol_reply.ReadFailure,
    first_line: *const fn (*Self, client.Requests, []const u8, u64, content_value.Value, []u8) anyerror!protocol_reply.ActivityPrefixReply,
    stop: *const fn (*Self, client.Requests, client.SessionStopInput, *Reply) anyerror!void,
    stop_action: *const fn (*Self, client.Requests, client.ActionStopInput, *Reply) anyerror!void,
    archive: *const fn (*Self, client.Requests, client.SessionArchiveInput, *Reply) anyerror!void,
    pin: *const fn (*Self, client.Requests, client.SessionPinInput, *Reply) anyerror!void,
    models: *const fn (*Self, client.Requests, std.mem.Allocator, ModelWork) anyerror!ModelBody,
    confirm: *const fn (*Self) anyerror!void,
    open: *const fn (*Self, *vxfw.EventContext) anyerror!void,
    /// Opens the live line. Test doubles keep the default, which polls as an older Host would make it.
    dial: *const fn (*Self, client.Requests, ?*const [16]u8) anyerror!Dialed = refuseLine,
    /// Restarts this Store's Host so it reads its saved settings. Test doubles keep the default, which has no Host to restart.
    restart: *const fn (*Self, client.Requests) anyerror!Restarted = unavailableRestart,
    /// Puts back the settings that last started the Host, before a restore start. Test doubles keep the default, which has nothing to put back.
    restore_settings: *const fn (*Self) anyerror!void = unavailableRestoreSettings,
};

fn unavailableRestoreSettings(_: *Self) anyerror!void {
    return error.NoAppliedSettings;
}

pub const Restarted = host_restart_all.StoreRestart;

fn unavailableRestart(_: *Self, _: client.Requests) anyerror!Restarted {
    return Restarted.unavailable("no Host to restart here");
}

pub const Dialed = union(enum) { line: line_client.Line, refused: host_link.Refusal };

pub const client_operations: Operations = .{ .host = hostFacts, .start_host = startHost, .list = listPage, .window = windowPage, .first_line = firstLine, .stop = stopSession, .stop_action = stopAction, .archive = archiveSession, .pin = pinSession, .models = listModels, .confirm = confirmSession, .open = openSession, .dial = dialLine, .restart = restartStore, .restore_settings = restoreSettings };

pub const Left = struct {
    session: view.Reference,
    frontend: ?*SessionFrontend,
    files: ?SessionFrontend.Files,
    ended: anyerror!SessionFrontend.Outcome,
};

pub const Reply = struct {
    outcome: enum { accepted, failed, unconfirmed } = .failed,
    session: view.Reference = undefined,
    archive_pending: bool = false,
    text: protocol.Bounded(@max(protocol.max_code_bytes, client.Environment.too_large_bytes)) = .{},
    handle: protocol.Bounded(protocol.max_key_bytes) = .{},

    fn refused(code: []const u8) Reply {
        var reply: Reply = .{};
        reply.text.set(code[0..@min(code.len, protocol.max_code_bytes)]) catch {};
        return reply;
    }

    fn record(self: *Reply, sent: anytype, handle: []const u8) error{CanonicalStoreFailure}!void {
        const reply = switch (sent) {
            .failed => {
                self.* = unconfirmed(handle);
                return;
            },
            .done => |reply| reply,
        };
        const answer = reply.answer catch |err| {
            self.* = unconfirmed(handle);
            return switch (err) {
                error.CanonicalStoreFailure => |fenced| fenced,
                else => {},
            };
        };
        var result: Reply = switch (answer.result) {
            .accepted => .{ .outcome = .accepted },
            .rejected => |code| refused(code.slice()),
            .conflict => refused("conflict"),
        };
        if (result.outcome == .accepted) {
            const session = reply.context.session.slice();
            const len = @typeInfo(view.Reference).array.len;
            if (session.len == len) result.session = session[0..len].*;
        }
        if (answer.result == .accepted and answer.result.accepted == .session_archive)
            result.archive_pending = answer.result.accepted.session_archive.completion == .pending;
        result.handle.set(handle) catch {};
        self.* = result;
    }

    fn unconfirmed(handle: []const u8) Reply {
        var reply: Reply = .{ .outcome = .unconfirmed };
        reply.text.set(handle) catch {};
        reply.handle.set(handle) catch {};
        return reply;
    }

    fn archive(self: *const Reply, request: view.ArchiveRequest) view.ArchiveResult {
        return .{ .request = request, .outcome = switch (self.outcome) {
            .accepted => .{ .requested = if (self.archive_pending) .pending else .completed },
            .failed => .{ .failed = self.text.slice() },
            .unconfirmed => .{ .unconfirmed = self.text.slice() },
        } };
    }

    fn stop(self: *const Reply) view.StopOutcome {
        return switch (self.outcome) {
            .accepted => .stopped,
            .failed => .{ .failed = self.text.slice() },
            .unconfirmed => .{ .unconfirmed = self.text.slice() },
        };
    }
};

const DefaultsEdit = struct {
    edit: preferences.Edit,
    bytes: []u8,

    fn init(gpa: std.mem.Allocator, edit: preferences.Edit) !DefaultsEdit {
        var length: usize = 0;
        inline for (.{ "store", "provider", "model" }) |field| {
            const change = @field(edit, field);
            if (change == .set) length = std.math.add(usize, length, change.set.len) catch return error.OutOfMemory;
        }
        const bytes = try gpa.alloc(u8, length);
        var owned = edit;
        var offset: usize = 0;
        inline for (.{ "store", "provider", "model" }) |field| {
            const change = @field(edit, field);
            if (change == .set) {
                const text = bytes[offset..][0..change.set.len];
                @memcpy(text, change.set);
                @field(owned, field) = .{ .set = text };
                offset += text.len;
            }
        }
        return .{ .edit = owned, .bytes = bytes };
    }

    fn deinit(self: DefaultsEdit, gpa: std.mem.Allocator) void {
        gpa.free(self.bytes);
    }
};

const MoveRequest = struct { name: @import("connection.zig").Name, direction: @import("connection_order.zig").Direction };

const Prospect = struct {
    restore_open: bool = false,
    creation: SessionFrontend.FirstCreation,
    input: @import("session_drafts.zig").Draft,
};

const Job = union(enum) {
    /// Reads the Host's status; a read host_link asked for carries its ticket.
    host: ?host_link.Ticket,
    start_host: struct { restore: bool = false },
    dial: struct { ticket: host_link.Ticket, instance: ?[16]u8 },
    list,
    archived: view.ArchivedRead,
    lines: view.Reads,
    stop: view.Reference,
    stop_action: view.ActionStop,
    archive: view.ArchiveRequest,
    pin: view.PinRequest,
    models: ModelWork,
    defaults: DefaultsEdit,
    move: MoveRequest,
    saved_connections,
    connection_detail: AppSettings.DetailRequest,
    connection_check: struct { ticket: u64, request: *connection_editor.Request },
    connection_edit: struct { request: *connection_editor.Request, kind: std.meta.Tag(ConnectionChange) },
    restart,

    /// A later Host read folds into the queued one; one host_link asked for keeps its ticket.
    pub fn coalesce(queued: *Job, later: Job) void {
        if (later.host) |ticket| queued.host = ticket;
    }

    fn deinit(self: Job, gpa: std.mem.Allocator) void {
        switch (self) {
            .defaults => |edit| edit.deinit(gpa),
            .connection_edit => |edit| edit.request.destroy(gpa),
            .connection_check => |check| check.request.destroy(gpa),
            else => {},
        }
    }
};

const Answer = union(enum) {
    none,
    host: HostRead,
    start_host: struct { read: HostRead, launch: HostLaunch },
    dialed: Dialed,
    page: protocol_reply.SessionListPage,
    archived: protocol_reply.ArchivedWindowPage,
    lines: [view.max_first_line_reads]Line,
    reply: Reply,
    menu: struct { value: model_picker.Menu },
    model_refresh: client.ModelRefreshReply,
    moved: @import("host_start.zig").MoveResult,
    saved_connections: ?SavedConnections,
    connection_detail: AppSettings.DetailRead,
    connection_check: AppSettings.DraftCheckOutcome,
    connection_edit: struct { result: connection_editor.Result, saved: ?SavedConnections },
    restarted: Restarted,

    fn deinit(self: *Answer, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .menu => |*menu| menu.value.deinit(gpa),
            .model_refresh => |*reply| reply.menu.deinit(gpa),
            .connection_detail => |*read| if (read.* == .found) {
                if (read.found) |*detail| detail.deinit(gpa);
            },
            else => {},
        }
        self.* = .none;
    }
};

const Commands = @import("command_queue.zig").Queue(Job, 10 + view.max_requests, .{
    .host = .{ .class = .read, .coalesces = true },
    .start_host = .{ .class = .mutation },
    .dial = .{ .class = .read },
    .list = .{ .class = .read },
    .archived = .{ .class = .read },
    .lines = .{ .class = .read },
    .stop = .{ .class = .mutation, .urgent = true },
    .stop_action = .{ .class = .mutation, .urgent = true },
    .archive = .{ .class = .mutation },
    .pin = .{ .class = .mutation },
    .models = .{ .class = .read },
    .defaults = .{ .class = .mutation, .saves = true },
    .move = .{ .class = .mutation, .saves = true },
    .restart = .{ .class = .mutation, .saves = true },
    .saved_connections = .{ .class = .read },
    .connection_detail = .{ .class = .read },
    .connection_check = .{ .class = .read },
    .connection_edit = .{ .class = .mutation, .saves = true },
});

const background_wait_ms = 200;

const Line = struct { bytes: [view.max_line_read_bytes]u8 = undefined, result: enum { line, refused, unanswered } = .unanswered, len: usize = 0 };

const Signals = struct {
    var cancellation: client.Cancellation = .{};
};

init: std.process.Init,
options: Options,
signed_in_store: protocol.Bounded(protocol.max_store_bytes) = .{},
connection_failures: std.ArrayList(ConnectionFailure) = .empty,
hooks: Hooks,
ops: Operations,
state: view.State,
search: overview_search.Search = .{},
/// The search box's text, edited by the chat box's editor; bound to `search_bytes` when search opens.
search_editor: @import("DraftEditor.zig") = .init(&.{}),
search_bytes: [@typeInfo(@FieldType(overview_search.Query, "bytes")).array.len]u8 = undefined,
search_worker: ?SearchWorker = null,
/// Whether the last defaults save wrote them; null before the first one finishes.
defaults_written: ?bool = null,
/// Settings' "restart now": running while the worker restarts the Host, then what it came to until the next ask.
/// How the last finished Host restart went; a queued or running one shows as running instead.
restarted: ?@import("host_activation.zig").Category = null,
restart_words: protocol.Bounded(64) = .{},
/// The last reorder Settings asked for and what the saved document answered; one owner, so a second ask waits for the first.
/// What the last finished reorder came to; a queued or running one shows as moving instead.
last_move: ?struct { name: @import("connection.zig").Name, what: @import("connections_panel.zig").Moved } = null,
caps: Caps,
animation_time_ms: ?*const u64 = null,
attention: *TerminalApp.Attention = undefined,
/// The open chat draft's image thumbnails in the terminal; none while no chat is open.
thumbnails: @import("composer_thumbnails.zig") = .{},
/// Where pasted draft images are kept, named by digest; null without a home folder or when it could not be opened.
image_store: ?draft_image_store.Store = null,
image_directory: [std.Io.Dir.max_path_bytes]u8 = undefined,
image_directory_len: usize = 0,
/// Set once the store's descriptor is handed to the relaunched TUI, which then owns the folder and its lock.
image_store_handed: bool = false,
/// How many images the open chat's input held at the last draw, so a drop sweeps the store once.
images_held: usize = 0,
root: Root = undefined,
sign_in: SignIn = .{},
app_screen: AppScreen.Overview = undefined,
app_sessions: GroupedList = .{},
app_new_session: OverviewLines.SessionControls = undefined,
session_drafts: @import("session_drafts.zig").Drafts = .{},
prospect: ?Prospect = null,
app_settings_line: OverviewLines.Settings = undefined,
app_header: OverviewLines.Header = undefined,
app_redraw_at: ?u64 = null,
app_host_hover: Hover = .{},
session_screen: *SessionScreen = undefined,
app_session: ?Left = null,
/// Outlives the terminal App and the Session readers joined during departure.
reader_wake: vxfw.App.Wake = .{},
follow: Follow = .{},
retired: std.ArrayList(struct { left: Left, frame: u64 }) = .empty,
/// Frames the root has drawn; a session retired before frame N is freed once N is drawn.
frames_drawn: u64 = 0,
interrupted: *client.Cancellation,
worker: ClientTask = .{},
upgrade_job: UpgradeJob = .{},
release_watch: ReleaseWatch = .{},
host_process: ?struct { started_at: u64, pid: i32 } = null,
memory_override: ?view.Memory,
host: host_facts.HostFacts = .{},
connections_seen: ?AppSettings.ConnectionsSnapshot = null,
/// The live line host_link holds, and the ticket of the dial that opened it.
line: ?line_client.Line = null,
line_ticket: ?host_link.Ticket = null,
/// The line broke while the shell wrote to it; the next tick tells host_link.
line_lost: ?host_link.Ticket = null,
upgrade_report: ?std.Io.Writer.Allocating = null,
relaunch_build: ?[]const u8 = null,
upgrade_guidance: bool = false,
relaunch_line: [upgrade_status.max_line_bytes]u8 = undefined,
relaunch_line_len: usize = 0,
title: session_chrome.Title = .{},
commands: Commands = .{},
job: Job = .list,
answer: Answer = .none,
traversal: protocol_reply.SessionTraversal = .init(null),
walk_since: bool = false,
scratch: ?std.Io.File = null,

opened: view.Reference = @splat(0),
opening_notice: ?@import("marks.zig").Say = null,
lent_failed: bool = false,
started: ?view.Reference = null,
initial_next: ?Next = null,
screen_fresh: bool = true,
screen_ready: bool = false,

pub fn launchIntent(options: Options) view.LaunchIntent {
    if (options.open != null) return .explicit_session;
    if (options.restoration != null) return .restoring;
    if (options.selectors.namesBinding()) return .named;
    return .defaults;
}

test "launch intent maps the command line to one launch choice" {
    const payload: handoff.Payload = undefined;
    const selector_cases = [_]struct { provider: ?[]const u8, model: ?[]const u8 }{
        .{ .provider = null, .model = null },
        .{ .provider = "codex", .model = null },
        .{ .provider = null, .model = "gpt-6-luna" },
        .{ .provider = "codex", .model = "gpt-6-luna" },
    };
    for ([_]bool{ false, true }) |open| for ([_]bool{ false, true }) |restore| for (selector_cases) |case| {
        const options: Options = .{
            .store = "/store",
            .workspace = "/work",
            .home = "/home",
            .directory = "/requests",
            .selectors = .{ .provider = case.provider, .model = case.model },
            .open = if (open) "abcdef".* else null,
            .restoration = if (restore) &payload else null,
        };
        const expected: view.LaunchIntent = if (open)
            .explicit_session
        else if (restore)
            .restoring
        else if (case.provider != null or case.model != null)
            .named
        else
            .defaults;
        try std.testing.expectEqual(expected, launchIntent(options));
    };
}

pub fn run(init: std.process.Init, options: Options, hooks: Hooks) !?Relaunch {
    const self = try create(init, options, hooks, client_operations, &Signals.cancellation);
    defer self.destroy();
    self.openImageStore();
    try self.restoreRelaunch();
    const screen = try init.gpa.create(SessionScreen);
    defer init.gpa.destroy(screen);
    const prepared: anyerror!void = prepare: {
        self.scratch = hooks.scratch(init) catch |err| break :prepare err;
        self.initScreen(screen) catch |err| break :prepare err;
        self.caps.width = screen.vx.caps.unicode;
    };
    prepared catch |err| return self.failed(err, options.open);
    defer if (self.screen_ready) screen.deinit();
    self.session_screen = screen;
    Signals.cancellation.stopped.store(false, .release);
    var app: TerminalApp = undefined;
    self.attention = app.init(init.io, init.environ_map) catch |err| return self.failed(err, self.options.open);
    const ended = startup: {
        self.prepareLaunch(launchIntent(options)) catch |err| break :startup @as(anyerror!void, err);
        _ = self.takeHostRead(self.ops.host(self), null) catch |err| break :startup @as(anyerror!void, err);
        break :startup app.run(self.root.widget(), .{
            .wake = .{ .signal = &self.reader_wake, .userdata = self, .callback = appReaderWake },
            .clipboard = .{ .currentTarget = Root.clipboardGeneration, .choices = SessionFrontend.clipboard_choices },
        });
    };
    self.stopApp();
    _ = self.thumbnails.reconcile(self.init.gpa, &.{}, self.attention, StoredImages{ .overview = self });
    if (self.state.statusesShown()) self.attention.clear() catch |err| std.log.err("clearing Rui terminal status: {}", .{err});
    app.deinit();
    return self.finishApp(ended);
}

fn prepareLaunch(self: *Self, intent: view.LaunchIntent) !void {
    self.initial_next = try self.event(.{ .launch_start = intent });
}

fn notifyReader(raw: *anyopaque, io: std.Io) void {
    const wake: *vxfw.App.Wake = @ptrCast(@alignCast(raw));
    wake.notify(io);
}

fn reportSettled(raw: *anyopaque, fence: u16) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    try self.attention.settled(fence);
}

fn appReaderWake(raw: *anyopaque, ctx: *vxfw.EventContext) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    const current = self.app_session orelse return;
    const frontend = current.frontend orelse return;
    const first_command = ctx.cmds.items.len;
    try frontend.readerWake(ctx);
    self.root.keepBackgroundFocus(ctx, first_command);
}

fn stopApp(self: *Self) void {
    self.root.closePresentations();
    self.sign_in.cancel();
    if (self.app_session) |left| if (left.frontend) |frontend| frontend.stop();
    self.worker.cancel();
    if (self.search_worker) |*search_worker| search_worker.cancel();
}

fn initScreen(self: *Self, screen: *SessionScreen) !void {
    try screen.init(self.init.io, self.init.environ_map, self.caps.depth != .none);
    self.screen_ready = true;
}

fn holdInitialPresentation(raw: *anyopaque, width: u16) bool {
    const self: *Self = @ptrCast(@alignCast(raw));
    return self.state.initialPresentation(width >= Root.split_at or self.root.session == null) == .held;
}

fn widget(self: *Self) vxfw.Widget {
    return .{ .userdata = self, .eventHandler = appEvent, .drawFn = appDraw };
}

fn listWidget(self: *Self) vxfw.Widget {
    return .{ .userdata = self, .drawFn = appListDraw };
}

fn paintCursor(self: *Self) !void {
    if (self.caps.depth == .none) return;
    const theme = @import("theme.zig");
    const mode: theme.Mode = if (self.caps.skin() == .day) .light else .dark;
    const colour = theme.text(mode, .direct, .strong, .ground).direct;
    try self.attention.paint(.cursor, colour);
}

fn paintGround(self: *Self) !void {
    const colour = @import("widget_style.zig").terminalGround(self.caps) orelse return;
    try self.attention.paint(.ground, colour);
}

fn appEvent(raw: *anyopaque, ctx: *vxfw.EventContext, input: vxfw.Event) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    switch (input) {
        .init => {
            self.attention.readCaps(&self.caps);
            try self.attention.queryGround(false);
            try self.paintCursor();
            try ctx.requestFocus(self.widget());
            if (self.prospect) |retained| if (retained.restore_open) return self.openComposer(ctx, null);
            if (self.initial_next) |next| {
                self.initial_next = null;
                return self.appNext(ctx, next);
            }
            if (!self.signInIsFirstRun()) _ = try self.event(.{ .presentation_start = self.animationMs() });
            if (self.options.open) |reference| try self.appNext(ctx, try self.event(.{ .open = reference }));
        },
        .focus_in => try ctx.requestFocus(self.widget()),
        .color_report => |report| if (report.kind == .bg) {
            self.caps.background = report.value;
            try self.paintCursor();
            try self.paintGround();
            ctx.redraw = true;
        },
        .color_scheme => {
            try self.attention.queryGround(true);
        },
        .tick => {
            try self.pumpLine(ctx);
            try self.pumpSearch(ctx);
            if (self.state.pointerOver() and (!self.root.listVisible() or !self.root.input.onMain())) {
                self.app_sessions.forgetPosition();
                try self.appNext(ctx, try self.event(.{ .list_presence = .{ .at_ms = self.realMs(), .pointer_over = false } }));
                ctx.redraw = true;
            }
            if (self.signInIsFirstRun()) return;
            if (self.search.presentation() == null) try self.appNext(ctx, try self.event(.{ .list_settled = .{
                .wide = self.root.size.width >= Root.split_at,
                .focused = self.root.input.listFocused() and self.root.input.onMain(),
                .click_clock_ms = if (self.root.input.inPaste()) null else self.animationMs(),
            } }));
            while (self.retired.items.len != 0 and self.retired.items[0].frame < self.frames_drawn) {
                self.disposeSession(self.retired.orderedRemove(0).left);
            }
            const revision = self.state.revision();
            const host_state = self.hostState();
            const host_launch = self.host.launch;
            if (self.root.session != null) {
                if (self.state.upgrading()) try self.appUpgrade(ctx) else {
                    _ = try service(self);
                }
            } else {
                if (self.worker.thread != null and self.worker.completed()) {
                    try self.appNext(ctx, try self.complete());
                }
                const now = self.realMs();
                if (self.state.upgrading()) try self.appUpgrade(ctx) else {
                    if (self.state.wakeAt()) |at| if (now >= at) {
                        try self.appNext(ctx, try self.event(.{ .tick = now }));
                    };
                    try self.dispatch(.all);
                }
            }
            if (self.app_sessions.scrollReport()) |scroll| try appScrolled(self, ctx, scroll.top, scroll.height);
            _ = try self.eventResult(.{ .presentation_tick = .{
                .now_ms = self.animationMs(),
                .list_visible = if (self.root.size.width == 0) null else self.root.size.width >= Root.split_at or self.root.session == null,
                .host_unavailable = hostHeld(self),
            } });
            try self.appReleaseWatch(ctx);
            const launch = try self.eventResult(.launch_poll);
            try self.appNext(ctx, launch.next);
            if (self.state.initialPresentation(true) == .released) {
                if (self.root.input.onMain() and self.root.input.mainFocused()) {
                    if (self.root.session) |session| try ctx.requestFocus(session);
                }
                _ = try self.event(.presentation_presented);
                ctx.redraw = true;
            }
            if (self.state.revision() != revision or self.hostState() != host_state or !std.meta.eql(self.host.launch, host_launch) or self.wantsFrame()) ctx.redraw = true;
            const open: ?[]const u8 = if (self.app_session) |shown| if (shown.frontend) |frontend| frontend.titleName() else null else null;
            if (self.title.next(open, self.state.needsYou())) |text| try ctx.setTitle(text);
        },
        .key_press, .paste_start, .paste_end => try appKey(self, ctx, input, .{
            .under = if (self.root.input.settingsOpen()) .settings else .main,
            .pasted = self.root.input.inPaste(),
        }),
        else => {},
    }
}

fn appKey(raw: *anyopaque, ctx: *vxfw.EventContext, input: vxfw.Event, delivery: @import("app_input.zig").Effects.Delivery) anyerror!void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if ((input == .paste_start or input == .paste_end) and delivery.under == .main and self.search.presentation() != null and (delivery.list_origin or self.root.session == null)) {
        _ = try self.searchKey(ctx, input, delivery.pasted);
        ctx.consumeAndRedraw();
        return;
    }
    if (input == .key_press and delivery.under == .main) {
        const key = input.key_press;
        if (self.search.presentation() != null and (delivery.list_origin or self.root.session == null or keypress.named(key) == .escape or keypress.named(key) == .alt_up or keypress.named(key) == .alt_down)) {
            if (try self.searchKey(ctx, input, delivery.pasted)) {
                ctx.consumeAndRedraw();
                return;
            }
            // Search replaces the roster, so its unhandled keys cannot act on a hidden selection;
            // Ctrl-C and Ctrl-S still reach the list, which leaves or refocuses search.
            const named = keypress.named(key);
            if (delivery.pasted or (named != .ctrl_c and named != .ctrl_s)) {
                ctx.consumeEvent();
                return;
            }
        }
    }
    const semantic = listKey(input, delivery);
    const before = self.state.selection();
    try self.appNext(ctx, try self.event(.{ .input = .{
        .key = semantic,
        .under = delivery.under == .settings,
        .pasted = delivery.pasted,
        .wide = delivery.wide,
        .list_origin = delivery.list_origin,
        .at_ms = self.realMs(),
    } }));
    if (delivery.list_origin and !delivery.pasted and delivery.under == .main and !std.meta.eql(before, self.state.selection())) {
        self.app_sessions.followSelection();
    }
    ctx.consumeAndRedraw();
}

/// The Host adapter takes the latest request; edits supersede work not yet dispatched.
pub fn takeSearchWork(self: *Self) ?overview_search.Work {
    return self.search.step(.take_work).work;
}

/// A target carries the exact matching activity, including for the currently open Session.
pub fn takeSearchTarget(self: *Self) ?overview_search.Target {
    return self.search.step(.take_target).target;
}

pub fn acceptSearchPage(self: *Self, generation: u64, page: overview_search.Page) bool {
    return self.search.step(.{ .page = .{ .generation = generation, .page = page } }).accepted;
}

pub fn retrySearch(self: *Self) void {
    _ = self.search.step(.retry);
}

pub fn failSearch(self: *Self, generation: u64, status: overview_search.Status) bool {
    return self.search.step(.{ .failure = .{ .generation = generation, .status = status, .at_ms = self.realMs() } }).accepted;
}

fn closeSearch(self: *Self, ctx: *vxfw.EventContext) !void {
    const effect = self.search.step(.close);
    self.search_editor = .init(&.{});
    if (effect.focus_chat and self.root.session != null) try self.root.focusChat(ctx);
}

fn openSearch(self: *Self) void {
    if (self.search.presentation() != null) return;
    self.search_editor = .initLocked(&self.search_bytes, .line_refusals_release);
    _ = self.search.step(.{ .open = self.root.session != null and !self.root.input.listFocused() });
}

/// Search's keys go to the editor the chat box uses; the core hears the query it holds and the keys it names.
fn searchKey(self: *Self, ctx: *vxfw.EventContext, input: vxfw.Event, pasted: bool) !bool {
    if (!pasted and input == .key_press and keypress.named(input.key_press) == .escape) {
        try self.closeSearch(ctx);
        return true;
    }
    // Tab moves focus, and the query is one line.
    if (input == .key_press and !pasted) switch (keypress.classify(input.key_press)) {
        .edit => |command| if (command == .tab or command == .newline) return false,
        else => {},
    };
    const outcome = self.search_editor.appEvent(overview_search.keys, input, pasted);
    var flat: @TypeOf(self.search_bytes) = undefined;
    const text = flat[0..self.search_editor.text().len];
    @memcpy(text, self.search_editor.text());
    if (overview_search.oneLine(text)) self.search_editor.revert(text, self.search_editor.cursor());
    var follow = self.search.step(.{ .typed = .{ .text = self.search_editor.text(), .cursor = self.search_editor.cursor() } }).follow;
    switch (outcome) {
        .action => |action| follow = self.search.step(.{ .key = action }).follow or follow,
        .submit => follow = self.search.step(.{ .key = .enter }).follow or follow,
        .none => if (input == .key_press and !pasted and keypress.classify(input.key_press) != .text) return false,
        .append, .redraw, .refused => {},
    }
    if (follow) self.app_sessions.followSelection();
    return true;
}

fn pumpSearch(self: *Self, ctx: *vxfw.EventContext) !void {
    const upgrading = self.state.upgrading();
    const busy = if (self.search_worker) |*worker| worker.task.thread != null else false;
    const decision = self.search.step(.{ .poll = .{ .busy = busy, .upgrading = upgrading, .at_ms = self.realMs() } });
    if (decision.cancel) if (self.search_worker) |*worker| worker.cancel();
    if (upgrading) {
        if (self.search_worker) |*worker| if (worker.take()) |finished| {
            _ = finished.outcome catch |err| {
                if (err == error.CanonicalStoreFailure) return err;
                _ = self.search.step(.interrupted);
                return;
            };
            _ = self.search.step(.interrupted);
        };
        return;
    }
    if (self.search_worker) |*worker| if (worker.take()) |finished| {
        if (finished.outcome) |answer| {
            const accepted = switch (answer) {
                .ready => |page| self.acceptSearchPage(finished.work.generation, .{ .rows = page.rows[0..page.count], .next = page.next, .catching_up = page.catching_up }),
                .building => self.failSearch(finished.work.generation, .building),
                .unsupported => self.failSearch(finished.work.generation, .unsupported),
                .restart => self.search.step(.{ .restart = finished.work.generation }).accepted,
            };
            if (accepted) ctx.redraw = true;
        } else |err| {
            if (err == error.CanonicalStoreFailure) return err;
            if (self.failSearch(finished.work.generation, .failed)) ctx.redraw = true;
        }
    };
    const ready = if (decision.work) |request| request else self.search.step(.{ .poll = .{
        .busy = if (self.search_worker) |*worker| worker.task.thread != null else false,
        .upgrading = false,
        .at_ms = self.realMs(),
    } }).work;
    if (ready) |pending| {
        if (self.search_worker == null) {
            const file = self.hooks.scratch(self.init) catch {
                _ = self.failSearch(pending.generation, .failed);
                ctx.redraw = true;
                return;
            };
            self.search_worker = .{ .io = self.init.io, .store = self.options.store, .file = file };
        }
        self.search_worker.?.start(pending) catch {
            _ = self.failSearch(pending.generation, .failed);
            ctx.redraw = true;
        };
    }
    if (self.takeSearchTarget()) |target| {
        if (self.app_session) |current| if (current.frontend) |frontend| {
            if (std.mem.eql(u8, &current.session, &target.session)) {
                frontend.revealActivity(.{ .position = target.position, .ordinal = target.ordinal });
                if (self.root.size.width < Root.split_at) try self.root.focusChat(ctx);
                ctx.redraw = true;
                return;
            }
        };
        _ = self.search.step(.{ .landing = target });
        try self.appNext(ctx, try self.event(.{ .open = target.session }));
        if (self.app_session != null and self.follow.pending == null) _ = self.search.step(.abandon_landing);
    }
}

fn listKey(input: vxfw.Event, delivery: @import("app_input.zig").Effects.Delivery) view.Input {
    if (delivery.list_origin and delivery.under == .main and !delivery.pasted and input == .key_press) {
        // Ghostty can send Option-arrows as the same word-motion keys used by the composer.
        const alias: ?keymap.Key = switch (keypress.classify(input.key_press)) {
            .edit => |edit| switch (edit) {
                .word_left => .alt_left,
                .word_right => .alt_right,
                else => null,
            },
            else => null,
        };
        if (alias) |key| if (view.keys.get(key)) |action| return .{ .action = action };
    }
    return switch (keypress.selectEvent(view.keys, input, delivery.pasted)) {
        .action => |action| .{ .action = action },
        .enter => .enter,
        .left => .left,
        else => .ignored,
    };
}

fn appPresence(raw: *anyopaque, ctx: *vxfw.EventContext, over: bool) anyerror!void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (!over) self.app_sessions.forgetPosition();
    if (self.state.pointerOver() == over) return;
    const revision = self.state.revision();
    try self.appNext(ctx, try self.event(.{ .list_presence = .{ .at_ms = self.realMs(), .pointer_over = over } }));
    ctx.redraw = ctx.redraw or self.state.revision() != revision;
}

fn appScrolled(raw: *anyopaque, ctx: *vxfw.EventContext, top: u32, height: u32) anyerror!void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (self.search.presentation() != null) {
        _ = self.search.step(.{ .viewport = .{ .top = top, .height = height } });
        ctx.redraw = true;
        return;
    }
    if (!self.state.showsArchived()) return;
    try self.appNext(ctx, try self.event(.{ .viewport = .{ .first = top, .end = top + height } }));
    ctx.redraw = true;
}

fn appClick(raw: *anyopaque, ctx: *vxfw.EventContext, click: view.Click) anyerror!void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (click == .search) {
        // The button toggles: it opens search, and while search is open it closes it.
        if (self.search.presentation() != null) {
            try self.closeSearch(ctx);
            ctx.redraw = true;
            return;
        }
        self.openSearch();
        try self.root.focusSearch(ctx);
        ctx.redraw = true;
        return;
    }
    if (click == .search_result) {
        const effect = self.search.step(.{ .choose = click.search_result });
        if (effect.follow) self.app_sessions.followSelection();
        ctx.redraw = true;
        return;
    }
    const upgrade_admitted = if (self.app_session) |shown| (if (shown.frontend) |frontend| frontend.admitsUpgrade() else true) else true;
    try self.appNext(ctx, try self.event(.{ .clicked = .{ .target = click, .upgrade_admitted = upgrade_admitted, .at_ms = self.animationMs() } }));
    ctx.redraw = true;
}

fn appPointer(raw: *anyopaque, ctx: *vxfw.EventContext, held: GroupedList.Held) anyerror!void {
    const self: *Self = @ptrCast(@alignCast(raw));
    try self.carryPointer(ctx, .{ .over = held.over, .phase = switch (held.phase) {
        .held => .held,
        .released => .released,
    } });
}

fn appPointerFree(raw: *anyopaque, ctx: *vxfw.EventContext) anyerror!void {
    const self: *Self = @ptrCast(@alignCast(raw));
    try self.carryPointer(ctx, .{ .over = null, .phase = .free });
}

fn carryPointer(self: *Self, ctx: *vxfw.EventContext, value: view.Pointer) !void {
    if (!self.state.carrying()) return;
    const revision = self.state.revision();
    try self.appNext(ctx, try self.event(.{ .pointer = value }));
    ctx.redraw = ctx.redraw or self.state.revision() != revision or value.phase == .released;
}

fn appNext(self: *Self, ctx: *vxfw.EventContext, next: ?Next) !void {
    switch (next orelse return) {
        .leave => {
            self.root.closePresentations();
            ctx.quit = true;
        },
        .open_settings => try self.root.openSettings(ctx),
        .open_search => {
            self.openSearch();
            try self.root.focusSearch(ctx);
        },
        .choose_startup_model => |provider| {
            if (self.app_session) |attached| if (attached.frontend) |frontend| {
                if (frontend.isDraft()) return self.root.focusChat(ctx);
            };
            if (self.prospect != null) return self.openComposer(ctx, null);
            try self.root.openStartupModel(ctx, provider);
            askModels(self);
        },
        .focus_chat => try self.root.focusChat(ctx),
        .compose => |binding| {
            try self.root.showMain(ctx);
            if (self.root.session != null) {
                try self.root.focusChat(ctx);
            } else {
                try self.openComposer(ctx, binding);
            }
        },
        .new_session => {
            try self.root.showMain(ctx);
            try self.app_session.?.frontend.?.newSession(ctx);
        },

        .open => |opening| {
            const reference = opening.reference;
            try self.root.showMain(ctx);
            if (self.root.session != null) {
                try self.app_session.?.frontend.?.openPeer(ctx, &reference);
            } else {
                try self.openOrReturn(ctx, reference);
            }
            if (opening.browse) _ = try self.root.focusList(ctx);
        },
    }
}

fn frameDrawn(raw: *anyopaque) void {
    const self: *Self = @ptrCast(@alignCast(raw));
    self.frames_drawn += 1;
}

fn appListEntered(raw: *anyopaque) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    const next = try self.event(.list_entered);
    std.debug.assert(next == null);
}

fn openOrReturn(self: *Self, ctx: *vxfw.EventContext, reference: view.Reference) !void {
    self.opened = reference;
    self.ops.open(self, ctx) catch |err| {
        const back = self.follow.return_to orelse return self.endFailedOpen(ctx, reference, err);
        if (err != error.SessionNotFound) return self.endFailedOpen(ctx, reference, err);
        self.follow.return_to = null;
        try self.dropFailedOpen(ctx);
        self.opened = back;
        self.opening_notice = .quiet("That Session no longer exists.");
        defer self.opening_notice = null;
        self.ops.open(self, ctx) catch |reopen_err| return self.endFailedOpen(ctx, back, reopen_err);
    };
}

fn endFailedOpen(self: *Self, ctx: *vxfw.EventContext, reference: view.Reference, err: anyerror) void {
    if (self.app_session == null) self.app_session = .{ .session = reference, .frontend = null, .files = null, .ended = err };
    ctx.quit = true;
}

fn dropFailedOpen(self: *Self, ctx: *vxfw.EventContext) !void {
    if (self.root.session != null) try self.root.closeSession(ctx);
    if (self.app_session) |left| {
        self.app_session = null;
        self.disposeSession(left);
    }
}

fn confirmSession(self: *Self) !void {
    var origin: client.FailureOrigin = .local;
    var failure: ?protocol_reply.ReadFailure = null;
    const read: client.ReadContext = .{ .io = self.init.io, .origin = &origin, .cancellation = self.interrupted, .read_failure = &failure };
    self.hooks.confirm(self.init, read, self.options.store, &self.opened) catch |err| return if (err == error.SessionNotConfigured) error.SessionNotFound else err;
}

fn openSession(self: *Self, ctx: *vxfw.EventContext) !void {
    try self.ops.confirm(self);
    try self.attachSession(ctx, self.opened, null);
}

fn openComposer(self: *Self, ctx: *vxfw.EventContext, binding: ?view.Default) !void {
    if (self.prospect) |retained| return self.attachSession(ctx, null, retained.creation);
    const served = servedConnections(self);
    const selected = binding orelse if (served.len != 0)
        view.Default{ .provider = served.slice()[0], .model = .{} }
    else
        return error.HostModelUnavailable;
    const saved: preferences.Values = if (self.options.home.len == 0) .{} else try preferences.load(self.options.home);
    const remembered: ?preferences.LastChat = if (client.resolveClientPaths(self.init.io, self.options.store)) |paths| matched: {
        const last = saved.lastChat(paths.store_identity.slice()) orelse break :matched null;
        break :matched if (last.connection.eql(selected.provider) and last.model.eql(selected.model.slice())) last else null;
    } else |_| null;
    const creation: SessionFrontend.FirstCreation = .{
        .route = .{ .connection = selected.provider, .model = selected.model, .effort = if (remembered) |last| last.effort else null },
        .workspace = try protocol.Bounded(protocol.max_workspace_bytes).from(self.options.workspace),
        .preferences = .{ .reasoning_effort = if (remembered == null) saved.reasoning_effort else null, .permission_mode = saved.permission_mode },
    };
    try self.attachSession(ctx, null, creation);
}

fn servedConnections(raw: *anyopaque) connection_names.NameSet {
    const self: *Self = @ptrCast(@alignCast(raw));
    return self.state.served() orelse .{};
}

fn sessionCreated(raw: *anyopaque, created: SessionFrontend.Created) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    self.started = created.reference;
    self.opened = created.reference;
    if (self.app_session) |*attached| attached.session = created.reference;
    if (self.options.home.len != 0) try self.rememberConfirmed(.{
        .revision = created.defaults_revision,
        .accepted = .{ .store = created.store, .choice = created.route },
    });
    if (self.state.hasLeft()) return;
    const next = try self.event(.{ .composer_admitted = created.reference });
    std.debug.assert(next == null);
}

fn defaultsRevision(raw: *anyopaque) !u64 {
    const self: *Self = @ptrCast(@alignCast(raw));
    return (try preferences.load(self.options.home)).defaults_revision;
}

fn rememberConfirmed(self: *Self, confirmed: configure_outcome.Confirmed) !void {
    const failure: view.RememberChatFailure = settled: {
        const revision = confirmed.revision orelse break :settled .read;
        const choice = confirmed.accepted.choice;
        const remembered = preferences.rememberChat(self.options.home, revision, .{
            .store = confirmed.accepted.store,
            .connection = choice.connection,
            .model = choice.model,
            .effort = choice.effort,
        }, confirmed.default_effort) catch break :settled .publish;
        if (remembered) {
            const next = try self.event(.{ .defaults_saved = .{ .provider = choice.connection, .model = choice.model } });
            std.debug.assert(next == null);
        }
        return;
    };
    const next = try self.event(.{ .remember_chat_failed = failure });
    std.debug.assert(next == null);
}

fn keepProspect(raw: *anyopaque, creation: *const SessionFrontend.FirstCreation, draft: @import("SessionInput.zig").Snapshot, images: []const @import("SessionInput.zig").Image) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    const gpa = self.init.gpa;
    const retained = try @import("session_drafts.zig").Draft.copy(gpa, draft, images);
    if (self.prospect) |old| old.input.deinit(gpa);
    self.prospect = .{ .creation = creation.*, .input = retained };
}

fn showThumbnails(raw: *anyopaque, held: []const @import("composer_thumbnails.zig").Held) @import("composer_thumbnails.zig").Shown {
    const self: *Self = @ptrCast(@alignCast(raw));
    self.sweepDroppedImages();
    return self.thumbnails.reconcile(self.init.gpa, held, self.attention, StoredImages{ .overview = self });
}

/// Lets the next reconcile read again the held images whose bytes could not be read.
fn retryThumbnails(raw: *anyopaque) void {
    const self: *Self = @ptrCast(@alignCast(raw));
    self.thumbnails.clearUnread();
}

/// A history image's thumbnail by its digest, as the last reconcile left it.
fn historyThumbnail(raw: *anyopaque, digest: [32]u8) ?@import("vaxis").Image {
    const self: *Self = @ptrCast(@alignCast(raw));
    return self.thumbnails.lookup(digest);
}

/// Reads a held image's bytes from its file in the draft image store.
const StoredImages = struct {
    overview: *Self,

    pub fn read(self: StoredImages, gpa: std.mem.Allocator, digest: draft_image_store.Digest) ![]u8 {
        const store = self.overview.image_store orelse return error.NoDraftImageStore;
        return store.read(gpa, self.overview.init.io, digest);
    }
};

fn openImageStore(self: *Self) void {
    if (self.options.home.len == 0) return;
    const io = self.init.io;
    const handed = if (self.options.restoration) |value| value.image_store else null;
    const store = (if (handed) |held| draft_image_store.Store.inherit(io, self.options.home, held.owner, held.fd) else draft_image_store.Store.open(io, self.options.home)) catch |err| {
        std.log.warn("opening the draft image store: {}", .{err});
        return;
    };
    const directory = store.path(io, &self.image_directory) catch |err| {
        std.log.warn("naming the draft image store: {}", .{err});
        store.remove(io) catch {};
        return;
    };
    self.image_directory_len = directory.len;
    self.image_store = store;
}

/// Keeps a pasted image's bytes in the store under its digest, first deleting images no draft holds any more.
fn keepImage(raw: *anyopaque, image: @import("SessionInput.zig").Image, bytes: []const u8) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    const store = self.image_store orelse return error.NoDraftImageStore;
    self.sweepImages();
    try store.put(self.init.io, image.digest(), bytes);
}

/// Sweeps the store once the open chat's input holds fewer images than at the last draw: one was removed or sent.
fn sweepDroppedImages(self: *Self) void {
    const held = self.openHeldImages();
    const count = held[0].len + held[1].len;
    defer self.images_held = count;
    if (count < self.images_held) self.sweepImages();
}

/// The draft image store for a chat's history reads to write shown images into.
fn storedImageStore(raw: *anyopaque) ?draft_image_store.Store {
    const self: *Self = @ptrCast(@alignCast(raw));
    return self.image_store;
}

fn openHeldImages(self: *const Self) [2][]const @import("SessionInput.zig").Image {
    const left = self.app_session orelse return .{ &.{}, &.{} };
    const frontend = left.frontend orelse return .{ &.{}, &.{} };
    return frontend.input.heldImages();
}

/// Deletes every stored image that neither the open chat's input, a parked draft nor the new chat's draft holds.
fn sweepImages(self: *Self) void {
    const store = self.image_store orelse return;
    const gpa = self.init.gpa;
    var live: std.ArrayList(draft_image_store.Digest) = .empty;
    defer live.deinit(gpa);
    collect: {
        for (self.openHeldImages()) |images| for (images) |image| live.append(gpa, image.digest()) catch break :collect;
        if (self.app_session) |left| if (left.frontend) |frontend| {
            var history = frontend.heldHistoryImages();
            while (history.next()) |image| live.append(gpa, image.digest) catch break :collect;
        };
        var drafts = self.session_drafts.iterator();
        while (drafts.next()) |entry| for (entry.images) |image| live.append(gpa, image.digest()) catch break :collect;
        if (self.prospect) |*retained| for (retained.input.images.slice()) |image| live.append(gpa, image.digest()) catch break :collect;
        store.sweep(self.init.io, live.items) catch |err| std.log.warn("sweeping the draft image store: {}", .{err});
    }
}

fn closeImageStore(self: *Self) void {
    const store = self.image_store orelse return;
    self.image_store = null;
    if (self.image_store_handed) return;
    store.remove(self.init.io) catch |err| std.log.warn("removing the draft image store: {}", .{err});
}

fn attachSession(self: *Self, ctx: *vxfw.EventContext, reference: ?view.Reference, creation: ?SessionFrontend.FirstCreation) !void {
    const screen = self.session_screen;
    if (!self.screen_fresh) {
        screen.deinit();
        self.screen_ready = false;
        try self.initScreen(screen);
    }
    self.screen_fresh = false;
    var opened: [7]std.Io.File = undefined;
    var count: usize = 0;
    errdefer for (opened[0..count]) |file| file.close(self.init.io);
    for (&opened) |*file| {
        file.* = try self.hooks.scratch(self.init);
        count += 1;
    }
    const files: SessionFrontend.Files = .{ .scratch = opened[0], .action = opened[1], .inspection = opened[2], .details = opened[3], .actions = opened[4..6].*, .parts = opened[6] };
    const frontend = try self.init.gpa.create(SessionFrontend);
    const lender: SessionFrontend.Lender = .{ .context = self, .image_directory = self.image_directory[0..self.image_directory_len], .image_store = storedImageStore, .step = conversed, .service = service, .line = conversationLine, .observed = observed, .upgrade = upgradeValue, .archive_state = archiveState, .configure_keys = configureKeys, .configure_latest = configureLatest, .models = modelsSnapshot, .ask_models = askModels, .chat_reads = chatReads, .take_chat_read = takeChatRead };
    frontend.begin(self.init, self.options.store, if (reference != null) &self.opened else "", self.options.directory, files, self.hooks.command, self.hooks.requests, self.hooks.status, screen, self.interrupted, lender);
    frontend.reader.on_complete = .{ .context = &self.reader_wake, .notify = notifyReader };
    if (creation) |draft| {
        frontend.openDraft(draft, if (self.prospect) |retained| retained.input else null);
        self.prospect = null;
        askModels(self);
    }
    const child = frontend.attach(.{ .configure = self.hooks.configure, .drafts = &self.session_drafts, .caps = &self.caps, .root = .of(&self.root), .context = self, .leave = appSessionLeft, .copy = appCopy, .on_open = appSessionFollow, .created = sessionCreated, .defaults_revision = if (self.options.home.len != 0) defaultsRevision else null, .connections = servedConnections, .keep_prospect = keepProspect, .keep_image = keepImage, .thumbnails = showThumbnails, .thumbnails_retry = retryThumbnails, .thumbnail_at = historyThumbnail, .notice = self.opening_notice, .host = .{ .context = self, .held = hostHeld, .lost = hostLost, .startable = hostStartable, .start = requestHostStart, .notice = hostNotice } });
    self.app_session = .{ .session = reference orelse @splat(0), .frontend = frontend, .files = files, .ended = .detached };
    if (reference) |ref| if (self.search.step(.{ .arrived = ref }).target) |target| {
        self.follow.return_to = null;
        frontend.revealActivity(.{ .position = target.position, .ordinal = target.ordinal });
    };
    count = 0;
    if (reference) |ref| _ = try self.event(.{ .conversation = ref });
    try self.root.openSession(ctx, child, frontend.keyOwner());
    if (self.search.presentation() != null and self.root.size.width >= Root.split_at) try self.root.focusSearch(ctx);
}

fn appSessionLeft(raw: *anyopaque, ctx: *vxfw.EventContext, outcome: SessionFrontend.Outcome) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    _ = self.thumbnails.reconcile(self.init.gpa, &.{}, self.attention, StoredImages{ .overview = self });
    const left = &self.app_session.?;
    const from: ?view.Reference = if (left.frontend.?.isDraft()) null else left.session;
    if (from == null) if (self.prospect) |retained| {
        if (retained.input.snapshot.bytes.len == 0 and retained.input.images.slice().len == 0 and retained.input.snapshot.rejected == null) {
            retained.input.deinit(self.init.gpa);
            self.prospect = null;
        }
    };
    left.ended = outcome;
    if (outcome == .returned or outcome == .new_session) switch (left.frontend.?.back(view.canHoldSend(&self.state))) {
        .ended => |ended| left.ended = ended,
        .overview => |recovery| {
            if (recovery != .none) _ = try self.event(.{ .unconfirmed = .{ .reference = left.session, .recovery = recovery } });
            try self.retired.append(self.init.gpa, .{ .left = left.*, .frame = self.frames_drawn });
            self.app_session = null;
            _ = try self.event(.{ .conversation = null });
            try self.root.closeSession(ctx);
            if (outcome == .new_session) {
                self.follow = .{};
                return self.appNext(ctx, try self.event(.{ .clicked = .{ .target = .new_session } }));
            }
            return self.followNext(ctx, from);
        },
    };
    ctx.quit = true;
}

fn appSessionFollow(raw: *anyopaque, _: *vxfw.EventContext, target: *const [session_id.bytes]u8) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    self.follow.pending = target.*;
}

fn followNext(self: *Self, ctx: *vxfw.EventContext, from: ?view.Reference) !void {
    if (self.follow.next(from)) |target| try self.appNext(ctx, try self.event(.{ .open = target }));
}

fn appCopy(raw: *anyopaque, file: std.Io.File, start: u64, length: u64) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    const bytes = try self.init.gpa.alloc(u8, @intCast(length));
    defer self.init.gpa.free(bytes);
    if (try file.readPositionalAll(self.init.io, bytes, start) != bytes.len) return error.TruncatedDisplayScratch;
    try self.attention.copy(self.init.gpa, bytes);
}

fn appReleaseWatch(self: *Self, ctx: *vxfw.EventContext) !void {
    const available = self.release_watch.poll(self.init, self.animationMs());
    if (!std.meta.eql(available, self.state.upgradeFacts().available)) {
        _ = try self.event(.{ .available_upgrade = available });
        ctx.redraw = true;
    }
}

fn appUpgrade(self: *Self, ctx: *vxfw.EventContext) !void {
    const job = &self.upgrade_job;
    if (!job.life.started() and try self.quiesceUpgrade() and self.conversationSettled()) job.begin(self.init, self.options.store) catch {};
    const done = job.life.started() and try job.advance();
    const stands = job.status();
    if (!std.meta.eql(stands, self.state.upgradeFacts().run.?)) {
        try self.appNext(ctx, try self.event(.{ .upgrade = stands }));
        ctx.redraw = true;
    }
    if (done) {
        const installed = job.relaunchBuild() != null;
        try self.keepUpgrade();
        if (installed) self.leaveForUpgrade(ctx, stands.ended.outcome);
    }
}

fn leaveForUpgrade(self: *Self, ctx: *vxfw.EventContext, outcome: session_upgrade.Outcome) void {
    if (self.relaunch_build == null) return;
    if (session_upgrade.relaunch(outcome, self.upgrade_guidance or self.pendingDepartureGuidance())) {
        ctx.quit = true;
    } else {
        self.init.gpa.free(self.relaunch_build.?);
        self.relaunch_build = null;
    }
}

noinline fn pendingDepartureGuidance(self: *const Self) bool {
    var bytes: [view.max_departure_bytes]u8 = undefined;
    var text = std.Io.Writer.fixed(&bytes);
    self.departureText(&text);
    if (text.buffered().len != 0) return true;
    if (self.app_session) |left| return if (left.frontend) |frontend| frontend.hasDepartureGuidance() else true;
    return false;
}

fn conversationSettled(self: *const Self) bool {
    const shown = self.app_session orelse return true;
    const frontend = shown.frontend orelse return true;
    return self.root.session == null or frontend.atRest();
}

fn keepUpgrade(self: *Self) !void {
    const job = &self.upgrade_job;
    if (!job.life.started()) return;
    self.upgrade_guidance = self.upgrade_guidance or job.hasWindowGuidance();
    if (self.relaunch_build) |build| self.init.gpa.free(build);
    self.relaunch_build = null;
    if (job.relaunchBuild()) |build| {
        self.relaunch_build = try self.init.gpa.dupe(u8, build);
        const stands = job.status();
        const line = upgrade_status.relaunchLine(stands, &self.relaunch_line, if (self.caps.unicode) .unicode else .ascii);
        self.relaunch_line_len = line.len;
    }
    if (job.reports()) {
        if (self.upgrade_report == null) self.upgrade_report = .init(self.init.gpa);
        try job.writeAfter(&self.upgrade_report.?.writer);
    }
    job.deinit();
}

fn disposeSession(self: *Self, left: Left) void {
    if (left.files) |files| {
        inline for (.{ "scratch", "action", "inspection", "details", "parts" }) |name| @field(files, name).close(self.init.io);
        for (files.actions) |file| file.close(self.init.io);
    }
    if (left.frontend) |frontend| {
        frontend.deinit();
        self.init.gpa.destroy(frontend);
    }
}

fn finishApp(self: *Self, ended: anyerror!void) !?Relaunch {
    const sign_in_ended = self.sign_in.stop();
    defer {
        for (self.retired.items) |retired| self.disposeSession(retired.left);
        self.retired.deinit(self.init.gpa);
        self.retired = .empty;
    }
    self.upgrade_job.settle();
    self.release_watch.settle();
    const kept = self.keepUpgrade();
    self.worker.cancel();
    const completed: anyerror!?Next = if (self.event(.leave)) |_| self.complete() else |err| err;
    const search_ended: anyerror!void = if (self.search_worker) |*worker| result: {
        if (worker.task.thread == null) break :result {};
        const result = worker.join();
        _ = result.outcome catch |err| {
            if (err == error.CanonicalStoreFailure) break :result err;
            break :result {};
        };
        break :result {};
    } else {};
    const answered: anyerror!?Next = if (search_ended) |_| completed else |err| err;
    const saved = self.flushSaves();
    var left = self.app_session;
    self.app_session = null;
    defer if (left) |held| self.disposeSession(held);
    var departure: ?SessionFrontend.Departure = null;
    if (left) |*held| {
        ended catch |err| {
            held.ended = err;
        };
        if (answered) |_| {} else |err| {
            held.ended = err;
        }
        saved catch |err| {
            held.ended = err;
        };
        kept catch |err| {
            held.ended = err;
        };
        sign_in_ended catch |err| {
            held.ended = err;
        };
        if (held.frontend) |frontend| {
            departure = frontend.settleDeparture(held.ended, {});
            if (held.session[0] == 0 and !frontend.isDraft()) held.session = self.opened;
        }
    }
    return self.finishDeparture(ended, answered, saved, kept, sign_in_ended, left, departure);
}

noinline fn finishDeparture(self: *Self, ended: anyerror!void, answered: anyerror!?Next, saved: anyerror!void, kept: anyerror!void, sign_in_ended: anyerror!void, left: ?Left, departure: ?SessionFrontend.Departure) !?Relaunch {
    var bytes: [view.max_departure_bytes]u8 = undefined;
    var text = std.Io.Writer.fixed(&bytes);
    self.departureText(&text);
    const has_failure = std.meta.isError(ended) or std.meta.isError(answered) or std.meta.isError(saved) or std.meta.isError(kept) or std.meta.isError(sign_in_ended);
    const guidance = has_failure or self.upgrade_guidance or self.connection_failures.items.len != 0 or text.buffered().len != 0 or
        (if (departure) |value| value.has_guidance else left != null);
    const outcome: session_upgrade.Outcome = if (self.state.upgradeFacts().run) |stands| if (stands == .ended) stands.ended.outcome else .unchanged else .unchanged;
    if (session_upgrade.relaunch(outcome, guidance) and self.relaunch_build != null) {
        if (self.makeRelaunch(left)) |made| {
            var request = made;
            if (guidance) {
                self.departGuided(ended, answered, saved, kept, sign_in_ended, left, departure, text.buffered()) catch |err|
                    stderr.diagnostic("rui: leaving this window: {s}\n", .{@errorName(err)});
                request.departed = true;
            }
            return request;
        } else |_| {}
    }
    try self.departGuided(ended, answered, saved, kept, sign_in_ended, left, departure, text.buffered());
    return null;
}

noinline fn departGuided(self: *Self, ended: anyerror!void, answered: anyerror!?Next, saved: anyerror!void, kept: anyerror!void, sign_in_ended: anyerror!void, left: ?Left, departure: ?SessionFrontend.Departure, text: []const u8) !void {
    if (self.upgrade_report) |*report| _ = stderr.writeReceipt(report.written());
    _ = stderr.write(text);
    const reported = self.reportConnectionFailures();
    if (left) |held| {
        try self.leaveFinished(held, departure);
        return reported;
    }
    try reported;
    try sign_in_ended;
    TerminalApp.detached(self.options.store, null, null);
    try ended;
    _ = try answered;
    try saved;
    try kept;
}

fn reportConnectionFailures(self: *const Self) !void {
    if (self.connection_failures.items.len == 0) return;
    var bytes: [1024]u8 = undefined;
    var output = std.Io.File.stderr().writerStreaming(self.init.io, &bytes);
    try self.writeConnectionFailures(&output.interface);
    try output.interface.flush();
}

fn writeConnectionFailures(self: *const Self, writer: *std.Io.Writer) !void {
    for (self.connection_failures.items) |*failure| try failure.writeReport(writer);
}

fn makeRelaunch(self: *Self, left: ?Left) !Relaunch {
    const gpa = self.init.gpa;
    if (left) |held| if (held.frontend) |frontend| {
        try frontend.keepDraft();
    };
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const temporary = arena.allocator();
    var entries: std.ArrayList(handoff.Entry) = .empty;
    var drafts = self.session_drafts.iterator();
    var version: u8 = 1;
    while (drafts.next()) |entry| {
        if (entry.images.len != 0) version = 2;
        try entries.append(temporary, .{ .id = entry.id, .snapshot = entry.snapshot, .images = try imageNames(temporary, entry.images) });
    }
    const draft_open = if (left) |held| held.session[0] == 0 else false;
    const open: ?view.Reference = if (left) |held| if (draft_open) null else held.session else null;
    const prospect: ?handoff.Prospect = if (self.prospect) |*retained| .{
        .active = draft_open,
        .connection = retained.creation.route.connection.slice(),
        .model = retained.creation.route.model.slice(),
        .effort = retained.creation.route.effort,
        .workspace = retained.creation.workspace.slice(),
        .preferred_effort = retained.creation.preferences.reasoning_effort,
        .permission = retained.creation.preferences.permission_mode,
        .snapshot = retained.input.snapshot,
        .images = try imageNames(temporary, retained.input.images.slice()),
    } else null;
    // The relaunched TUI inherits the store still locked; without one, no draft holds an image.
    const image_store: ?handoff.ImageStore = if (self.image_store) |store| .{ .owner = &store.owner, .fd = store.descriptor() } else null;
    const bytes = try handoff.encode(gpa, .{
        .v = if (prospect != null) 3 else version,
        .store = self.options.store,
        .open = if (open) |*ref| ref else null,
        .overview = .{ .bytes = "", .cursor = 0 },
        .drafts = entries.items,
        .line = self.relaunch_line[0..self.relaunch_line_len],
        .prospect = prospect,
        .image_store = image_store,
    });
    errdefer gpa.free(bytes);
    const executable = try std.fmt.allocPrint(gpa, "{s}/bin/rui", .{self.relaunch_build.?});
    errdefer gpa.free(executable);
    const receipt = try gpa.dupe(u8, if (self.upgrade_report) |*report| report.written() else "");
    errdefer gpa.free(receipt);
    // Last, so a failure before it leaves the folder private to this TUI and deleted when it exits.
    if (self.image_store) |store| {
        try store.handOver();
        self.image_store_handed = true;
    }
    return .{ .executable = executable, .handoff = bytes, .receipt = receipt, .open = open };
}

fn restoreRelaunch(self: *Self) !void {
    const value = self.options.restoration orelse return;
    self.options.restoration = null;
    for (value.drafts) |entry| {
        var images = try self.restoreImages(entry.images);
        defer images.deinit();
        try self.session_drafts.putDraft(self.init.gpa, entry.id, entry.snapshot, images.slice());
    }
    if (value.prospect) |saved| {
        var images = try self.restoreImages(saved.images);
        defer images.deinit();
        const creation: SessionFrontend.FirstCreation = .{
            .route = .{
                .connection = view.Provider.parse(saved.connection) orelse return error.InvalidHandoffDraft,
                .model = try .from(saved.model),
                .effort = saved.effort,
            },
            .workspace = try .from(saved.workspace),
            .preferences = .{ .reasoning_effort = saved.preferred_effort, .permission_mode = saved.permission },
        };
        try keepProspect(self, &creation, saved.snapshot, images.slice());
        self.prospect.?.restore_open = saved.active;
    }
    if (value.open) |id| self.options.open = id[0..session_id.bytes].*;
}

fn imageNames(arena: std.mem.Allocator, images: []const @import("SessionInput.zig").Image) ![]const []const u8 {
    const names = try arena.alloc([]const u8, images.len);
    for (images, names) |image, *name| name.* = try arena.dupe(u8, &draft_image_store.fileName(image.digest()));
    return names;
}

/// Reads each handed-over image back from the inherited store; an image it no longer holds fails the restoration.
fn restoreImages(self: *Self, names: []const []const u8) !@import("SessionInput.zig").Images {
    const Input = @import("SessionInput.zig");
    if (names.len > Input.max_images) return error.InvalidHandoffDraft;
    if (names.len == 0) return .{};
    const store = self.image_store orelse return error.InvalidHandoffDraft;
    const read = try self.init.gpa.alloc(Input.Image, names.len);
    defer self.init.gpa.free(read);
    for (names, read) |name, *image| {
        const digest = handoff.parseDigest(name) orelse return error.InvalidHandoffDraft;
        const bytes = try store.read(self.init.gpa, self.init.io, digest);
        defer self.init.gpa.free(bytes);
        image.* = try Input.Image.validate(bytes);
        if (!std.mem.eql(u8, &image.digest(), &digest)) return error.InvalidHandoffDraft;
    }
    return Input.Images.of(read);
}

const SessionRows = struct {
    state: *const view.State,
    width: u16,
    caps: Caps,
    frame: u64,

    fn find(raw: *const anyopaque, target: view.Click) ?u32 {
        const self: *const SessionRows = @ptrCast(@alignCast(raw));
        return switch (target) {
            .open => |reference| if (view.lineOfReference(self.state, reference)) |line| @intCast(line) else null,
            .search_result => |choice| if (view.Lines.searchTarget(self.state, choice)) |line| @intCast(line) else null,
            else => null,
        };
    }

    fn count(raw: *const anyopaque, first: u32) u32 {
        const self: *const SessionRows = @ptrCast(@alignCast(raw));
        return @intCast(view.Lines.sessionsFrom(self.state, first));
    }

    fn edge(raw: *const anyopaque, side: @import("widgets/List.zig").List(view.Target).Edge, range: @import("widgets/List.zig").List(view.Target).Range, counts: @import("widgets/List.zig").List(view.Target).Counts, arena: std.mem.Allocator) std.mem.Allocator.Error!?@import("widgets/List.zig").List(view.Target).Marker {
        const self: *const SessionRows = @ptrCast(@alignCast(raw));
        const question_count = view.edgeAttention(self.state, if (side == .above) .above else .below, range.first, range.end);
        const more_count = if (side == .above) counts.above else counts.below;
        if (question_count == 0 and more_count == 0) return null;
        const arrow = if (self.caps.unicode) if (side == .above) "↑" else "↓" else if (side == .above) "^" else "v";
        if (question_count != 0) {
            const text = try std.fmt.allocPrint(arena, "{s} {d} needs you", .{ arrow, question_count });
            return .{ .line = try arena.dupe(vaxis.Segment, &.{.{ .text = text, .style = @import("widget_style.zig").of(self.caps, .{ .colour = .attention }) }}), .target = .next_question };
        }
        const text = try std.fmt.allocPrint(arena, "{s} {d} more", .{ arrow, more_count });
        return .{ .line = try arena.dupe(vaxis.Segment, &.{.{ .text = text, .style = @import("widget_style.zig").of(self.caps, .{ .colour = .quiet }) }}) };
    }

    fn row(raw: *const anyopaque, index: usize, arena: std.mem.Allocator) std.mem.Allocator.Error!GroupedList.Row {
        const self: *const SessionRows = @ptrCast(@alignCast(raw));
        const built = (try view.Lines.at(arena, self.state, index, self.width, self.caps, self.frame)).?;
        return .{ .segments = built.segments, .heading = built.heading, .target = built.target, .alternate_target = built.alternate };
    }
};

fn rich(ctx: vxfw.DrawContext, caps: Caps, segments: []const view.Segment) !vxfw.Widget {
    const spans = try @import("widget_style.zig").segments(ctx.arena, caps, segments, null);
    const text = try ctx.arena.create(vxfw.RichText);
    text.* = .{ .text = spans, .softwrap = false, .width_basis = .parent };
    return text.widget();
}

fn wantsFrame(self: *const Self) bool {
    return self.wantsFrameAt(self.animationMs());
}

fn wantsFrameAt(self: *const Self, awake_ms: u64) bool {
    if (!self.root.listVisible()) return false;
    return if (self.app_redraw_at) |at| awake_ms >= at else false;
}

fn animationMs(self: *const Self) u64 {
    if (self.animation_time_ms) |time| return time.*;
    const now = std.Io.Clock.awake.now(self.init.io).nanoseconds;
    return @intCast(@divFloor(@max(now, 0), std.time.ns_per_ms));
}

fn bottomWidget(self: *Self) vxfw.Widget {
    return .{ .userdata = self, .drawFn = drawBottom };
}

fn settingsWidget(self: *Self) vxfw.Widget {
    return .{ .userdata = self, .drawFn = drawSettings };
}

fn drawSettings(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *Self = @ptrCast(@alignCast(raw));
    const height = @min(ctx.max.height.?, view.layout(&self.state).settings.len());
    const drawn = try self.app_settings_line.widget().draw(ctx.withConstraints(.{}, .{ .width = ctx.max.width, .height = @min(height, 2) }));
    if (height <= drawn.size.height) return drawn;
    const children = try ctx.arena.alloc(vxfw.SubSurface, 1);
    children[0] = .{ .origin = .{ .row = 0, .col = 0 }, .surface = drawn };
    return .{ .widget = self.settingsWidget(), .size = .{ .width = drawn.size.width, .height = height }, .buffer = &.{}, .children = children };
}

fn drawBottom(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *Self = @ptrCast(@alignCast(raw));
    const footer = try ctx.arena.create(@import("widgets/Footer.zig"));
    footer.* = .{
        .left = "",
        .right = view.footerRight(&self.state),
        .notice = if (view.footerNotice(&self.state)) |notice| try @import("session_chrome.zig").noticeLine(ctx.arena, notice) else null,
        .style = @import("widget_style.zig").of(self.caps, .{ .colour = .quiet }),
    };
    if (self.state.noticeShown()) |notice| footer.right_style = @import("widget_style.zig").of(self.caps, .{ .colour = notice.colour });
    const notice = try view.noticeSegments(ctx.arena, &self.state, ctx.max.width.?, self.caps);
    var children: [3]vxfw.Widget = undefined;
    var count: usize = 0;
    if (notice) |text| {
        children[count] = try rich(ctx, self.caps, text);
        count += 1;
    }
    if (view.footerShown(&self.state)) {
        children[count] = footer.widget();
        count += 1;
    }
    children[count] = self.settingsWidget();
    const column: vxfw.BoundedColumn = .{ .after = children[0 .. count + 1] };
    var surface = try column.widget().draw(ctx);
    surface.widget = self.bottomWidget();
    return surface;
}

fn appDraw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *Self = @ptrCast(@alignCast(raw));
    return self.drawPart(ctx, .whole);
}

fn appListDraw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *Self = @ptrCast(@alignCast(raw));
    return self.drawPart(ctx, .list);
}

fn drawPart(self: *Self, ctx: vxfw.DrawContext, part: AppScreen.Overview.Part) std.mem.Allocator.Error!vxfw.Surface {
    const size = ctx.max.size();
    if (part == .whole) _ = try view.step(&self.state, .{ .launch_size = .{ .size = .{ .width = size.width, .height = size.height }, .wide = size.width >= Root.split_at } });
    self.attention.readCaps(&self.caps);
    const normal = @import("widget_style.zig").of(self.caps, .{});
    self.app_screen.style = normal;
    if (self.signInIsFirstRun() or (part == .whole and self.state.hidesOverview())) {
        const ground = try vxfw.Surface.init(ctx.cell_arena, self.widget(), size);
        @memset(ground.buffer, .{ .style = normal });
        return ground;
    }
    const host = if (part == .list) null else hostNotice(self);
    // The list is a card like the composer, beside a chat or alone: a closed box whose sides take a column each, with the
    // tabs on its top edge and Settings on its bottom edge. Its edge is indigo while the keyboard is in it, which is always
    // when no chat is open.
    const keys_here = self.root.session == null or self.root.input.listFocused() or self.root.input.onSettingsRow();
    const card: ?OverviewLines.Edge = if (size.width >= 2) .{ .lit = keys_here } else null;
    const inner: vxfw.Size = if (card != null) .{ .width = size.width - 2, .height = size.height } else size;
    _ = try view.step(&self.state, .{ .layout = .{
        .size = .{ .width = inner.width, .height = inner.height },
        .card = card != null,
        .host_line = host != null,
    } });
    const awake_ms = self.animationMs();
    const frame = awake_ms / view.spin_interval_ms;
    const rows = try ctx.arena.create(SessionRows);
    rows.* = .{ .state = &self.state, .width = @import("widgets/RowInset.zig").contentWidth(inner.width), .caps = self.caps, .frame = frame };
    self.app_sessions.present(.{
        .selected = if (view.Lines.highlighted(&self.state, self.root.input.listFocused() or self.root.session == null)) |line| @intCast(line) else null,
        .kept = self.root.session != null and !self.root.input.listFocused(),
        .rows = .{ .userdata = rows, .count = @intCast(view.listLength(&self.state)), .rowFn = SessionRows.row, .countFromFn = SessionRows.count, .findFn = SessionRows.find },
        .edges = .{ .userdata = rows, .lineFn = SessionRows.edge },
        .caps = self.caps,
        .on_press = .{ .userdata = self, .pressed = appClick },
        .on_pointer = .{ .userdata = self, .moved = appPointer },
    });
    self.app_settings_line.present(.{
        .selected = self.root.input.onSettingsRow() or (self.root.input.listFocused() and self.state.selection() == .settings),
        .memory = self.state.memoryShown(),
        .run = self.state.upgradeFacts().run,
        .available = self.state.upgradeFacts().available,
        .caps = self.caps,
        .edge = card,
    });
    self.app_screen.input = if (part == .whole) self.bottomWidget() else self.settingsWidget();
    self.app_header.caps = self.caps;
    self.app_new_session.present(self.caps, card, self.search.presentation() != null and (self.root.session == null or self.root.input.listFocused()));
    const header = try ctx.arena.create(vxfw.BoundedColumn);
    const header_rows = [_]vxfw.Widget{ list_top_space.widget(), self.app_new_session.widget(), self.app_header.widget() };
    header.* = .{
        .before = try ctx.arena.dupe(vxfw.Widget, if (card != null) header_rows[1..] else &header_rows),
        .priority = .top,
    };
    self.app_screen.header = header.widget();
    defer {
        self.app_sessions.endFrame();
        self.app_screen.header = null;
        self.app_screen.host = null;
    }
    self.app_screen.host = host;
    self.app_header.drawn = false;
    var surface = try self.app_screen.drawPart(ctx.withConstraints(.{}, .{ .width = inner.width, .height = inner.height }), .whole);
    self.app_redraw_at = view.nextRedrawAt(&self.state, .{
        .first = self.app_sessions.shown.first,
        .end = self.app_sessions.shown.end,
        .header = self.app_header.drawn,
    }, self.caps, awake_ms);
    const owner = if (part == .list) self.listWidget() else self.widget();
    const edge = card orelse {
        surface.widget = owner;
        return surface;
    };
    // The box's corners and sides sit in the card's outer columns; the tabs and Settings rows draw its top and bottom edges.
    // The box carries the part's widget, so the inside gets the inert list widget and no event reaches the owner twice.
    surface.widget = self.listWidget();
    var boxed = try vxfw.Surface.init(ctx.cell_arena, owner, size);
    @memset(boxed.buffer, .{ .style = normal });
    @import("card_box.zig").box(boxed, self.caps, edge.lit);
    boxed.children = try ctx.arena.dupe(vxfw.SubSurface, &.{.{ .origin = .{ .row = 0, .col = 1 }, .surface = surface }});
    return boxed;
}

const app_empty: vxfw.Text = .{ .text = "" };
const list_top_space: vxfw.Text = .{ .text = " " };

fn failed(self: *const Self, err: anyerror, session: ?view.Reference) anyerror {
    return printFailure(err, self.options.store, session, self.started);
}

pub fn printFailure(err: anyerror, store: []const u8, session: ?view.Reference, started: ?view.Reference) anyerror {
    var bytes: [4 * (protocol.max_store_bytes + protocol.max_session_bytes) + 384]u8 = undefined;
    var notice = std.Io.Writer.fixed(&bytes);
    write: {
        if (err == error.InvalidTemporaryDirectory)
            notice.writeAll(if (session == null) "rui: Fix or unset TMPDIR before opening the overview.\n" else "rui: Fix or unset TMPDIR before resuming.\n") catch break :write;
        const reference = session orelse break :write;
        if (started) |start| if (std.mem.eql(u8, &start, &reference)) {
            notice.print("\nrui: Created {s}.\n", .{&reference}) catch break :write;
        };
        notice.writeAll("\nResume: rui session resume --store ") catch break :write;
        TerminalText.writeShellWord(&notice, store) catch break :write;
        TerminalText.writeShellSession(&notice, &reference, true) catch break :write;
        notice.writeByte('\n') catch break :write;
    }
    _ = stderr.write(notice.buffered());
    return err;
}

fn create(init: std.process.Init, options: Options, hooks: Hooks, ops: Operations, interrupted: *client.Cancellation) !*Self {
    const self = try init.gpa.create(Self);
    errdefer init.gpa.destroy(self);
    self.* = .{
        .init = init,
        .memory_override = process_memory.testOverride(init.environ_map.get("RUI_TEST_MEMORY_BYTES")),
        .options = options,
        .hooks = hooks,
        .ops = ops,
        .state = undefined,
        .caps = terminal.Environment.read(init.environ_map).caps(),
        .interrupted = interrupted,
    };
    self.root = .{ .settings_control = self.app_settings_line.widget(), .settings_activate = OverviewLines.Settings.activate, .main_presentation = .{ .context = self, .close = closeMainPresentation }, .presentation_hold = .{ .context = self, .held = holdInitialPresentation }, .pointer_free = .{ .context = self, .free = appPointerFree }, .list_entered = .{ .context = self, .entered = appListEntered }, .frame_drawn = .{ .context = self, .drawn = frameDrawn }, .overview = self.widget(), .overview_keys = .{ .context = self, .take = appKey }, .search = &self.search, .list = self.listWidget(), .settings_page = .{ .backend = self.settingsBackend(), .version = @import("build_identity.zig").version() }, .input = .{ .area = .list, .layer = if (options.sign_in) .{ .sign_in = .{ .over = .main } } else .main } };
    if (init.environ_map.get("RUI_TEST_SETTLE") != null) self.root.settle = .{ .context = self, .report = reportSettled };
    self.sign_in = .{ .init = init, .activate = hooks.activate, .ready = hooks.ready, .scratch = hooks.scratch, .userdata = self, .on_done = signedIn, .on_close = closeSignIn, .caps = &self.caps };
    try self.sign_in.open(options.selectors, options.store);
    self.root.sign_in = self.sign_in.widget();
    self.app_screen = .{ .content = &self.app_sessions, .input = self.bottomWidget(), .userdata = self, .on_event = appEvent };
    self.app_header = .{ .state = &self.state };
    self.app_new_session = .{ .state = &self.state, .userdata = self, .on_click = appClick, .on_pointer = .{ .userdata = self, .moved = appPointer } };
    self.app_settings_line = .{ .props = .{ .caps = self.caps }, .userdata = self, .on_click = appClick };
    self.app_sessions.present(.{ .caps = self.caps, .on_press = .{ .userdata = self, .pressed = appClick }, .on_pointer = .{ .userdata = self, .moved = appPointer } });
    self.app_sessions.on_presence = .{ .userdata = self, .changed = appPresence };
    try self.state.init(init.gpa, .{ .cwd = options.workspace, .home = options.home, .login_at = options.login_at, .default = .of(options.provider, options.model) });
    errdefer self.state.deinit();
    self.state.search = &self.search;
    if (options.launch) |launch| self.host.apply(.{ .launched = launch });
    return self;
}

fn closeMainPresentation(raw: *anyopaque) void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (self.app_session) |left| if (left.frontend) |frontend| frontend.closePresentation();
}

fn openSignIn(self: *Self, ctx: *vxfw.EventContext) !void {
    if (self.sign_in.task.thread != null) return;
    if (!view.admitsDefaultsEdit(&self.state) or self.defaultsSave() == .pending) return error.DefaultsUnavailable;
    var intent = self.options.selectors;
    intent.store = self.options.store;
    try self.sign_in.open(intent, self.options.store);
    try self.root.openSignIn(ctx);
}

fn listVisible(raw: *anyopaque) bool {
    const self: *Self = @ptrCast(@alignCast(raw));
    return self.root.listVisible();
}

fn signInIsFirstRun(self: *const Self) bool {
    return self.root.input.signInOpen() and !self.root.input.settingsOpen() and self.state.defaultChoice() == null;
}

fn closeSignIn(raw: *anyopaque, ctx: *vxfw.EventContext) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (self.signInIsFirstRun()) return;
    try self.root.closeSignIn(ctx);
}

fn signedIn(raw: *anyopaque, ctx: *vxfw.EventContext, activation: SignIn.Activation) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    const first_run = self.signInIsFirstRun();
    if (!std.mem.eql(u8, self.options.store, activation.store.slice())) {
        std.debug.assert(self.worker.thread == null);
        self.signed_in_store = activation.store;
        self.options.store = self.signed_in_store.slice();
    }
    try self.appNext(ctx, try self.event(.{ .signed_in = .{
        .at_s = self.realMs() / 1000,
        .binding = view.Default.of(activation.binding.provider.slice(), activation.binding.model.slice()),
        .default_failed = activation.default_failed,
    } }));
    try self.root.signedIn(ctx);
    if (first_run) _ = try self.event(.{ .presentation_start = self.animationMs() });
    if (self.root.session == null) try ctx.requestFocus(self.widget());
}

pub fn saveDefaults(self: *Self, edit: preferences.Edit) !void {
    if (!view.admitsDefaultsEdit(&self.state) or self.defaultsSave() == .pending or self.commands.full()) return error.DefaultsUnavailable;
    const owned = try DefaultsEdit.init(self.init.gpa, edit);
    self.queue(.{ .defaults = owned });
}

/// The queued or running Command of this kind, if any.
fn queuedOrRunning(self: *const Self, kind: Commands.Kind) ?Job {
    if (self.worker.thread != null and self.job == kind) return self.job;
    for (self.commands.queued()) |job| if (job == kind) return job;
    return null;
}

/// Pending while a save is queued or running; otherwise how the last one went.
fn defaultsSave(self: *const Self) AppSettings.SaveState {
    if (self.queuedOrRunning(.defaults) != null) return .pending;
    const written = self.defaults_written orelse return .idle;
    return if (written) .saved else .failed;
}

pub fn startUpgrade(self: *Self) !void {
    if (self.state.hasLeft()) return error.UpgradeUnavailable;
    if (self.app_session) |shown| if (shown.frontend) |frontend| {
        if (!frontend.admitsUpgrade()) return error.UpgradeUnavailable;
    };
    const next = try self.event(.start_upgrade);
    std.debug.assert(next == null);
}

fn settingsBackend(self: *Self) AppSettings.Backend {
    const Callbacks = struct {
        fn owner(raw: *anyopaque) *Self {
            return @ptrCast(@alignCast(raw));
        }
        fn read(raw: *anyopaque) !preferences.Values {
            return preferences.load(owner(raw).options.home);
        }
        fn pickStartupModel(raw: *anyopaque, ctx: *vxfw.EventContext, provider: view.Provider, id: []const u8) !void {
            const overview = owner(raw);
            const model = try protocol.Bounded(protocol.max_model_bytes).from(id);
            const next = try overview.event(.{ .startup_model_picked = .{ .provider = provider, .model = model } });
            try overview.root.showMain(ctx);
            try overview.appNext(ctx, next);
        }
        fn save(raw: *anyopaque, edit: preferences.Edit) !void {
            return owner(raw).saveDefaults(edit);
        }
        fn saveState(raw: *anyopaque) AppSettings.SaveState {
            return owner(raw).defaultsSave();
        }
        fn upgrade(raw: *anyopaque) !void {
            return owner(raw).startUpgrade();
        }
        fn run(raw: *anyopaque) ?upgrade_status.Run {
            return owner(raw).state.upgradeFacts().run;
        }
        fn available(raw: *anyopaque) ?upgrade_status.Version {
            return owner(raw).state.upgradeFacts().available;
        }
        fn signIn(raw: *anyopaque, ctx: *vxfw.EventContext) !void {
            try owner(raw).openSignIn(ctx);
        }
        fn caps(raw: *anyopaque) Caps {
            return owner(raw).caps;
        }
        fn seconds(raw: *anyopaque) u64 {
            return @intCast(@max(std.Io.Clock.real.now(owner(raw).init.io).toSeconds(), 0));
        }
        fn connections(raw: *anyopaque) ?AppSettings.ConnectionsSnapshot {
            return owner(raw).connections_seen;
        }
        fn askConnections(raw: *anyopaque) void {
            const overview = owner(raw);
            overview.queueHost(null);
            if (platform.resolveClientSelection(overview.options.store) == .mysql or overview.state.hasLeft() or overview.commands.full()) return;
            if (overview.worker.thread != null and overview.job == .saved_connections) return;
            if (overview.commands.holds(.saved_connections)) return;
            overview.queue(.saved_connections);
        }
        fn connectionDetail(raw: *anyopaque, request: AppSettings.DetailRequest) !void {
            const overview = owner(raw);
            if (overview.state.hasLeft() or overview.commands.full()) return error.ConnectionSettingsBusy;
            overview.queue(.{ .connection_detail = request });
        }
        fn editConnection(raw: *anyopaque, name: ConnectionName, change: ConnectionChange) !void {
            const overview = owner(raw);
            if (overview.state.hasLeft() or overview.commands.full()) return error.ConnectionSettingsBusy;
            // Reserve the recovery receipt before a write can stage a private key.
            try overview.connection_failures.ensureUnusedCapacity(overview.init.gpa, 1);
            const captured = try connection_editor.Request.capture(overview.init.gpa, name, change);
            overview.queue(.{ .connection_edit = .{ .request = captured, .kind = std.meta.activeTag(change) } });
        }
        fn checkDraftConnection(raw: *anyopaque, ticket: u64, name: ConnectionName, change: ConnectionChange) !void {
            const overview = owner(raw);
            if (overview.state.hasLeft() or overview.commands.full()) return error.ConnectionSettingsBusy;
            const captured = try connection_editor.Request.capture(overview.init.gpa, name, change);
            overview.queue(.{ .connection_check = .{ .ticket = ticket, .request = captured } });
        }
        fn cancelDraftConnectionCheck(raw: *anyopaque, ticket: u64) void {
            const overview = owner(raw);
            for (overview.commands.queued(), 0..) |job, index| {
                if (job != .connection_check or job.connection_check.ticket != ticket) continue;
                overview.commands.withdraw(index).deinit(overview.init.gpa);
                return;
            }
            if (overview.worker.thread != null and overview.job == .connection_check and overview.job.connection_check.ticket == ticket)
                overview.worker.cancel();
        }
        fn checkConnection(raw: *anyopaque, name: @import("connection.zig").Name) void {
            view.checkConnection(&owner(raw).state, name);
        }
        fn moveConnection(raw: *anyopaque, name: @import("connection.zig").Name, direction: @import("connection_order.zig").Direction) void {
            const overview = owner(raw);
            if (overview.state.hasLeft() or overview.commands.full() or overview.queuedOrRunning(.move) != null) return;
            overview.queue(.{ .move = .{ .name = name, .direction = direction } });
        }
        fn restartHost(raw: *anyopaque) void {
            const overview = owner(raw);
            if (overview.state.hasLeft() or overview.commands.full() or overview.queuedOrRunning(.restart) != null) return;
            overview.queue(.restart);
        }
        fn restartOf(raw: *anyopaque) AppSettings.Restart {
            const overview = owner(raw);
            const shown: AppSettings.RestartView = if (overview.queuedOrRunning(.restart) != null) .running else if (overview.restarted) |category| .{ .done = category } else .idle;
            return .{ .view = shown, .words = overview.restart_words.slice() };
        }
        fn movedOf(raw: *anyopaque, name: @import("connection.zig").Name) ?@import("connections_panel.zig").Moved {
            const overview = owner(raw);
            if (overview.queuedOrRunning(.move)) |job| return if (job.move.name.eql(name)) .moving else null;
            const last = overview.last_move orelse return null;
            return if (last.name.eql(name)) last.what else null;
        }
        fn connectionCheck(raw: *anyopaque, name: @import("connection.zig").Name) Refresh.Check {
            return view.connectionCheck(&owner(raw).state, name);
        }
    };
    return .{ .context = self, .read = Callbacks.read, .save = Callbacks.save, .save_state = Callbacks.saveState, .upgrade = Callbacks.upgrade, .run = Callbacks.run, .available = Callbacks.available, .caps = Callbacks.caps, .models = modelsSnapshot, .pick_startup_model = Callbacks.pickStartupModel, .sign_in = Callbacks.signIn, .memory = memoryValue, .connections = Callbacks.connections, .ask_connections = Callbacks.askConnections, .edit_connections = if (platform.resolveClientSelection(self.options.store) == .directory) .{ .allocator = self.init.gpa, .detail = Callbacks.connectionDetail, .submit = Callbacks.editConnection, .check = .{ .submit = Callbacks.checkDraftConnection, .cancel = Callbacks.cancelDraftConnectionCheck } } else null, .check_connection = Callbacks.checkConnection, .check_of = Callbacks.connectionCheck, .move_connection = Callbacks.moveConnection, .moved_of = Callbacks.movedOf, .restart_host = Callbacks.restartHost, .restart_of = Callbacks.restartOf, .seconds = Callbacks.seconds };
}

fn destroy(self: *Self) void {
    if (self.search_worker) |*search_worker| search_worker.deinit();
    self.root.closeSettingsReference();
    self.connection_failures.deinit(self.init.gpa);
    self.sign_in.deinit();
    self.session_drafts.deinit(self.init.gpa);
    if (self.prospect) |retained| retained.input.deinit(self.init.gpa);
    self.closeImageStore();
    std.debug.assert(self.worker.thread == null);
    self.upgrade_job.deinit();
    self.release_watch.deinit();
    if (self.relaunch_build) |build| self.init.gpa.free(build);
    if (self.upgrade_report) |*report| report.deinit();
    self.job.deinit(self.init.gpa);
    for (self.commands.queued()) |job| job.deinit(self.init.gpa);
    self.closeLine();
    if (self.scratch) |file| file.close(self.init.io);
    self.state.deinit();
    self.answer.deinit(self.init.gpa);
    self.init.gpa.destroy(self);
}

const Ending = union(enum) { overview, conversation: Left };

const Next = union(enum) { leave, open: struct { reference: view.Reference, browse: bool = false }, open_settings, open_search, choose_startup_model: view.Provider, compose: ?view.Default, focus_chat, new_session };

fn event(self: *Self, value: view.Event) error{OutOfMemory}!?Next {
    return (try self.eventResult(value)).next;
}

const EventResult = struct { next: ?Next = null, intent_admission: view.IntentAdmission = .refused };

fn eventResult(self: *Self, value: view.Event) !EventResult {
    const held_host = self.state.holdsHost();
    const effects = try view.step(&self.state, value);
    if (held_host and !self.state.holdsHost()) {
        self.host.apply(.released);
        self.queueHost(null);
    }
    return self.runEffects(effects);
}

/// Runs what the view asked for: queues the reads and writes, and runs host_link's line effects.
fn runEffects(self: *Self, effects: view.Effects) !EventResult {
    if (effects.remember_chat) |remember| try self.rememberConfirmed(remember);
    return self.runQueued(effects);
}

/// The effects that only queue work or run a line effect, which cannot fail.
fn runQueued(self: *Self, effects: view.Effects) EventResult {
    var next: ?Next = null;
    for (effects.slice()) |effect| switch (effect) {
        .open_settings => next = .open_settings,
        .open_search => next = .open_search,
        .choose_startup_model => |provider| next = .{ .choose_startup_model = provider },
        .compose => |binding| next = .{ .compose = binding },
        .focus_chat => next = .focus_chat,
        .new_session => next = .new_session,
        .list => |request| {
            self.traversal = .init(request.since);
            self.traversal.archive = request.archive;
            self.walk_since = request.since != null;
            self.queue(.list);
        },
        .read_host => |ticket| self.queueHost(ticket),
        .link => |link| self.runLink(link),
        .read_first_lines => |reads| self.queue(.{ .lines = reads }),
        .read_archived => |read| self.queue(.{ .archived = read }),
        .stop => |reference| self.queue(.{ .stop = reference }),
        .stop_action => |request| self.queue(.{ .stop_action = request }),
        .cancel_upgrade => {
            self.upgrade_job.cancel();
        },
        .archive => |request| self.queue(.{ .archive = request }),
        .pin => |request| self.queue(.{ .pin = request }),
        .list_models => self.queue(.{ .models = .list }),
        .open => |reference| next = .{ .open = .{ .reference = reference, .browse = effects.browse_open } },
        .exit => return .{ .next = .leave, .intent_admission = effects.intent_admission },
    };
    self.sendStatuses();
    return .{ .next = next, .intent_admission = effects.intent_admission };
}

fn sendStatuses(self: *Self) void {
    if (self.state.hasLeft()) return;
    const out = self.attention;
    if (!self.state.statusesOwed()) return;
    if (!(preferences.load(self.options.home) catch preferences.Values{}).notifications) {
        if (self.state.statusesShown()) out.clear() catch return;
        self.state.statusesCleared();
        return;
    }
    var records = self.state.unsettledStatuses();
    while (records.next()) |record| {
        if (out.report(&record.reference, record.name, record.status) catch return) self.state.statusTaken(record.taken());
    }
}

/// Callers that a person drives check `commands.full()` first; the rest stay far below capacity.
fn queue(self: *Self, job: Job) void {
    self.commands.add(job) catch unreachable;
}

fn dispatch(self: *Self, jobs: enum { all, lent }) !void {
    const now = std.Io.Clock.Timestamp.now(self.init.io, .awake).raw.nanoseconds;
    const refresh = self.state.modelRefreshOpportunity(now, !self.commands.empty() or self.worker.thread != null);
    if (self.worker.thread != null) return;
    const next: Job = self.commands.next(jobs == .lent) orelse if (refresh) |value| .{ .models = .{ .refresh = value } } else return;
    self.job.deinit(self.init.gpa);
    self.job = next;
    self.worker.start(self.init.io, self, work) catch |err| {
        if (next == .connection_edit or next == .connection_detail or next == .saved_connections or next == .connection_check) {
            _ = try self.deliver(err);
            return;
        }
        if (std.meta.activeTag(next) != .start_host) return err;
        self.host.apply(.{ .worker_failed = err });
    };
}

fn work(raw: *anyopaque, task: *ClientTask) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    return self.runJob(task.readContext());
}

fn runJob(self: *Self, context: client.ReadContext) !void {
    const requests = context.requests();
    std.debug.assert(self.answer == .none);
    switch (self.job) {
        .host => self.answer = .{ .host = self.ops.host(self) },
        .dial => |dial| {
            self.answer = .{ .dialed = .{ .refused = .other } };
            self.answer.dialed = try self.ops.dial(self, requests, if (dial.instance) |*id| id else null);
        },
        .start_host => |start| {
            // A restore that failed says so instead of starting on the settings it could not replace.
            if (start.restore) self.ops.restore_settings(self) catch |err| {
                self.answer = .{ .start_host = .{ .launch = .{ .failed = .{ .kind = .restore_failed, .err = err } }, .read = self.ops.host(self) } };
                return;
            };
            const launch = self.ops.start_host(self);
            self.answer = .{ .start_host = .{ .launch = launch, .read = self.ops.host(self) } };
        },
        .list => {
            self.answer = .{ .page = undefined };
            if (try self.ops.list(self, requests, self.traversal.cursor, self.traversal.archive, &self.answer.page)) |failure| return failure.err();
        },
        .archived => |read| {
            self.answer = .{ .archived = undefined };
            if (try self.ops.window(self, requests, .{ .cursor = read.from, .rows = read.rows }, &self.answer.archived)) |failure| return failure.err();
        },
        .lines => |reads| {
            self.answer = .{ .lines = @splat(.{}) };
            for (reads.slice(), self.answer.lines[0..reads.len]) |read, *line| switch (try self.ops.first_line(self, requests, &read.reference, read.position, read.content, &line.bytes)) {
                .line => |text| {
                    line.result = .line;
                    line.len = text.len;
                },
                .failure => |failure| switch (failure.err()) {
                    error.HostInvocationFailed => line.result = .refused,
                    error.CanonicalStoreFailure => |err| return err,
                },
            };
        },
        .stop => |*reference| {
            self.answer = .{ .reply = .refused("stop_request_failed") };
            try self.ops.stop(self, requests, .{ .store = self.options.store, .session = reference }, &self.answer.reply);
        },
        .stop_action => |*request| {
            self.answer = .{ .reply = .refused("stop_request_failed") };
            try self.ops.stop_action(self, requests, .{ .store = self.options.store, .session = &request.reference, .action_id = request.action }, &self.answer.reply);
        },
        .pin => |*request| {
            self.answer = .{ .reply = .refused("pin_request_failed") };
            try self.ops.pin(self, requests, .{ .store = self.options.store, .session = &request.reference, .pinned = request.pinned }, &self.answer.reply);
        },
        .archive => |*request| {
            self.answer = .{ .reply = .refused("archive_request_failed") };
            try self.ops.archive(self, requests, .{ .store = self.options.store, .session = &request.reference, .archived = request.archived }, &self.answer.reply);
        },
        .models => |target| {
            const gpa = self.init.gpa;
            switch (try self.ops.models(self, requests, gpa, target)) {
                .ready => |body| self.answer = .{ .menu = .{ .value = body.menu } },
                .refresh => |reply| self.answer = .{ .model_refresh = reply },
            }
        },
        .defaults => |edit| {
            const readiness: preferences.Readinesses = .initFill(.configured);
            _ = try preferences.update(self.options.home, edit.edit, &readiness);
        },
        .restart => self.answer = .{ .restarted = try self.ops.restart(self, requests) },
        .saved_connections => self.answer = .{ .saved_connections = self.readSavedConnections() },
        .connection_detail => |request| {
            var failure: @import("start_report.zig").Failure = .init(.settings_invalid, "Host settings could not be read.");
            const detail = @import("host_start.zig").inspectSavedConnection(self.init, self.options.store, request.target.name, self.init.gpa, &failure);
            self.answer = .{ .connection_detail = if (detail) |found| .{ .found = found } else |err| .{ .failed = .of(err, failure) } };
        },
        .connection_check => |check| self.answer = .{ .connection_check = try check.request.check(self.init, self.options.store, context.cancellation.?) },
        .connection_edit => |edit| {
            const result = edit.request.execute(self.init, self.options.store);
            self.answer = .{ .connection_edit = .{ .result = result, .saved = self.readSavedConnections() } };
        },
        .move => |request| {
            var failure: @import("start_report.zig").Failure = undefined;
            self.answer = .{ .moved = try @import("host_start.zig").moveSavedConnection(self.init, self.options.store, request.name.slice(), request.direction, &failure) };
        },
    }
}

fn readSavedConnections(self: *const Self) ?SavedConnections {
    var failure: @import("start_report.zig").Failure = undefined;
    // The settings page displays its saved-list error independently of the running Host's status.
    return @import("host_start.zig").inspectSavedConnections(self.init, self.options.store, &failure) catch null;
}

fn flushSaves(self: *Self) !void {
    var origin: client.FailureOrigin = .local;
    const requests: client.ReadContext = .{ .io = self.init.io, .origin = &origin };
    var failure: ?anyerror = null;
    while (self.commands.nextSave()) |save| {
        self.job.deinit(self.init.gpa);
        self.job = save;
        _ = self.deliver(self.runJob(requests)) catch |err| {
            if (failure == null) failure = err;
        };
    }
    if (failure) |err| return err;
}

fn complete(self: *Self) !?Next {
    if (self.worker.thread == null) return null;
    const outcome = self.worker.join();
    const next = try self.deliver(outcome);
    outcome catch |err| if (err == error.CanonicalStoreFailure) return err;
    return next;
}

fn deliver(self: *Self, outcome: anyerror!void) !?Next {
    const answer = &self.answer;
    defer answer.deinit(self.init.gpa);
    switch (self.job) {
        .start_host => {
            outcome catch |err| {
                self.host.apply(.{ .worker_failed = err });
                return null;
            };
            const next = try self.takeHostRead(answer.start_host.read, null);
            self.host.apply(.{ .launched = answer.start_host.launch });
            return next;
        },
        .host => |ticket| return self.takeHostRead(answer.host, ticket),
        .dial => |dial| {
            const dialed: host_link.DialOutcome = if (outcome) |_| switch (answer.dialed) {
                .line => |line| blk: {
                    self.closeLine();
                    self.line = line;
                    self.line_ticket = dial.ticket;
                    break :blk .open;
                },
                .refused => |why| .{ .refused = why },
            } else |_| .unreachable_host;
            return self.event(.{ .link = .{ .dialed = .{ .ticket = dial.ticket, .outcome = dialed } } });
        },
        .list => {
            outcome catch return self.event(.{ .list = .failed });
            var rows: [view.max_page_rows]view.Listed = undefined;
            const page: view.Page = .of(&self.traversal, &answer.page, &rows, self.walk_since);
            if (page.answer == null) self.queue(.list);
            return self.event(.{ .list = .{ .page = page } });
        },
        .archived => |read| {
            outcome catch return self.event(.{ .archived = .{ .read = read, .page = null } });
            var rows: [session_list.max_window_rows]view.Listed = undefined;
            const page = view.ArchivedPage.of(&answer.archived, &rows);
            return self.event(.{ .archived = .{ .read = read, .page = page } });
        },
        .lines => |reads| for (reads.slice(), answer.lines[0..reads.len]) |read, *line| {
            const result: view.FirstLine = .{ .reference = read.reference, .admission = read.admission, .line = if (line.result == .line) line.bytes[0..line.len] else null, .unanswered = line.result == .unanswered };
            if (try self.event(.{ .first_line = result })) |next| return next;
        },
        .stop => |reference| return self.event(.{ .stop = .{ .reference = reference, .outcome = answer.reply.stop() } }),
        .stop_action => |request| {
            return self.event(.{ .stop_action = .{ .request = request, .outcome = answer.reply.stop() } });
        },
        .pin => |request| return self.event(.{ .pin = .{ .request = request, .outcome = switch (answer.reply.outcome) {
            .accepted => .accepted,
            .failed => .{ .failed = answer.reply.text.slice() },
            .unconfirmed => .{ .unconfirmed = answer.reply.text.slice() },
        } } }),
        .archive => |request| {
            const result = answer.reply.archive(request);
            if (self.app_session) |attached| if (attached.frontend) |frontend| frontend.archiveAnswered(result);
            return self.event(.{ .archive = result });
        },

        .models => |model_job| switch (model_job) {
            .list => {
                outcome catch |err| return self.event(.{ .models = .failed(err) });
                const menu = answer.menu.value;
                answer.* = .none;
                return self.event(.{ .models = .{ .menu = menu } });
            },
            .refresh => |issued| {
                const now = std.Io.Clock.Timestamp.now(self.init.io, .awake).raw.nanoseconds;
                const reply: ?view.ModelRefreshAnswer = if (outcome) |_| .{
                    .ticket = .{ .instance = answer.model_refresh.ticket.instance, .generation = answer.model_refresh.ticket.generation },
                    .status = answer.model_refresh.status,
                    .cause = answer.model_refresh.cause,
                    .menu = answer.model_refresh.menu,
                } else |_| null;
                answer.* = .none;
                return self.event(.{ .model_refresh = .{ .work = issued, .at_ns = now, .reply = reply } });
            },
        },
        .saved_connections => {
            self.root.updateConnections(.{ .saved = if (outcome) |_| answer.saved_connections else |_| null });
        },
        .connection_detail => |request| {
            self.root.updateConnections(.{ .detail = .{
                .request = request,
                .result = if (outcome) |_| answer.connection_detail else |err| .{ .failed = .{ .cause = err } },
            } });
        },
        .connection_check => |check| {
            check.request.clear();
            self.root.updateConnections(.{ .checked = .{ .ticket = check.ticket, .result = if (outcome) |_| answer.connection_check else |err| err } });
        },
        .connection_edit => |edit| {
            const result = if (outcome) |_| answer.connection_edit.result else |err| @as(connection_editor.Result, .{ .failed = .{ .cause = err } });
            if (outcome) |_| {
                self.root.updateConnections(.{ .saved = answer.connection_edit.saved });
            } else |_| {}
            if (result == .answered and result.answered == .failed) {
                self.connection_failures.appendAssumeCapacity(result.answered.failed);
            }
            self.root.updateConnections(.{ .edited = .{ .kind = edit.kind, .result = result } });
            if (self.state.hasLeft()) switch (result) {
                .failed => |problem| return problem.cause,
                .unconfirmed => |uncertain| return uncertain.original,
                .answered => |published| switch (published) {
                    .committed, .unchanged => {},
                    .conflict, .reserved => return error.ConnectionSettingsChanged,
                    .failed => |problem| return problem.cause,
                    .unconfirmed => |uncertain| return uncertain.cause,
                },
            };
        },
        .restart => {
            if (outcome) |_| {
                self.restart_words = answer.restarted.words;
                self.restarted = answer.restarted.category;
                // The Host that answered before the restart is gone; read the one that is there now.
                if (self.state.hasLeft()) {
                    if (answer.restarted.failure) |err| return err;
                } else self.queueHost(null);
            } else |err| {
                self.restart_words.set("could not restart the Host") catch unreachable;
                self.restarted = .failed;
                if (self.state.hasLeft()) return err;
            }
        },
        .move => |request| {
            const what: @import("connections_panel.zig").Moved = if (outcome) |_| switch (answer.moved) {
                .done => |done| switch (done) {
                    .moved => if (request.direction == .up) .up else .down,
                    .edge => if (request.direction == .up) .first else .last,
                    .absent => .absent,
                },
                .uncertain => .uncertain,
            } else |_| .failed;
            self.last_move = .{ .name = request.name, .what = what };
            // Leaving ends the screen that shows the row, so the terminal says what the saved order came to.
            if (self.state.hasLeft()) {
                if (outcome) |_| {
                    if (what == .uncertain) return error.SavedOrderUnconfirmed;
                } else |err| return err;
            }
        },
        .defaults => |change| {
            const written = if (outcome) |_| true else |err| preferences.failure(err).saved;
            const next = if (written) try self.event(.{ .defaults_saved = self.savedDefault(change.edit) }) else null;
            std.debug.assert(next == null);
            self.defaults_written = if (outcome) |_| true else |_| false;
            outcome catch |err| if (self.state.hasLeft()) return err;
        },
    }
    return null;
}

fn servedNames(connections: protocol.Connections) connection_names.NameSet {
    var served: connection_names.NameSet = .{};
    for (connections.slice()) |fact| {
        if (fact.route != .unserved) served.insert(fact.name) catch break;
    }
    return served;
}

fn savedDefault(self: *const Self, edit: preferences.Edit) ?view.Default {
    if (edit.provider == .keep and edit.model == .keep) return null;
    if (!self.options.selectors.needsPreferences() or self.options.home.len == 0) return null;
    var snapshot: new_session_selection.Snapshot = .{
        .intent = self.options.selectors,
        .defaults = preferences.load(self.options.home) catch return null,
    };
    snapshot.intent.provider = self.state.savedProvider(snapshot.intent.provider, if (snapshot.defaults.provider.len != 0) snapshot.defaults.provider.slice() else null);
    const served = self.state.served();
    var usable: provider_selection.Readinesses = if (served == null) .initFill(.configured) else .{};
    if (served) |names| for (names.slice()) |name| usable.set(name, .configured);
    const binding = (snapshot.resolve(&usable) catch return null) orelse return null;
    return view.Default.of(binding.provider.slice(), binding.model.slice());
}

fn listModels(self: *Self, requests: client.Requests, gpa: std.mem.Allocator, model_job: ModelWork) !ModelBody {
    const attempt, const ticket, const deadline = switch (model_job) {
        .list => {
            const bytes = try requests.modelList(self.options.store, gpa);
            defer gpa.free(bytes);
            return .{ .ready = .{ .menu = try model_picker.read(gpa, try protocol_reply.modelListProviders(bytes)) } };
        },
        .refresh => |issued| switch (issued) {
            .begin => |value| .{ value.attempt, @as(?client.ModelRefreshTicket, null), value.call_deadline },
            .observe => |value| .{ value.attempt, @as(?client.ModelRefreshTicket, .{ .instance = value.ticket.instance, .generation = value.ticket.generation }), value.call_deadline },
        },
    };
    return .{ .refresh = try requests.modelRefresh(self.options.store, gpa, attempt.name, ticket, deadline) };
}

fn realMs(self: *const Self) u64 {
    return @intCast(@max(std.Io.Clock.real.now(self.init.io).toMilliseconds(), 0));
}

fn conversed(raw: *anyopaque, kind: view.Kind, input: view.ConversationInput) !view.IntentAdmission {
    const self: *Self = @ptrCast(@alignCast(raw));
    errdefer self.lent_failed = true;
    const result = try self.eventResult(.{ .conversed = .{ .reference = self.opened, .work = kind, .input = input } });
    std.debug.assert(result.next == null);
    try self.dispatch(.lent);
    return result.intent_admission;
}

fn observed(raw: *anyopaque, read: session_list.Snapshot, opening: bool) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    errdefer self.lent_failed = true;
    const next = try self.event(.{ .observed = .{ .reference = self.opened, .read_version = read.read_version, .work = read.work, .opening = opening } });
    std.debug.assert(next == null);
}

fn service(raw: *anyopaque) !bool {
    const self: *Self = @ptrCast(@alignCast(raw));
    errdefer self.lent_failed = true;
    if (self.state.upgradeFacts().after == .blocked) return false;
    const now_ms = self.realMs();
    if (self.state.wakeAt()) |at| if (now_ms >= at) {
        _ = try self.event(.{ .tick = now_ms });
    };
    const answered = self.worker.thread != null and self.worker.completed();
    if (answered) {
        const next = try self.complete();
        std.debug.assert(next == null);
    }
    try self.dispatch(.lent);
    return answered;
}

fn quiesceUpgrade(self: *Self) !bool {
    if (self.search_worker) |*worker| {
        worker.cancel();
        if (worker.task.thread != null) return false;
    }
    if (self.worker.thread == null) try self.dispatch(.all);
    if (self.worker.thread != null) {
        switch (Commands.rule(self.job).class) {
            .read => self.worker.cancel(),
            .mutation, .committed => {},
        }
        if (self.worker.completed()) {
            if (try self.complete()) |next| switch (next) {
                .leave => return error.InteractiveInterrupted,
                .open => |opening| self.started = opening.reference,
                .open_settings, .open_search, .choose_startup_model, .compose, .focus_chat, .new_session => unreachable,
            };
        }
    }
    return self.worker.thread == null and self.commands.empty();
}

fn memoryValue(raw: *anyopaque) ?view.Memory {
    const self: *Self = @ptrCast(@alignCast(raw));
    return self.state.memoryShown();
}

fn modelsSnapshot(raw: *anyopaque) @import("model_choice.zig").Snapshot {
    const self: *Self = @ptrCast(@alignCast(raw));
    const shown = view.models(&self.state);
    return .{ .menu = shown.menu, .revision = shown.revision, .ready = shown.ready, .limited = shown.limited };
}

fn chatReads(raw: *anyopaque) view.ChatReads {
    const self: *Self = @ptrCast(@alignCast(raw));
    return self.state.chatReads();
}

fn takeChatRead(raw: *anyopaque) ?host_link.Ticket {
    const self: *Self = @ptrCast(@alignCast(raw));
    return self.state.takeChatRead();
}

fn askModels(raw: *anyopaque) void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (view.requestModels(&self.state)) self.queue(.{ .models = .list });
}

fn configureKeys(raw: *anyopaque, out_keys: *[view.max_requests]@import("configure_outcome.zig").Original) usize {
    const self: *Self = @ptrCast(@alignCast(raw));
    return view.unknownConfigureKeys(&self.state, self.opened, out_keys);
}

fn configureLatest(raw: *anyopaque) ?@import("configure_outcome.zig").Original {
    const self: *Self = @ptrCast(@alignCast(raw));
    return view.latestUnknownConfigure(&self.state, self.opened);
}

fn archiveState(raw: *anyopaque) @import("chat_info.zig").SaveState {
    const self: *Self = @ptrCast(@alignCast(raw));
    return switch (view.requestStatus(&self.state, .archive, self.opened) orelse return .idle) {
        .pending => .pending,
        .done => .saved,
        .failed, .unknown => .failed,
    };
}

fn upgradeValue(raw: *anyopaque) session_upgrade.Upgrade {
    const self: *Self = @ptrCast(@alignCast(raw));
    return self.state.upgradeFacts();
}

fn conversationLine(raw: *anyopaque, can_stop: bool) SessionFrontend.Lender.Said {
    const self: *Self = @ptrCast(@alignCast(raw));
    return view.conversation(&self.state, self.opened, can_stop);
}

fn departureText(self: *const Self, out: *std.Io.Writer) void {
    view.writeDeparture(&self.state, null, out) catch unreachable;
}

fn leaveFinished(self: *Self, left: Left, settled: ?SessionFrontend.Departure) !void {
    const session: ?[]const u8 = if (left.session[0] != 0) &left.session else null;
    const store = self.options.store;
    const outcome: anyerror!void = run: {
        const frontend = left.frontend orelse {
            _ = left.ended catch |err| break :run err;
            break :run {};
        };
        const departure = settled.?;
        frontend.writeDeparture(departure);
        const end = departure.end catch |err| {
            if (departure.failure_notice) TerminalApp.detached(store, session, departure.action);
            break :run err;
        };
        switch (end) {
            .detached, .interrupted => TerminalApp.detached(store, session, departure.action),
            .returned, .new_session => unreachable,
        }
    };
    return outcome catch |err| {
        if (self.lent_failed) return err;
        return self.failed(err, if (session != null) left.session else null);
    };
}

/// Applies a Host read. Only a read host_link asked for (`asked`) answers it, so a read already
/// under way when host_link asked cannot answer for a Host that changed since.
fn takeHostRead(self: *Self, read: HostRead, asked: ?host_link.Ticket) !?Next {
    self.host.apply(.{ .read = read.observation });
    self.connections_seen = read.connections;
    if (read.memory) |memory| _ = try self.event(.{ .memory = memory });
    if (try self.event(.{ .host = read.observation.facts() })) |next| return next;
    // host_link decides whether to start the Host, from what this read says.
    const ticket = asked orelse return null;
    return self.event(.{ .host_seen = .{
        .ticket = ticket,
        .seen = read.observation.restartSeen(),
        .instance = if (read.observation.facts()) |host| host.instance else null,
        .start_available = !self.hostStarting() and self.host.launchNext() != null,
    } });
}

/// Runs a line effect of host_link. A write that fails closes the line; the next tick says so.
fn runLink(self: *Self, effect: host_link.Effect) void {
    switch (effect) {
        .dial => |dial| {
            self.closeLine();
            self.queue(.{ .dial = .{ .ticket = dial.ticket, .instance = dial.instance } });
        },
        .send_watch => |watch| {
            const line = &(self.line orelse return);
            const sent = switch (watch) {
                .all => line.watch(.all, &.{}),
                .sessions => |ids| line.watch(.{ .sessions = ids.slice().len }, ids.slice()),
            };
            sent catch {
                self.line_lost = self.line_ticket;
                self.closeLine();
            };
        },
        .close_line => self.closeLine(),
        .start_host => self.queueHostStart(false),
        .reread, .read_host => unreachable,
    }
}

fn closeLine(self: *Self) void {
    if (self.line) |*line| line.close();
    self.line = null;
}

/// Reads what the line holds without waiting, once a frame, and hands each frame to the view.
fn pumpLine(self: *Self, ctx: *vxfw.EventContext) !void {
    if (self.line_lost) |ticket| {
        self.line_lost = null;
        try self.appNext(ctx, try self.event(.{ .link = .{ .closed = ticket } }));
    }
    const line = &(self.line orelse return);
    var fds: [1]std.c.pollfd = .{.{ .fd = line.fd(), .events = std.c.POLL.IN, .revents = 0 }};
    if (std.c.poll(&fds, 1, 0) <= 0) return;
    const ticket = self.line_ticket.?;
    const count = line.read() catch 0;
    if (count == 0) {
        self.closeLine();
        return self.appNext(ctx, try self.event(.{ .link = .{ .closed = ticket } }));
    }
    while (self.line) |*open| {
        const frame = (open.next() catch {
            self.closeLine();
            return self.appNext(ctx, try self.event(.{ .link = .{ .closed = ticket } }));
        }) orelse return;
        try self.appNext(ctx, try self.event(.{ .link = .{ .frame = .{ .ticket = ticket, .frame = frame } } }));
    }
}

fn dialLine(self: *Self, requests: client.Requests, instance: ?*const [16]u8) !Dialed {
    const paths = try client.resolveClientPaths(self.init.io, self.options.store);
    const until = std.Io.Clock.Timestamp.now(self.init.io, .awake).raw.nanoseconds + 2 * std.time.ns_per_s;
    return switch (try line_client.open(requests, until, paths.socket.slice(), instance, .interactive)) {
        .line => |line| .{ .line = line },
        .refused => |failure| .{ .refused = line_client.refusal(failure) },
    };
}

fn refuseLine(_: *Self, _: client.Requests, _: ?*const [16]u8) !Dialed {
    return .{ .refused = .no_line_route };
}

fn hostStarting(self: *const Self) bool {
    if (self.worker.thread != null and std.meta.activeTag(self.job) == .start_host) return true;
    return self.commands.holds(.start_host);
}

const HostState = enum {
    ready,
    stopped,
    paused,
    incompatible,
    unreadable,
    starting,

    fn line(self: HostState) struct { mark: marks.Mark, words: []const u8 } {
        return switch (self) {
            .ready => .{ .mark = .finished, .words = "Host ready" },
            .stopped => .{ .mark = .stopped, .words = "Host stopped" },
            .paused => .{ .mark = .stopped, .words = "Host paused" },
            .incompatible => .{ .mark = .stopped, .words = "Host is a different Rui version" },
            .unreadable => .{ .mark = .stopped, .words = "Host unreachable" },
            .starting => .{ .mark = .active, .words = "Host starting" },
        };
    }
};

fn hostState(self: *const Self) HostState {
    if (self.state.upgrading()) return .paused;
    if (self.hostStarting()) return .starting;
    return switch (self.host.observation) {
        .unread => .ready,
        .ready => |ready| if (ready.paused) .paused else .ready,
        .unavailable => .paused,
        .incompatible => .incompatible,
        .unreadable => .unreadable,
        .stopped => .stopped,
    };
}

fn hostHeld(raw: *anyopaque) bool {
    const self: *Self = @ptrCast(@alignCast(raw));
    return self.host.observation.held();
}

/// The line says "Host paused" at once, and host_link hears the loss now: it drops any line and
/// queues its probe. host_link alone reads the Host after a loss, so the read that can show it
/// stopped is the one that decides a restart: no `stopped` frame comes before the start. With
/// nothing watched (the Overview is left) or an Upgrade holding the Host, host_link stays as it is.
fn hostLost(raw: *anyopaque) void {
    const self: *Self = @ptrCast(@alignCast(raw));
    self.host.apply(.lost);
    var effects: view.Effects = .{};
    self.state.hostLost(&effects);
    const ran = self.runQueued(effects);
    std.debug.assert(ran.next == null);
}

/// Queues a Host read; one already queued (not yet started) folds this in and carries host_link's ticket.
fn queueHost(self: *Self, asked: ?host_link.Ticket) void {
    self.queue(.{ .host = asked });
}

fn hostNext(self: *const Self) ?HostLaunch.Next {
    return self.host.startable(self.state.holdsHost(), self.hostStarting());
}

fn queueHostStart(self: *Self, restore: bool) void {
    self.host.apply(.start_asked);
    self.queue(.{ .start_host = .{ .restore = restore } });
}

fn hostStartable(raw: *anyopaque) bool {
    const self: *Self = @ptrCast(@alignCast(raw));
    return self.hostNext() != null;
}

fn requestHostStart(raw: *anyopaque, ctx: *vxfw.EventContext) !bool {
    return requestStart(raw, ctx, false);
}

fn requestStart(raw: *anyopaque, ctx: *vxfw.EventContext, restore: bool) !bool {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (self.hostNext() == null) return false;
    try self.requestedHostStart(ctx, restore);
    return true;
}

fn requestedHostStart(self: *Self, ctx: *vxfw.EventContext, restore: bool) !void {
    self.queueHostStart(restore);
    try self.dispatch(if (self.root.session == null) .all else .lent);
    ctx.redraw = true;
}

fn hostNotice(raw: *anyopaque) ?vxfw.Widget {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (self.hostState() == .ready and self.host.launch == null) {
        self.app_host_hover.targets = &.{};
        return null;
    }
    return .{ .userdata = self, .drawFn = drawHostNotice, .eventHandler = hostNoticeEvent };
}

fn hostNoticeEvent(raw: *anyopaque, ctx: *vxfw.EventContext, input: vxfw.Event) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    try self.app_host_hover.handleEvent(ctx, input);
    if (input == .mouse and input.mouse.button == .left and input.mouse.type == .press) {
        for (self.app_host_hover.targets, 0..) |target, index| if (target.contains(input.mouse.col, input.mouse.row)) {
            // The restore tail is the second target.
            _ = try requestStart(raw, ctx, index == 1);
            break;
        };
        ctx.consumeEvent();
    }
}

fn drawHostNotice(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *Self = @ptrCast(@alignCast(raw));
    const state = self.hostState();
    const line = state.line();
    const detail: ?*const HostLaunch = if (self.state.holdsHost() or state == .incompatible or state == .unreadable) null else if (self.host.launch) |*launch| launch else null;
    const mark = marks.marks.get(if (detail != null and detail.?.* == .failed) .failed else line.mark);
    const key = if (self.hostNext()) |next| if (self.root.session != null) next.label() else @tagName(next) else "";
    const parts = .{ if (self.caps.unicode) mark.unicode else mark.ascii, line.words, if (key.len == 0) "" else " · ", key };
    const display_text = @import("display_text.zig");
    const max_width = ctx.max.width.?;
    // Restore shows only beside a retry that can start, for a refusal the applied document can answer.
    const restore = self.hostNext() != null and detail != null and detail.?.* == .failed and detail.?.failed.restore();
    const tail: []const u8 = if (restore) " · restore" else "";
    const reason = if (detail) |launch| try hostNoticeWords(ctx.arena, launch) else "";
    const short_words = if (detail != null and detail.?.* == .failed) detail.?.failed.words() else reason;
    // The widest line that fits: the Host's words give way first, then restore, so retry always stays.
    const candidates = [_]struct { notice: []const u8, tail: []const u8 }{
        .{ .notice = reason, .tail = tail },
        .{ .notice = short_words, .tail = tail },
        .{ .notice = "", .tail = tail },
        .{ .notice = short_words, .tail = "" },
        .{ .notice = "", .tail = "" },
    };
    var words: []const u8 = "";
    var restore_shown = false;
    // With no key to keep, the words stay and clip.
    for (candidates[0..if (key.len == 0) 2 else candidates.len]) |candidate| {
        words = try hostNoticeLine(ctx.arena, parts, candidate.notice, candidate.tail);
        restore_shown = candidate.tail.len != 0;
        if (display_text.width(words, .terminal) <= max_width) break;
    }
    // Inside the card the mark sits in the list's mark column when the whole line still fits; the words come first.
    const room = max_width -| display_text.width(words, .terminal);
    const inset: u16 = if (self.state.drawsCard() and room >= 3) 3 else 0;
    const text = try std.mem.concat(ctx.arena, u8, &.{ "   "[0..inset], words });
    const label: vxfw.Text = .{ .text = text, .softwrap = false, .style = @import("widget_style.zig").of(self.caps, .{ .colour = switch (mark.tone) {
        .ink => .ink,
        .normal => .normal,
        .quiet => .quiet,
        .attention => .attention,
        .failure => .failure,
    } }) };
    var surface = try label.widget().draw(ctx.withConstraints(.{}, .{ .width = ctx.max.width, .height = @min(1, ctx.max.height.?) }));
    const start = @min(inset, surface.size.width);
    // Retry takes the line up to the restore tail, which is a target of its own.
    const restore_col = if (restore_shown) start + display_text.width(words, .terminal) - display_text.width(tail, .terminal) else surface.size.width;
    const retry: Hover.Rect = .{ .row = 0, .col = start, .width = restore_col -| start, .height = surface.size.height };
    const restore_target: Hover.Rect = .{ .row = 0, .col = restore_col, .width = surface.size.width -| restore_col, .height = surface.size.height };
    const live = self.hostNext() != null and retry.width > 0 and surface.size.height > 0;
    const pair = [_]Hover.Rect{ retry, restore_target };
    self.app_host_hover.targets = if (live) try ctx.arena.dupe(Hover.Rect, pair[0..if (restore_shown) 2 else 1]) else &.{};
    for (self.app_host_hover.targets) |target| if (self.app_host_hover.contains(target)) {
        const hover = @import("widget_style.zig").of(self.caps, .{ .background = .hover });
        const from: usize = @intCast(target.col);
        for (surface.buffer[from..][0..target.width]) |*cell| cell.style = Hover.look(cell.style, hover);
    };
    surface.widget = hostNotice(self).?;
    return surface;
}

fn hostNoticeLine(arena: std.mem.Allocator, parts: anytype, notice: []const u8, tail: []const u8) std.mem.Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "{s} {s}{s}{s}{s}{s}{s}", .{ parts[0], parts[1], if (notice.len == 0) "" else " · ", notice, parts[2], parts[3], tail });
}

/// The failed start's words; a settings refusal shows the Host's own reason on one line.
fn hostNoticeWords(arena: std.mem.Allocator, launch: *const HostLaunch) std.mem.Allocator.Error![]const u8 {
    const failure = switch (launch.*) {
        .ready => return "",
        .failed => |*failure| failure,
    };
    const reason = failure.reason() orelse return failure.words();
    var line: std.ArrayList(u8) = try .initCapacity(arena, reason.len);
    var scalars = (std.unicode.Utf8View.init(reason) catch return failure.words()).iterator();
    while (scalars.nextCodepointSlice()) |scalar| {
        const control = TerminalText.isControl(std.unicode.utf8Decode(scalar) catch unreachable);
        line.appendSliceAssumeCapacity(if (control) " " else scalar);
    }
    return line.items;
}

fn startHost(self: *Self) HostLaunch {
    return self.hooks.start_host(self.init, self.options.store);
}

fn restoreSettings(self: *Self) anyerror!void {
    _ = try @import("host_start.zig").restoreApplied(self.init, self.options.store);
}

fn hostFacts(self: *Self) HostRead {
    const status = client.hostStatus(self.init.io, self.options.store);
    const seen: ?@TypeOf(status.ready) = if (status == .ready) status.ready else null;
    const observation: host_facts.Observation = switch (status) {
        .ready => |host| .{ .ready = .{
            .facts = .{ .instance = host.instance, .started_at = host.started_at, .slots = host.active_capacity, .slots_in_use = host.custody_occupied, .served = servedNames(host.capabilities.connections), .limited = @import("connection_limits.zig").limitedNames(host.capabilities.connections.slice(), @intCast(@max(std.Io.Clock.real.now(self.init.io).toSeconds(), 0))) },
            .paused = host.paused,
        } },
        .unavailable => .{ .stopped = platform.StoreLease.lastStop(self.init.io, self.options.store) },
        .owned_unavailable => .unavailable,
        .incompatible => .incompatible,
        .access_failure => .unreadable,
    };
    const connections: ?AppSettings.ConnectionsSnapshot = switch (observation) {
        .ready => if (seen) |host| .{ .facts = host.capabilities.connections, .now = @intCast(@max(std.Io.Clock.real.now(self.init.io).toSeconds(), 0)) } else null,
        else => null,
    };
    return .{ .observation = observation, .memory = self.liveMemory(if (observation.facts()) |host| host.started_at else null), .connections = connections };
}

fn liveMemory(self: *Self, host_started_at: ?u64) view.Memory {
    if (self.memory_override) |memory| return memory;
    if (host_started_at) |started_at| {
        if (self.host_process == null or self.host_process.?.started_at != started_at) {
            self.host_process = if (client.observeHostProcess(self.init.io, self.options.store, null)) |process|
                .{ .started_at = started_at, .pid = process.pid }
            else |_|
                null;
        }
    } else self.host_process = null;
    var processes: host_identity.Processes = .{};
    return process_memory.read(&processes, std.c.getpid(), if (self.host_process) |host| host.pid else null);
}

fn listPage(self: *Self, requests: client.Requests, cursor: protocol_reply.SessionListCursor, archive: protocol.SessionArchiveFilter, page: *protocol_reply.SessionListPage) !?protocol_reply.ReadFailure {
    const Sink = struct {
        io: std.Io,
        file: std.Io.File,
        at: u64 = 0,

        pub fn feed(sink: *@This(), bytes: []const u8) !void {
            try sink.file.writePositionalAll(sink.io, bytes, sink.at);
            sink.at += bytes.len;
        }
    };
    const file = self.scratch.?;
    var sink: Sink = .{ .io = self.init.io, .file = file };
    var buffer: client.ReplyBuffer = .{};
    const reply = try requests.listSessionsFiltered(self.options.store, null, archive, cursor, &sink, &buffer);
    switch (try protocol_reply.SessionListReply.decode(self.init.io, file, null, cursor, reply)) {
        .page => |value| page.* = value,
        .failure => |failure| return failure,
    }
    return null;
}

fn windowPage(self: *Self, requests: client.Requests, window: session_list.ArchivedWindow, page: *protocol_reply.ArchivedWindowPage) !?protocol_reply.ReadFailure {
    const Sink = struct {
        io: std.Io,
        file: std.Io.File,
        at: u64 = 0,

        pub fn feed(sink: *@This(), bytes: []const u8) !void {
            try sink.file.writePositionalAll(sink.io, bytes, sink.at);
            sink.at += bytes.len;
        }
    };
    const file = self.scratch.?;
    var sink: Sink = .{ .io = self.init.io, .file = file };
    var buffer: client.ReplyBuffer = .{};
    const reply = try requests.listArchivedWindow(self.options.store, window, &sink, &buffer);
    switch (try protocol_reply.ArchivedWindowReply.decode(self.init.io, file, window, reply)) {
        .page => |value| page.* = value,
        .failure => |failure| return failure,
    }
    return null;
}

fn firstLine(self: *Self, requests: client.Requests, session: []const u8, position: u64, value: content_value.Value, buffer: []u8) !protocol_reply.ActivityPrefixReply {
    return value_reads.firstLine(requests, self.options.store, session, position, value, self.scratch.?, buffer);
}

fn stopSession(self: *Self, requests: client.Requests, input: client.SessionStopInput, reply: *Reply) !void {
    const io = self.init.io;
    var captured = client.captureSessionStop(io, input, .{ .generated = self.options.directory }) catch |err| {
        reply.* = .refused(@errorName(err));
        return;
    };
    defer captured.close(io);
    var buffer: client.ReplyBuffer = .{};
    return reply.record(requests.sendCaptured(&captured, .{ .map = self.init.environ_map }, &buffer), captured.identity().key.slice());
}

fn stopAction(self: *Self, requests: client.Requests, input: client.ActionStopInput, reply: *Reply) !void {
    const io = self.init.io;
    var captured = client.captureActionStop(io, input, .{ .generated = self.options.directory }) catch |err| {
        reply.* = .refused(@errorName(err));
        return;
    };
    defer captured.close(io);
    var buffer: client.ReplyBuffer = .{};
    return reply.record(requests.sendCaptured(&captured, .{ .map = self.init.environ_map }, &buffer), captured.identity().key.slice());
}

fn archiveSession(self: *Self, requests: client.Requests, input: client.SessionArchiveInput, reply: *Reply) !void {
    const io = self.init.io;
    var captured = client.captureSessionArchive(io, input, .{ .generated = self.options.directory }) catch |err| {
        reply.* = .refused(@errorName(err));
        return;
    };
    defer captured.close(io);
    var buffer: client.ReplyBuffer = .{};
    return reply.record(requests.sendCaptured(&captured, .{ .map = self.init.environ_map }, &buffer), captured.identity().key.slice());
}

fn restartStore(self: *Self, requests: client.Requests) !Restarted {
    return host_restart_all.restartSelected(self.init, self.init.gpa, self.options.home, self.options.store, requests.cancellation);
}

fn pinSession(self: *Self, requests: client.Requests, input: client.SessionPinInput, reply: *Reply) !void {
    const io = self.init.io;
    var captured = client.captureSessionPin(io, input, .{ .generated = self.options.directory }) catch |err| {
        reply.* = .refused(@errorName(err));
        return;
    };
    defer captured.close(io);
    var buffer: client.ReplyBuffer = .{};
    return reply.record(requests.sendCaptured(&captured, .{ .map = self.init.environ_map }, &buffer), captured.identity().key.slice());
}

const test_now_s: u64 = 1_800_000_000;

const Seen = struct {
    hosts: usize = 0,
    lists: usize = 0,
    full_answers: bool = false,
    since: ?protocol.SinceToken = null,
    line: struct { session: view.Reference = @splat(0), position: u64 = 0 } = .{},
    stops: usize = 0,
    archives: usize = 0,
    archive_session: view.Reference = @splat(0),
    archive_requested: bool = true,
    pins: usize = 0,
    pin_session: view.Reference = @splat(0),
    pin_requested: bool = true,
    archive_filter: protocol.SessionArchiveFilter = .active,
    stopped: view.Reference = @splat(0),
    action_stops: usize = 0,
    stopped_action: u64 = 0,
    conversations: usize = 0,
    conversed: view.Reference = @splat(0),
    model_lists: usize = 0,
    listed: usize = 1,
    working: usize = listed_references.len,
    pinned: usize = 0,

    var now: Seen = .{};
};

fn fixtureWork(value: protocol.session_work.Work) protocol.session_work.Work {
    var served = value;
    const standing = protocol.session_work.standing(served.state, false);
    served.actions.stop = switch (standing) {
        .needs_you, .working, .queued => true,
        .failed, .done => false,
    };
    served.actions.decide = if (standing == .needs_you) served.first_action else null;
    return served;
}

fn fixtureSessionWork(value: protocol.session_work.Work) protocol.SessionWork {
    return .fromCore(fixtureWork(value));
}

const listed_references = [_][]const u8{ "k7m2qx", "b4n8wd", "p3c6tz", "h5r9vy", "m2j7fs" };

const fake_operations: Operations = .{
    .start_host = struct {
        fn start(_: *Self) HostLaunch {
            return .{ .failed = .{ .kind = .setup, .err = error.TestUnexpectedResult } };
        }
    }.start,
    .host = struct {
        fn host(_: *Self) HostRead {
            Seen.now.hosts += 1;
            return .{ .observation = .{ .ready = .{ .facts = .{ .instance = @splat(1), .started_at = test_now_s - 60, .slots = 4, .slots_in_use = 1 } } } };
        }
    }.host,
    .window = struct {
        fn window(_: *Self, _: client.Requests, _: session_list.ArchivedWindow, page: *protocol_reply.ArchivedWindowPage) !?protocol_reply.ReadFailure {
            page.* = .{ .since = .{ .instance = @splat(1), .generation = Seen.now.lists } };
            return null;
        }
    }.window,
    .list = struct {
        fn list(_: *Self, _: client.Requests, cursor: protocol_reply.SessionListCursor, archive: protocol.SessionArchiveFilter, page: *protocol_reply.SessionListPage) !?protocol_reply.ReadFailure {
            Seen.now.lists += 1;
            Seen.now.archive_filter = archive;
            Seen.now.since = cursor.since;
            const delta: protocol.ListDelta = if (cursor.since != null and !Seen.now.full_answers) .changed else .full;
            page.* = .{ .count = Seen.now.listed, .delta = delta, .since = .{ .instance = @splat(1), .generation = Seen.now.lists }, .next = null };
            for (page.rows[0..Seen.now.listed], listed_references[0..Seen.now.listed], 0..) |*row, reference, at| {
                const since = test_now_s - 10 - at;
                row.* = .{ .read_version = page.since, .work = fixtureSessionWork(.{ .state = if (at < Seen.now.working) .{ .working = .{ .since = since } } else .{ .idle = .{ .since = since } }, .turn = 1, .operation = 1 }) };
                row.reference.set(reference) catch unreachable;
                row.workspace.set("/work") catch unreachable;
                row.model.set("gpt-5.5") catch unreachable;
                row.first_message = .{ .position = 1, .admission = 4, .admitted_at = since, .sender = null, .content = .{ .value = .{ .text = .{ .length = 27, .digest = @splat(0) } } } };
                row.peers.from_person_at = since;
                row.pin_order = if (at < Seen.now.pinned) 7 else null;
            }
            return null;
        }
    }.list,
    .first_line = struct {
        fn firstLine(_: *Self, _: client.Requests, session: []const u8, position: u64, _: content_value.Value, buffer: []u8) !protocol_reply.ActivityPrefixReply {
            Seen.now.line = .{ .session = session[0..6].*, .position = position };
            const text = "Fix the flaky test\nand more";
            @memcpy(buffer[0..text.len], text);
            return .{ .line = buffer[0..text.len] };
        }
    }.firstLine,
    .stop = struct {
        fn stop(_: *Self, _: client.Requests, input: client.SessionStopInput, reply: *Reply) !void {
            Seen.now.stops += 1;
            Seen.now.stopped = input.session[0..6].*;
            reply.* = .{ .outcome = .accepted };
        }
    }.stop,
    .stop_action = struct {
        fn stop(_: *Self, _: client.Requests, input: client.ActionStopInput, reply: *Reply) !void {
            Seen.now.action_stops += 1;
            Seen.now.stopped = input.session[0..6].*;
            Seen.now.stopped_action = input.action_id;
            reply.* = .{ .outcome = .accepted };
        }
    }.stop,
    .archive = struct {
        fn archive(_: *Self, _: client.Requests, input: client.SessionArchiveInput, reply: *Reply) !void {
            Seen.now.archives += 1;
            Seen.now.archive_session = input.session[0..6].*;
            Seen.now.archive_requested = input.archived;
            reply.* = .{ .outcome = .accepted, .archive_pending = input.archived };
        }
    }.archive,
    .pin = struct {
        fn pin(_: *Self, _: client.Requests, input: client.SessionPinInput, reply: *Reply) !void {
            Seen.now.pins += 1;
            Seen.now.pin_session = input.session[0..6].*;
            Seen.now.pin_requested = input.pinned;
            reply.* = .{ .outcome = .accepted };
        }
    }.pin,
    .models = struct {
        fn models(_: *Self, _: client.Requests, gpa: std.mem.Allocator, _: ModelWork) !ModelBody {
            Seen.now.model_lists += 1;
            var reply: std.Io.Writer.Allocating = .init(gpa);
            errdefer reply.deinit();
            try reply.writer.writeAll(protocol.model_list_reply.head);
            try model_list.writeProviders(&reply.writer, model_catalog.shipped, &.{
                .{ .provider = provider_route.nameOf(.codex), .list = .{ .live = .{ .bytes = "gpt-5.5\ngpt-6-luna\n" } } },
                .{ .provider = provider_route.nameOf(.openai), .list = .{ .live = .{ .bytes = "gpt-5.5\ngpt-6-luna\nwhisper-1\n" } } },
            }, model_list.unrefused);
            try reply.writer.writeAll(protocol.model_list_reply.tail);
            const bytes = try reply.toOwnedSlice();
            defer gpa.free(bytes);
            return .{ .ready = .{ .menu = try model_picker.read(gpa, try protocol_reply.modelListProviders(bytes)) } };
        }
    }.models,
    .confirm = struct {
        fn confirm(_: *Self) !void {}
    }.confirm,
    .open = struct {
        fn open(self: *Self, _: *vxfw.EventContext) !void {
            Seen.now.conversations += 1;
            Seen.now.conversed = self.opened;
        }
    }.open,
};

const Shown = struct {
    arena: std.heap.ArenaAllocator,
    screen: vaxis.Screen,

    fn deinit(self: *Shown) void {
        self.arena.deinit();
    }

    fn line(self: *Shown, row: u16) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var col: u16 = 0;
        while (self.screen.readCell(col, row)) |cell| {
            try out.appendSlice(self.arena.allocator(), cell.char.grapheme);
            col += @max(1, cell.char.width);
        }
        return std.mem.trimEnd(u8, out.items, " ");
    }

    fn text(self: *Shown) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (0..self.screen.height) |row| {
            if (row != 0) try out.append(self.arena.allocator(), '\n');
            try out.appendSlice(self.arena.allocator(), try self.line(@intCast(row)));
        }
        return out.items;
    }

    fn expectLines(self: *Shown, first: u16, expected: []const []const u8) !void {
        for (expected, first..) |want, row| try std.testing.expectEqualStrings(want, try self.line(@intCast(row)));
    }

    fn cursor(self: *const Shown) ?vaxis.Screen.Cursor {
        return if (self.screen.cursor_vis) self.screen.cursor else null;
    }
};

/// Test support: the roster changed, so the view asks for it again now.
fn walkSoon(overview: *Self) !void {
    var effects: view.Effects = .{};
    overview.state.listSoon(&effects);
    _ = try overview.runEffects(effects);
}

const Rig = struct {
    environ: std.process.Environ.Map,
    init: std.process.Init = undefined,
    screen: *SessionScreen = undefined,
    overview: *Self = undefined,
    out: std.Io.Writer.Allocating = undefined,
    taken: [64 * 1024]u8 = undefined,
    attention: TerminalApp.Attention = undefined,
    last_focus: ?vxfw.Widget = null,

    fn open(options: Options, ops: Operations, interrupted: *client.Cancellation) !*Rig {
        Seen.now = .{};
        const rig = try std.testing.allocator.create(Rig);
        errdefer std.testing.allocator.destroy(rig);
        rig.* = .{ .environ = try std.testing.environ.createMap(std.testing.allocator) };
        errdefer rig.environ.deinit();
        rig.init.gpa = std.testing.allocator;
        rig.init.io = std.testing.io;
        rig.init.environ_map = &rig.environ;
        rig.screen = try std.testing.allocator.create(SessionScreen);
        errdefer std.testing.allocator.destroy(rig.screen);
        try rig.screen.init(std.testing.io, &rig.environ, true);
        errdefer rig.screen.deinit();
        rig.overview = try create(rig.init, options, .{ .scratch = scratch, .command = undefined, .requests = undefined, .status = undefined, .confirm = undefined, .start_host = undefined }, ops, interrupted);
        rig.overview.caps = .{ .depth = .none };
        rig.overview.session_screen = rig.screen;
        rig.out = .init(std.testing.allocator);
        rig.attention = .{ .vx = &rig.screen.vx, .out = &rig.out.writer };
        rig.overview.attention = &rig.attention;
        rig.overview.state.read_instance = @splat(1);
        _ = try view.step(&rig.overview.state, .{ .layout = .{ .size = .{ .width = 80, .height = 24 } } });
        return rig;
    }

    fn scratch(_: std.process.Init) !std.Io.File {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const file = try tmp.dir.createFile(std.testing.io, "composer", .{ .read = true });
        errdefer file.close(std.testing.io);
        try tmp.dir.deleteFile(std.testing.io, "composer");
        return file;
    }

    fn close(rig: *Rig) void {
        rig.overview.worker.cancel();
        if (rig.overview.worker.thread != null) rig.overview.worker.join() catch {};
        if (rig.overview.hooks.scratch == scratch) {
            if (rig.overview.app_session) |left| {
                if (left.frontend) |frontend| {
                    frontend.stop();
                    _ = frontend.settleDeparture(.detached, {});
                }
                rig.overview.disposeSession(left);
            }
            for (rig.overview.retired.items) |retired| rig.overview.disposeSession(retired.left);
            rig.overview.retired.deinit(std.testing.allocator);
        }
        rig.overview.destroy();
        rig.out.deinit();
        rig.screen.deinit();
        std.testing.allocator.destroy(rig.screen);
        rig.environ.deinit();
        std.testing.allocator.destroy(rig);
    }

    fn press(rig: *Rig, bytes: []const u8) !?Ending {
        var ctx = rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        try app_events.send(&ctx, bytes, rig.overview.root.widget(), rig.overview.widget());
        rig.noteFocus(&ctx);
        return if (ctx.quit) .overview else null;
    }

    fn click(rig: *Rig, column: u16, row: u16, width: u16, height: u16) !?Ending {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const frame = try rig.overview.root.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = height }, .cell_size = .{} });
        var ctx = rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        try app_events.mouse(&ctx, frame, .{ .col = @intCast(column), .row = @intCast(row), .button = .left, .type = .press, .mods = .{} });
        rig.noteFocus(&ctx);
        return if (ctx.quit) .overview else null;
    }

    fn clickNewSession(rig: *Rig, width: u16, height: u16) !?Ending {
        var frame = try rig.shown(width, height);
        defer frame.deinit();
        const mark = try newChatMark(&frame, height);
        return rig.click(mark.col, mark.row, width, height);
    }

    fn signalled(rig: *Rig) []const u8 {
        const written = rig.out.written();
        @memcpy(rig.taken[0..written.len], written);
        rig.out.clearRetainingCapacity();
        return rig.taken[0..written.len];
    }

    fn shown(rig: *Rig, width: u16, height: u16) !Shown {
        return rig.shownTo(width, height, rig.overview.root.session orelse rig.overview.widget());
    }

    /// Draws as the terminal shows it while `focused` has the keyboard: only its caret is drawn.
    fn shownTo(rig: *Rig, width: u16, height: u16, focused: vxfw.Widget) !Shown {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        errdefer arena.deinit();
        const surface = try rig.overview.root.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = height }, .cell_size = .{} });
        var screen: vaxis.Screen = try .init(arena.allocator(), .{ .rows = height, .cols = width, .x_pixel = 0, .y_pixel = 0 });
        const window: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = width, .height = height, .screen = &screen };
        try surface.render(window, focused);
        return .{ .arena = arena, .screen = screen };
    }

    fn hostStart(rig: *Rig) !?Ending {
        var ctx = rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        _ = try requestHostStart(rig.overview, &ctx);
        return if (ctx.quit) .overview else null;
    }

    fn context(_: *Rig) vxfw.EventContext {
        return .{ .io = std.testing.io, .alloc = std.testing.allocator, .cmds = .empty };
    }

    fn next(rig: *Rig, value: ?Next) !?Ending {
        var ctx = rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        try rig.overview.appNext(&ctx, value);
        rig.noteFocus(&ctx);
        return if (ctx.quit) .overview else null;
    }

    fn noteFocus(rig: *Rig, ctx: *const vxfw.EventContext) void {
        for (ctx.cmds.items) |command| if (command == .request_focus) {
            rig.last_focus = command.request_focus;
        };
    }

    fn settle(rig: *Rig) !?Ending {
        const overview = rig.overview;
        while (true) {
            try overview.dispatch(.all);
            if (overview.worker.thread == null) return null;
            try rig.answered();
            if (try rig.next(try overview.complete())) |ending| return ending;
        }
    }

    /// Runs the startup reads until the roster's is queued next: the dial, which test doubles
    /// refuse as a Host without a line would, then the Host read that tells host_link the Host.
    fn untilListQueued(rig: *Rig) !void {
        const overview = rig.overview;
        for (0..8) |_| {
            if (overview.commands.queued().len != 0 and overview.commands.queued()[0] == .list) return;
            try overview.dispatch(.all);
            if (overview.worker.thread == null) return error.TestUnexpectedResult;
            try rig.answered();
            _ = try overview.complete();
        }
        return error.TestUnexpectedResult;
    }

    fn answered(rig: *Rig) !void {
        const Worker = struct {
            fn completed(overview: *Self) !bool {
                return overview.worker.completed();
            }
        };
        try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), rig.overview, Worker.completed);
    }

    fn lend(rig: *Rig) !void {
        const overview = rig.overview;
        for (0..100) |_| {
            _ = try service(overview);
            const queued = overview.commands.queued().len != 0;
            if (overview.worker.thread == null and !queued) return;
            if (overview.worker.thread != null) try rig.answered();
        }
        return error.TestUnexpectedResult;
    }
};

test "startup model picker owns focus on its first frame and accepts a typed ID" {
    for ([_]u16{ 46, 140 }) |width| {
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests", .provider = "loopback", .model = "" }, fake_operations, &cancellation);
        defer rig.close();
        const root = &rig.overview.root;
        try rig.overview.prepareLaunch(launchIntent(rig.overview.options));
        var ctx = rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        try root.widget().handleEvent(&ctx, .init);
        var focused: ?vxfw.Widget = null;
        for (ctx.cmds.items) |command| if (command == .request_focus) {
            focused = command.request_focus;
        };
        const page = focused orelse return error.TestUnexpectedResult;
        try std.testing.expect(page.eql(root.settings_page.widget()));

        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const draw: vxfw.DrawContext = .{ .arena = allocator, .cell_arena = allocator, .min = .{}, .max = .{ .width = width, .height = 30 }, .cell_size = .{} };
        const surface = try root.widget().draw(draw);
        var screen: vaxis.Screen = try .init(allocator, .{ .rows = 30, .cols = width, .x_pixel = 0, .y_pixel = 0 });
        try surface.render(.{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = width, .height = 30, .screen = &screen }, page);
        try std.testing.expect(screen.cursor_vis);

        try app_events.send(&ctx, "loopback-model\r", root.widget(), page);
        try std.testing.expect(!root.input.layer.settingsOpen());
        try std.testing.expect(rig.overview.app_session.?.frontend.?.isDraft());
    }
}

test "the first tick dials the live line, and without one the roster is read once a Host read names the Host" {
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests" }, fake_operations, &cancellation);
    defer rig.close();
    _ = try rig.overview.event(.{ .tick = test_now_s * 1000 });
    // The dial goes first; the Host facts read follows and also answers host_link once the line is refused.
    try std.testing.expectEqual(Job.dial, std.meta.activeTag(rig.overview.commands.queued()[0]));
    try std.testing.expectEqual(Job.host, std.meta.activeTag(rig.overview.commands.queued()[1]));
    try std.testing.expectEqual(@as(usize, 2), rig.overview.commands.queued().len);
    try rig.untilListQueued();
    try std.testing.expectEqual(@as(usize, 1), Seen.now.hosts);
    try std.testing.expectEqual(@as(usize, 0), Seen.now.lists);
}

test "initial presentation release restores focus only to the active Session" {
    for ([_]bool{ false, true }) |main_focused| {
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests" }, fake_operations, &cancellation);
        defer rig.close();
        const overview = rig.overview;
        const chat: vxfw.Text = .{ .text = "Chat" };
        overview.root.session = chat.widget();
        overview.root.size = .{ .width = 140, .height = 30 };
        overview.root.input.area = if (main_focused) .main else .list;
        _ = try overview.event(.{ .presentation_start = overview.animationMs() });
        _ = try overview.event(.{ .host = null });
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        try appEvent(overview, &ctx, .tick);
        var focused = false;
        for (ctx.cmds.items) |command| if (command == .request_focus and command.request_focus.eql(chat.widget())) {
            focused = true;
        };
        try std.testing.expectEqual(main_focused, focused);
        try std.testing.expect(ctx.redraw);
        try std.testing.expectEqual(.done, overview.state.initialPresentation(true));
    }
}

fn overviewGround() !void {
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests", .provider = "codex", .model = "gpt-5.5", .selectors = .{ .provider = "codex", .model = "gpt-5.5" } }, fake_operations, &cancellation);
    defer rig.close();
    for ([_]struct { caps: Caps, ground: vaxis.Color }{
        .{ .caps = .{}, .ground = .{ .rgb = .{ 0x1b, 0x21, 0x36 } } },
        .{ .caps = .{ .background = .{ 255, 255, 255 } }, .ground = .{ .rgb = .{ 0xf3, 0xee, 0xe2 } } },
        .{ .caps = .{ .depth = .indexed }, .ground = .{ .index = 235 } },
        .{ .caps = .{ .depth = .none }, .ground = .default },
    }) |case| {
        rig.overview.caps = case.caps;
        var shown = try rig.shown(80, 24);
        defer shown.deinit();
        try std.testing.expectEqual(case.ground, shown.screen.readCell(79, 0).?.style.bg);
        try std.testing.expectEqual(case.ground, shown.screen.readCell(79, 10).?.style.bg);
        try std.testing.expectEqual(case.ground, shown.screen.readCell(79, 22).?.style.bg);
        try std.testing.expectEqual(case.ground, shown.screen.readCell(79, 23).?.style.bg);
    }
}

test "SUI-40 pinned Session separator is ground and inert" {
    const rig = try openOverview();
    defer rig.close();
    const overview = rig.overview;
    Seen.now.listed = listed_references.len;
    Seen.now.pinned = 1;
    try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 }) == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expect(overview.state.order.items.len > 1);
    try std.testing.expectEqual(@as(?u64, 7), overview.state.rows.items[overview.state.order.items[0]].pin_order);
    overview.state.rows.items[overview.state.order.items[0]].label = try @import("bounded.zig").Bounded(view.max_label_bytes).from("Pinned test Session");
    overview.caps = .{};
    const ground = @import("widget_style.zig").of(overview.caps, .{}).bg;
    const first: view.Selection = .{ .session = overview.state.rows.items[overview.state.order.items[0]].reference };
    for ([_]view.Selection{ .new_session, first }) |selection| for ([_]u16{ 46, 140 }) |width| {
        errdefer std.debug.print("selection={s}, width={d}\n", .{ @tagName(selection), width });
        overview.state.cursor.selected = selection;
        var shown = try rig.shown(width, 30);
        defer shown.deinit();
        errdefer for (0..30) |r| std.debug.print("{d}|{s}|\n", .{ r, shown.line(@intCast(r)) catch "" });
        const pinned_row: u16 = for (0..30) |row| {
            if (std.mem.indexOf(u8, try shown.line(@intCast(row)), "Pinned test Session") != null) break @intCast(row);
        } else return error.PinnedSessionNotDrawn;
        const new_mark = try newChatMark(&shown, 30);
        const mark = shown.screen.readCell(new_mark.col, new_mark.row).?.style;
        try std.testing.expectEqual(ground, mark.bg);
        try std.testing.expectEqual(selection == .new_session, mark.ul_style == .single);
        try std.testing.expect((try shown.line(pinned_row + 2)).len != 0);
        for ([_]u16{ new_mark.row + 1, pinned_row + 1 }) |row| {
            // Inside the card: its sides hold the outermost columns.
            for (1..width - 1) |col| {
                const cell = shown.screen.readCell(@intCast(col), row).?;
                try std.testing.expect(std.mem.trim(u8, cell.char.grapheme, " ").len == 0);
                try std.testing.expectEqual(ground, cell.style.bg);
            }
            const opens = Seen.now.conversations;
            const pins = Seen.now.pins;
            try std.testing.expect(try rig.click(4, row, width, 30) == null);
            try std.testing.expectEqual(selection, overview.state.cursor.selected);
            try std.testing.expectEqual(opens, Seen.now.conversations);
            try std.testing.expectEqual(pins, Seen.now.pins);
        }
    };
}

test "App cursor contrasts with the painted ground, and the terminal background matches it, after terminal theme reports" {
    const Check = struct {
        const luminance = @import("theme.zig").relativeLuminance;
        fn rgb(colour: vaxis.Color) [3]u8 {
            return switch (colour) {
                .rgb => |value| value,
                .index => |i| @import("theme.zig").xtermRgb(i),
                else => unreachable,
            };
        }
    };
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests" }, fake_operations, &cancellation);
    defer rig.close();
    for ([_]Caps.Depth{ .direct, .indexed }) |depth| {
        for ([_][3]u8{ .{ 255, 255, 255 }, .{ 0, 0, 0 } }) |terminal_ground| {
            rig.overview.caps.depth = depth;
            var ctx = rig.context();
            defer ctx.cmds.deinit(std.testing.allocator);
            try appEvent(rig.overview, &ctx, .{ .color_report = .{ .kind = .bg, .value = terminal_ground } });
            const emitted = rig.signalled();
            const prefix = "\x1b]12;rgb:";
            const start = std.mem.indexOf(u8, emitted, prefix) orelse return error.TestUnexpectedResult;
            const colour = emitted[start + prefix.len ..];
            try std.testing.expect(colour.len >= 14);
            const cursor: [3]u8 = .{
                try std.fmt.parseInt(u8, colour[0..2], 16),
                try std.fmt.parseInt(u8, colour[5..7], 16),
                try std.fmt.parseInt(u8, colour[10..12], 16),
            };
            var shown = try rig.shown(80, 24);
            defer shown.deinit();
            const ground = Check.rgb(shown.screen.readCell(79, 10).?.style.bg);
            const background_prefix = "\x1b]11;rgb:";
            const background_start = std.mem.indexOf(u8, emitted, background_prefix) orelse return error.TestUnexpectedResult;
            const background = emitted[background_start + background_prefix.len ..];
            try std.testing.expect(background.len >= 14);
            const painted: [3]u8 = .{
                try std.fmt.parseInt(u8, background[0..2], 16),
                try std.fmt.parseInt(u8, background[5..7], 16),
                try std.fmt.parseInt(u8, background[10..12], 16),
            };
            try std.testing.expectEqual(ground, painted);
            const a = Check.luminance(cursor);
            const b = Check.luminance(ground);
            const contrast = (@max(a, b) + 0.05) / (@min(a, b) + 0.05);
            if (contrast < 4.5) std.debug.print("cursor on {s}: {d:.3}\n", .{ @tagName(depth), contrast });
            try std.testing.expect(contrast >= 4.5);
        }
    }
    try rig.screen.vx.resetState(&rig.out.writer);
    const reset = rig.signalled();
    try std.testing.expect(std.mem.indexOf(u8, reset, "\x1b]112\x1b\\") != null);
    try std.testing.expect(std.mem.indexOf(u8, reset, "\x1b]111\x1b\\") != null);
    rig.overview.caps.depth = .none;
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    try appEvent(rig.overview, &ctx, .{ .color_report = .{ .kind = .bg, .value = .{ 255, 255, 255 } } });
    try std.testing.expectEqualStrings("", rig.signalled());
}

test "each effect runs its client operation and each result reaches the core" {
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests", .provider = "codex", .model = "gpt-5.5" }, fake_operations, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 }) == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expectEqual(@as(usize, 1), Seen.now.hosts);
    try std.testing.expectEqual(@as(usize, 1), Seen.now.lists);
    try std.testing.expect(Seen.now.since == null);
    try std.testing.expectEqual(@as(u64, 4), overview.state.host.?.slots);
    try std.testing.expectEqualStrings("k7m2qx", &Seen.now.line.session);
    try std.testing.expectEqual(@as(u64, 1), Seen.now.line.position);
    const row = overview.state.find("k7m2qx".*).?;
    try std.testing.expectEqualStrings("Fix the flaky test", overview.state.lineOf(row).?);
    try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 + view.list_interval_ms }) == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expectEqual(@as(?u64, 1), if (Seen.now.since) |since| since.generation else null);

    try std.testing.expect(try rig.press("\x1b[H\r") == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expect(overview.app_session.?.frontend.?.isDraft());
    try std.testing.expectEqual(@as(usize, 0), overview.state.request_count);
    try std.testing.expect(try rig.press("\x1b") == null);

    try std.testing.expect(try rig.press("\x1b[H\x1b[B\x1b[B\x18\x18") == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expectEqual(@as(usize, 1), Seen.now.stops);
    try std.testing.expectEqualStrings("k7m2qx", &Seen.now.stopped);

    try std.testing.expect(try rig.press("\r") == null);
    try std.testing.expectEqual(@as(usize, 1), Seen.now.conversations);
    try std.testing.expectEqualStrings("k7m2qx", &Seen.now.conversed);
    const ending = (try rig.press("\x04")).?;
    try std.testing.expect(ending == .overview);
}

test "returning from a Session refreshes saved effort in facts and app settings" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = home_buffer[0..try tmp.dir.realPath(std.testing.io, &home_buffer)];
    _ = try preferences.update(home, .{ .reasoning_effort = .{ .set = .low } }, &.initFill(.configured));
    var ops = fake_operations;
    ops.open = openSession;
    const Scratch = struct {
        var dir: std.Io.Dir = undefined;
        var count: u8 = 0;
        fn scratch(init: std.process.Init) !std.Io.File {
            count += 1;
            return dir.createFile(init.io, &.{'a' + count}, .{ .read = true });
        }
    };
    Scratch.dir = tmp.dir;
    Scratch.count = 0;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = home, .workspace = "/work", .home = home, .directory = home, .provider = "codex", .model = "gpt-6-luna" }, ops, &cancellation);
    defer rig.close();
    rig.overview.hooks.scratch = Scratch.scratch;
    try std.testing.expect(try rig.next(.{ .open = .{ .reference = "k7m2qx".* } }) == null);
    defer {
        for (rig.overview.retired.items) |retired| rig.overview.disposeSession(retired.left);
        rig.overview.retired.deinit(std.testing.allocator);
    }
    _ = try preferences.update(home, .{ .reasoning_effort = .{ .set = .high } }, &.initFill(.configured));
    rig.overview.app_session.?.frontend.?.presence = .{ .leaving = .returned };
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    try appSessionLeft(rig.overview, &ctx, .returned);
    const values = try rig.overview.root.settings_page.backend.?.read(rig.overview);
    try std.testing.expectEqual(@as(?model_capability.ReasoningEffort, .high), values.reasoning_effort);
}

test "facts omit an unsupported saved effort that the next start will not use" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = home_buffer[0..try tmp.dir.realPath(std.testing.io, &home_buffer)];
    _ = try preferences.update(home, .{ .reasoning_effort = .{ .set = .max } }, &.initFill(.configured));
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = home, .directory = "/requests", .provider = "codex", .model = "gpt-5.5" }, fake_operations, &cancellation);
    defer rig.close();
    {
        var shown = try rig.shown(100, 24);
        defer shown.deinit();
        try std.testing.expectEqual(false, std.mem.indexOf(u8, try shown.text(), "· max") != null);
    }
    try std.testing.expect(try rig.press("\r") == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expectEqual(@as(?model_capability.ReasoningEffort, .max), rig.overview.app_session.?.frontend.?.draftCreation().?.preferences.reasoning_effort);
}

fn pin(home: []const u8, provider: []const u8, model: []const u8) !void {
    const readiness: preferences.Readinesses = .initFill(.configured);
    _ = try preferences.update(home, .{ .provider = .{ .set = provider }, .model = .{ .set = model } }, &readiness);
}

test "an overview left without a pick writes no default, pinned or not" {
    for ([_]bool{ false, true }) |pinned| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const home = home_buffer[0..try tmp.dir.realPath(std.testing.io, &home_buffer)];
        if (pinned) try pin(home, "openai", "gpt-6-luna");
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = home, .directory = "/requests", .provider = if (pinned) "openai" else "codex", .model = if (pinned) "gpt-6-luna" else "gpt-5.5" }, fake_operations, &cancellation);
        defer rig.close();
        var buffer: [1024]u8 = undefined;
        const guidance = try finishedGuidance(rig, &buffer);
        try std.testing.expect(std.mem.indexOf(u8, guidance, "New Sessions use") == null);
        const values = try preferences.load(home);
        try std.testing.expectEqualStrings(if (pinned) "openai" else "", values.provider.slice());
        try std.testing.expectEqualStrings(if (pinned) "gpt-6-luna" else "", values.model.slice());
    }
}

test "a default saved elsewhere while the overview is open outlasts its exit without a pick" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = home_buffer[0..try tmp.dir.realPath(std.testing.io, &home_buffer)];
    try pin(home, "codex", "gpt-5.5");
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = home, .directory = "/requests", .provider = "codex", .model = "gpt-5.5" }, fake_operations, &cancellation);
    defer rig.close();
    try std.testing.expect(try rig.settle() == null);
    try pin(home, "openai", "gpt-6-luna");
    var buffer: [1024]u8 = undefined;
    _ = try finishedGuidance(rig, &buffer);
    const values = try preferences.load(home);
    try std.testing.expectEqualStrings("openai", values.provider.slice());
    try std.testing.expectEqualStrings("gpt-6-luna", values.model.slice());
}

test "the overview opens the resumed Session first, lists on its tick and leaves on Ctrl-D" {
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests", .open = "k7m2qx".* }, fake_operations, &cancellation);
    defer rig.close();
    try std.testing.expect(try rig.next(try rig.overview.event(.{ .open = rig.overview.options.open.? })) == null);
    try std.testing.expectEqual(@as(usize, 1), Seen.now.conversations);
    try std.testing.expectEqualStrings("k7m2qx", &Seen.now.conversed);
    try std.testing.expect(try rig.overview.event(.{ .tick = test_now_s * 1000 }) == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expectEqual(@as(usize, 1), Seen.now.hosts);
    try std.testing.expectEqual(@as(?Ending, .overview), try rig.press("\x04"));
}

test "idle overview polls real Host reads without requesting unchanged frames" {
    const rig = try openOverview();
    defer rig.close();
    const overview = rig.overview;
    overview.caps = .{};
    Seen.now.working = 0;
    _ = try overview.event(.{ .tick = overview.realMs() });
    try std.testing.expect(try rig.settle() == null);
    var shown = try rig.shown(80, 24);
    shown.deinit();
    const revision = overview.state.presentation_revision;
    const lists = Seen.now.lists;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    for (0..3) |_| {
        try walkSoon(overview);
        while (true) {
            if (overview.worker.thread != null) try rig.answered();
            ctx.redraw = false;
            try overview.root.widget().handleEvent(&ctx, .tick);
            try std.testing.expectEqual(revision, overview.state.presentation_revision);
            try std.testing.expectEqual(overview.wantsFrame(), ctx.redraw);
            if (ctx.redraw) {
                var minute = try rig.shown(80, 24);
                minute.deinit();
            }
            if (overview.worker.thread == null and overview.commands.queued().len == 0) break;
        }
    }
    try std.testing.expectEqual(lists + 3, Seen.now.lists);
    _ = try overview.event(.{ .memory = .{ .rui = 38 * view.mib, .tools = null } });
    const memory_revision = overview.state.presentation_revision;
    _ = try overview.event(.{ .memory = .{ .rui = 38 * view.mib, .tools = null } });
    try std.testing.expectEqual(memory_revision, overview.state.presentation_revision);
    Seen.now.working = 1;
    try walkSoon(overview);
    var changed = false;
    while (true) {
        if (overview.worker.thread != null) try rig.answered();
        ctx.redraw = false;
        try overview.root.widget().handleEvent(&ctx, .tick);
        changed = changed or ctx.redraw;
        if (overview.worker.thread == null and overview.commands.queued().len == 0) break;
    }
    try std.testing.expect(changed);
    try std.testing.expect(overview.state.presentation_revision != memory_revision);
}

test "overview state ages request one minute frame only while visible" {
    const rig = try openOverview();
    defer rig.close();
    const overview = rig.overview;
    Seen.now.working = 0;
    _ = try overview.event(.{ .tick = test_now_s * 1000 });
    try std.testing.expect(try rig.settle() == null);
    var shown = try rig.shown(80, 24);
    shown.deinit();
    const deadline = overview.app_redraw_at.?;
    try std.testing.expect(!overview.wantsFrameAt(deadline - 1));
    try std.testing.expect(overview.wantsFrameAt(deadline));
    overview.state.now_ms += 50_000;
    var minute = try rig.shown(80, 24);
    minute.deinit();
    try std.testing.expect(!overview.wantsFrameAt(deadline));
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    try overview.root.openSettings(&ctx);
    try std.testing.expect(!overview.wantsFrameAt(std.math.maxInt(u64)));
}

test "SUI-110 quiet overview schedules tree hold release without a worker" {
    const rig = try openOverview();
    defer rig.close();
    const overview = rig.overview;
    overview.caps = .{ .depth = .none };
    Seen.now.working = 0;
    _ = try overview.event(.{ .tick = overview.realMs() });
    try std.testing.expect(try rig.settle() == null);
    const start = overview.state.now_ms;
    _ = try overview.event(.{ .input = .{ .key = .{ .action = .next }, .at_ms = start } });
    var shown = try rig.shown(80, 24);
    shown.deinit();
    const deadline = overview.app_redraw_at.?;
    try std.testing.expect(!overview.wantsFrameAt(deadline - 1));
    try std.testing.expect(overview.wantsFrameAt(deadline));
    try std.testing.expect(overview.worker.thread == null);
    const revision = overview.state.presentation_revision;
    _ = try overview.event(.{ .tick = start + 3000 });
    try std.testing.expectEqual(revision, overview.state.presentation_revision);
    try std.testing.expect((overview.state.wakeAt() orelse std.math.maxInt(u64)) > start + 3000);
}

test "the overview asks for frames only while a spinning mark is on screen" {
    const rig = try openOverview();
    defer rig.close();
    rig.overview.caps = .{};
    Seen.now.listed = listed_references.len;
    Seen.now.working = 1;
    try std.testing.expect(try rig.overview.event(.{ .tick = test_now_s * 1000 }) == null);
    try std.testing.expect(try rig.settle() == null);
    const Frames = struct {
        fn after(from: *Rig, height: u16) !bool {
            var shown = try from.shown(80, height);
            defer shown.deinit();
            const deadline = from.overview.app_redraw_at orelse return false;
            if (deadline > from.overview.animationMs() + view.spin_interval_ms) return false;
            if (from.overview.wantsFrameAt(deadline - 1)) return error.TestUnexpectedResult;
            return from.overview.wantsFrameAt(deadline);
        }
    };
    try std.testing.expect(try Frames.after(rig, 24));
    _ = try rig.press("\x1b[F\x1b[A");
    // Five rows leave the card two list rows, so the cursor at the end scrolls the spinning row away.
    try std.testing.expect(!try Frames.after(rig, 5));
    try std.testing.expect(try Frames.after(rig, 24));
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    try rig.overview.root.openSettings(&ctx);
    try std.testing.expect(!try Frames.after(rig, 24));
}

fn recorded(sent: anytype, handle: []const u8) Reply {
    var reply: Reply = .{};
    reply.record(sent, handle) catch {};
    return reply;
}

test "a captured request is unconfirmed until the Host answers it" {
    const Sent = client.Stepped(client.MutationSendError, protocol_reply.MutationReply);
    var context: protocol_reply.MutationIdentity = .{ .kind = .configure };
    context.session.set("n3w5es") catch unreachable;
    const target: protocol_reply.MutationTarget = .configure;
    const accepted: Sent = .{ .done = .{ .status = 200, .context = context, .target = target, .answer = .{ .result = .{ .accepted = .{ .configure = .{ .revision = 1, .created = true } } }, .replayed = false } } };
    var started: Reply = .{};
    try started.record(accepted, "h1");
    try std.testing.expectEqual(.accepted, started.outcome);
    try std.testing.expectEqualStrings("n3w5es", &started.session);
    try std.testing.expectEqualStrings("h1", started.handle.slice());
    var code: protocol.Bounded(protocol.max_code_bytes) = .{};
    code.set("model_unsupported") catch unreachable;
    const rejected: Sent = .{ .done = .{ .status = 200, .context = context, .target = target, .answer = .{ .result = .{ .rejected = code }, .replayed = false } } };
    try std.testing.expectEqualStrings("model_unsupported", recorded(rejected, "h1").text.slice());
    const unread: Sent = .{ .done = .{ .status = 200, .context = context, .target = target, .answer = error.InvalidResponse } };
    var lost: Reply = .{};
    try lost.record(unread, "h1");
    try std.testing.expectEqualStrings("h1", lost.text.slice());
    const unsent: Sent = .{ .failed = .{ .step = .connect, .err = error.FileNotFound } };
    try std.testing.expectEqualStrings("h1", recorded(unsent, "h1").text.slice());
    const uploaded: Sent = .{ .failed = .{ .step = .upload, .err = error.Cancelled } };
    try std.testing.expectEqualStrings("h1", recorded(uploaded, "h1").text.slice());
    try std.testing.expectEqualStrings("h1", recorded(uploaded, "h1").stop().unconfirmed);
    try std.testing.expect(recorded(accepted, "h1").stop() == .stopped);
    const fenced: Sent = .{ .done = .{ .status = 500, .context = context, .target = target, .answer = error.CanonicalStoreFailure } };
    var unknown: Reply = .{};
    try std.testing.expectError(error.CanonicalStoreFailure, unknown.record(fenced, "h1"));
    try std.testing.expectEqualStrings("h1", unknown.text.slice());
}

fn readFailure(code: []const u8) protocol_reply.ReadFailure {
    var failure: protocol_reply.ReadFailure = .{ .status = 500, .diagnostic = .{ .type = .{}, .code = .{} } };
    failure.diagnostic.type.set("invocation_error") catch unreachable;
    failure.diagnostic.code.set(code) catch unreachable;
    return failure;
}

test "overview search preserves canonical Store failures during polling upgrade and departure" {
    const Run = struct {
        fn fail(raw: *anyopaque, task: *ClientTask) !void {
            const canonical: *bool = @ptrCast(@alignCast(raw));
            return task.requests().failRead(readFailure(if (canonical.*) "canonical_store_failure" else "host_busy"));
        }
        fn completed(task: *ClientTask) !bool {
            return task.completed();
        }
    };
    for ([_]enum { normal, upgrading, departure, recoverable }{ .normal, .upgrading, .departure, .recoverable }) |scenario| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, fake_operations, &cancellation);
        defer rig.close();
        const overview = rig.overview;
        _ = overview.search.step(.{ .open = false });
        _ = overview.search.step(.{ .typed = .{ .text = "search", .cursor = 6 } });
        const request = overview.search.step(.take_work).work.?;
        const file = try tmp.dir.createFile(std.testing.io, "search", .{ .read = true });
        overview.search_worker = .{ .io = std.testing.io, .store = "/store", .file = file, .work = request };
        var canonical = scenario != .recoverable;
        const task = &overview.search_worker.?.task;
        try task.start(std.testing.io, &canonical, Run.fail);
        try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), task, Run.completed);
        if (scenario == .upgrading) overview.state.upgrade.run = .checking;
        if (scenario == .departure) {
            var buffer: [1024]u8 = undefined;
            _ = try finishedWith(rig, {}, error.CanonicalStoreFailure, &buffer);
        } else {
            var ctx = rig.context();
            defer ctx.cmds.deinit(std.testing.allocator);
            if (scenario == .recoverable) {
                try overview.pumpSearch(&ctx);
                try std.testing.expectEqual(.failed, overview.search.presentation().?.status);
            } else {
                try std.testing.expectError(error.CanonicalStoreFailure, overview.pumpSearch(&ctx));
            }
        }
    }
}

test "a canonical Store failure in a listing ends the overview" {
    var ops = fake_operations;
    ops.list = struct {
        fn list(_: *Self, _: client.Requests, _: protocol_reply.SessionListCursor, _: protocol.SessionArchiveFilter, _: *protocol_reply.SessionListPage) !?protocol_reply.ReadFailure {
            return readFailure("canonical_store_failure");
        }
    }.list;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
    defer rig.close();
    try std.testing.expect(try rig.overview.event(.{ .tick = test_now_s * 1000 }) == null);
    try std.testing.expectError(error.CanonicalStoreFailure, rig.settle());
}

test "a refused first line answers its row, and a canonical Store failure ends the overview" {
    const Refuse = struct {
        var code: []const u8 = "";
        fn firstLine(_: *Self, _: client.Requests, _: []const u8, _: u64, _: content_value.Value, _: []u8) !protocol_reply.ActivityPrefixReply {
            return .{ .failure = readFailure(code) };
        }
    };
    var ops = fake_operations;
    ops.first_line = Refuse.firstLine;
    var cancellation: client.Cancellation = .{};
    for ([_][]const u8{ "session_not_found", "canonical_store_failure" }) |code| {
        Refuse.code = code;
        const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
        defer rig.close();
        try std.testing.expect(try rig.overview.event(.{ .tick = test_now_s * 1000 }) == null);
        if (std.mem.eql(u8, code, "canonical_store_failure")) {
            try std.testing.expectError(error.CanonicalStoreFailure, rig.settle());
        } else {
            try std.testing.expect(try rig.settle() == null);
            const row = rig.overview.state.find("k7m2qx".*).?;
            try std.testing.expect(rig.overview.state.lineOf(row) == null);
        }
    }
}

test "Ctrl-C ends the overview" {
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests" }, fake_operations, &cancellation);
    defer rig.close();
    try std.testing.expectEqual(@as(?Ending, .overview), try rig.press("\x03"));
}

test "a stop whose reply was lost names its request on departure" {
    var ops = fake_operations;
    ops.stop = struct {
        fn stop(_: *Self, _: client.Requests, _: client.SessionStopInput, reply: *Reply) !void {
            Seen.now.stops += 1;
            reply.* = .unconfirmed("stop-handle");
        }
    }.stop;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
    defer rig.close();
    try std.testing.expect(try rig.overview.event(.{ .tick = test_now_s * 1000 }) == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expect(try rig.press("\x1b[H\x1b[B\x1b[B\x18\x18") == null);
    try std.testing.expect(try rig.settle() == null);
    try say_text.expect("! k7m2qx stop unsure; details on exit", rig.overview.state.notice.?.said());
    const guidance = "rui: Not sure k7m2qx stopped. Check with: rui request recover stop-handle\n";
    var departure: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer departure.deinit();
    try view.writeDeparture(&rig.overview.state, null, &departure.writer);
    try std.testing.expectEqualStrings(guidance, departure.written());
    try std.testing.expect(try rig.overview.event(.{ .tick = test_now_s * 1000 + view.list_interval_ms }) == null);
    try std.testing.expect(try rig.settle() == null);
    rig.overview.state.notice = null;
    try std.testing.expect(try rig.press("\x1b[H\x1b[B\x1b[B\x18\x18") == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expectEqual(@as(usize, 1), Seen.now.stops);
    try say_text.expect("! k7m2qx stop unsure; details on exit", rig.overview.state.notice.?.said());
    const running = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
    defer running.close();
    try std.testing.expect(try running.overview.event(.{ .tick = test_now_s * 1000 }) == null);
    try std.testing.expect(try running.settle() == null);
    try std.testing.expect(try running.press("\x1b[H\x1b[B\x1b[B\x18\x18") == null);
    try running.overview.dispatch(.all);
    try std.testing.expectEqual(Job.stop, std.meta.activeTag(running.overview.job));
    var buffer: [1024]u8 = undefined;
    try std.testing.expectEqualStrings(guidance, try finishedGuidance(running, &buffer));
}

fn finishedGuidance(rig: *Rig, buffer: []u8) ![]const u8 {
    const written = try finishedWith(rig, {}, null, buffer);
    const at = std.mem.indexOf(u8, written, "\nYour chats keep working while you are away.\nCome back with: rui\nOverview: rui --store ") orelse return error.TestExpectedDetached;
    return written[0..at];
}

fn finishedWith(rig: *Rig, ended: anyerror!void, failure: ?anyerror, buffer: []u8) ![]const u8 {
    var pipe: [2]c_int = undefined;
    if (std.c.pipe(&pipe) != 0) return error.SystemResources;
    const nonblock: c_int = @bitCast(std.c.O{ .NONBLOCK = true });
    if (std.c.fcntl(pipe[0], std.c.F.SETFL, std.c.fcntl(pipe[0], std.c.F.GETFL) | nonblock) < 0) return error.SystemResources;
    defer for (pipe) |fd| {
        _ = std.c.close(fd);
    };
    const saved = std.c.dup(2);
    if (saved < 0 or std.c.dup2(pipe[1], 2) < 0) return error.TestUnexpectedResult;
    const finished = rig.overview.finishApp(ended);
    _ = std.c.dup2(saved, 2);
    _ = std.c.close(saved);
    if (failure) |expected| try std.testing.expectError(expected, finished) else if (try finished) |request| request.deinit(rig.overview.init.gpa);
    const count = std.c.read(pipe[0], buffer.ptr, buffer.len);
    return if (count > 0) buffer[0..@intCast(count)] else "";
}

test "while a conversation holds the terminal its stop goes first, the listing goes on, and a listing's failure stays the overview's" {
    const Lent = struct {
        fn answered(overview: *Self) !bool {
            return service(overview);
        }
    };
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests" }, fake_operations, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 }) == null);
    try rig.untilListQueued();
    overview.opened = "k7m2qx".*;
    try overview.dispatch(.lent);
    try std.testing.expectEqual(Job.list, std.meta.activeTag(overview.job));
    _ = try conversed(overview, .working, .{ .stop = true });
    try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(2)), overview, Lent.answered);
    try std.testing.expectEqual(Job.stop, std.meta.activeTag(overview.job));
    try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(2)), overview, Lent.answered);
    try std.testing.expectEqual(@as(usize, 1), Seen.now.stops);
    try std.testing.expect(overview.job != .stop);
    try rig.lend();
    try std.testing.expect(Seen.now.hosts >= 1 and Seen.now.lists >= 1);
    try std.testing.expectEqual(@as(usize, 0), overview.commands.queued().len);

    var ops = fake_operations;
    ops.list = struct {
        fn list(_: *Self, _: client.Requests, _: protocol_reply.SessionListCursor, _: protocol.SessionArchiveFilter, _: *protocol_reply.SessionListPage) !?protocol_reply.ReadFailure {
            return readFailure("canonical_store_failure");
        }
    }.list;
    const failing = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
    defer failing.close();
    try std.testing.expect(try failing.overview.event(.{ .tick = test_now_s * 1000 }) == null);
    try failing.untilListQueued();
    try failing.overview.dispatch(.all);
    try std.testing.expectEqual(Job.list, std.meta.activeTag(failing.overview.job));
    failing.overview.opened = "k7m2qx".*;
    try std.testing.expectError(error.CanonicalStoreFailure, test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(2)), failing.overview, Lent.answered));
    var buffer: [1024]u8 = undefined;
    failing.overview.app_session = .{ .session = "k7m2qx".*, .frontend = null, .files = null, .ended = .returned };
    try std.testing.expectEqualStrings("", try finishedWith(failing, error.CanonicalStoreFailure, error.CanonicalStoreFailure, &buffer));
}

test "a terminal that answers the program status probe gets each Session's record, and nothing else" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = home_buffer[0..try tmp.dir.realPath(std.testing.io, &home_buffer)];
    const Listing = struct {
        var finished = false;
        fn list(self: *Self, requests: client.Requests, cursor: protocol_reply.SessionListCursor, archive: protocol.SessionArchiveFilter, page: *protocol_reply.SessionListPage) !?protocol_reply.ReadFailure {
            _ = try fake_operations.list(self, requests, cursor, archive, page);
            if (finished) page.rows[0].work = fixtureSessionWork(.{ .state = .{ .finished = .{ .since = test_now_s } }, .turn = 1, .operation = 1 });
            return null;
        }
    };
    Listing.finished = false;
    var ops = fake_operations;
    ops.list = Listing.list;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    rig.overview.options.home = home;
    try std.testing.expect(try rig.press("\x1b]7501;?\x1b\\\x1b[?62;22cx\x1b[O") == null);
    try std.testing.expect(try rig.press("\x7f") == null);
    try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 }) == null);
    try std.testing.expect(try rig.settle() == null);
    var written = rig.signalled();
    const working = "\x1b]7501;state=working:id=rui/k7m2qx:app=rui:msg=Rml4IHRoZSBmbGFreSB0ZXN0\x1b\\";
    try std.testing.expect(std.mem.indexOf(u8, written, working) != null);
    Listing.finished = true;
    try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 + 60_000 }) == null);
    try std.testing.expect(try rig.settle() == null);
    written = rig.signalled();
    try std.testing.expect(std.mem.startsWith(u8, written, "\x1b]7501;state=done:id=rui/k7m2qx:app=rui:msg=Rml4IHRoZSBmbGFreSB0ZXN0\x1b\\"));
    overview.opened = "k7m2qx".*;
    try observed(overview, .{ .read_version = .{ .instance = @splat(1), .generation = Seen.now.lists + 1 }, .work = fixtureWork(.{ .state = .{ .finished = .{ .since = test_now_s } }, .turn = 2, .operation = 2 }) }, false);
    try std.testing.expectEqualStrings("", rig.signalled());
    try std.testing.expect(try overview.event(.{ .open = "k7m2qx".* }) != null);
    written = rig.signalled();
    try std.testing.expect(std.mem.startsWith(u8, written, "\x1b]7501;state=idle:id=rui/k7m2qx:app=rui:msg=Rml4IHRoZSBmbGFreSB0ZXN0\x1b\\"));
    _ = try preferences.update(home, .{ .notifications = false }, &preferences.Readinesses.initFill(.missing));
    Listing.finished = false;
    try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 + 120_000 }) == null);
    try std.testing.expect(try rig.settle() == null);
    written = rig.signalled();
    try std.testing.expect(std.mem.startsWith(u8, written, "\x1b]7501;state=clear:id=rui\x1b\\"));
    try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 + 180_000 }) == null);
    try std.testing.expect(try rig.settle() == null);
    written = rig.signalled();
    try std.testing.expect(std.mem.indexOf(u8, written, "\x1b]7501;") == null);
    _ = try preferences.update(home, .{ .notifications = true }, &preferences.Readinesses.initFill(.missing));
    try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 + 240_000 }) == null);
    written = rig.signalled();
    try std.testing.expect(std.mem.startsWith(u8, written, working));
}

test "turning notifications off clears records already sent, with no Session changing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = home_buffer[0..try tmp.dir.realPath(std.testing.io, &home_buffer)];
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests" }, fake_operations, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    rig.overview.options.home = home;
    try std.testing.expect(try rig.press("\x1b]7501;?\x1b\\\x1b[?62;22c") == null);
    try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 }) == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expect(std.mem.indexOf(u8, rig.signalled(), "\x1b]7501;state=working:id=rui/k7m2qx:") != null);
    _ = try preferences.update(home, .{ .notifications = false }, &preferences.Readinesses.initFill(.missing));
    try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 + 60_000 }) == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expect(std.mem.startsWith(u8, rig.signalled(), "\x1b]7501;state=clear:id=rui\x1b\\"));
}

test "a Session's record takes its new name when only its Label changes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = home_buffer[0..try tmp.dir.realPath(std.testing.io, &home_buffer)];
    const Listing = struct {
        var label: ?[]const u8 = null;
        fn list(self: *Self, requests: client.Requests, cursor: protocol_reply.SessionListCursor, archive: protocol.SessionArchiveFilter, page: *protocol_reply.SessionListPage) !?protocol_reply.ReadFailure {
            _ = try fake_operations.list(self, requests, cursor, archive, page);
            if (label) |text| {
                page.rows[0].label = .{};
                page.rows[0].label.?.set(text) catch unreachable;
            }
            return null;
        }
    };
    Listing.label = null;
    var ops = fake_operations;
    ops.list = Listing.list;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    rig.overview.options.home = home;
    try std.testing.expect(try rig.press("\x1b]7501;?\x1b\\\x1b[?62;22c\x1b[O") == null);
    const by_line = "\x1b]7501;state=working:id=rui/k7m2qx:app=rui:msg=Rml4IHRoZSBmbGFreSB0ZXN0\x1b\\";
    try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 }) == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expect(std.mem.indexOf(u8, rig.signalled(), by_line) != null);
    Listing.label = "Lane four";
    try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 + 60_000 }) == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expect(std.mem.startsWith(u8, rig.signalled(), "\x1b]7501;state=working:id=rui/k7m2qx:app=rui:msg=TGFuZSBmb3Vy\x1b\\"));
    try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 + 120_000 }) == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expect(std.mem.indexOf(u8, rig.signalled(), "\x1b]7501;") == null);
    Listing.label = null;
    try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 + 180_000 }) == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expect(std.mem.startsWith(u8, rig.signalled(), by_line));
}

test "each later finish, and each later wait, is a record again though no listing read the Session at work between" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = home_buffer[0..try tmp.dir.realPath(std.testing.io, &home_buffer)];
    const Listing = struct {
        var read: ?protocol.SessionWork = null;
        fn list(self: *Self, requests: client.Requests, cursor: protocol_reply.SessionListCursor, archive: protocol.SessionArchiveFilter, page: *protocol_reply.SessionListPage) !?protocol_reply.ReadFailure {
            _ = try fake_operations.list(self, requests, cursor, archive, page);
            if (read) |listed| page.rows[0].work = listed;
            return null;
        }
    };
    Listing.read = null;
    var ops = fake_operations;
    ops.list = Listing.list;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    rig.overview.options.home = home;
    try std.testing.expect(try rig.press("\x1b]7501;?\x1b\\\x1b[?62;22c\x1b[O") == null);
    const done = "\x1b]7501;state=done:id=rui/k7m2qx:app=rui:msg=Rml4IHRoZSBmbGFreSB0ZXN0\x1b\\";
    const blocked = "\x1b]7501;state=blocked:id=rui/k7m2qx:kind=permission:app=rui:msg=Rml4IHRoZSBmbGFreSB0ZXN0\x1b\\";
    const finished = struct {
        fn of(id: u64) protocol.SessionWork {
            return fixtureSessionWork(.{ .state = .{ .finished = .{ .since = test_now_s } }, .turn = id, .operation = id });
        }
    }.of;
    const waiting = struct {
        fn of(id: u64, action: u64) protocol.SessionWork {
            return fixtureSessionWork(.{ .state = .{ .approval = .{ .since = test_now_s } }, .turn = id, .operation = id, .first_action = action });
        }
    }.of;
    for ([_]struct { work: ?protocol.SessionWork, record: ?[]const u8 }{
        .{ .work = null, .record = "\x1b]7501;state=working:id=rui/k7m2qx:" },
        .{ .work = finished(1), .record = done },
        .{ .work = finished(2), .record = done },
        .{ .work = finished(2), .record = null },
        .{ .work = waiting(3, 7), .record = blocked },
        .{ .work = waiting(3, 8), .record = blocked },
        .{ .work = waiting(3, 8), .record = null },
        .{ .work = waiting(4, 2), .record = blocked },
    }, 0..) |listing, at| {
        Listing.read = listing.work;
        try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 + at * 60_000 }) == null);
        try std.testing.expect(try rig.settle() == null);
        const written = rig.signalled();
        if (listing.record) |record|
            try std.testing.expect(std.mem.startsWith(u8, written, record))
        else
            try std.testing.expect(std.mem.indexOf(u8, written, "\x1b]7501;") == null);
    }
}

test "a later Turn's finish the conversation read first is still a record when the next listing shows it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = home_buffer[0..try tmp.dir.realPath(std.testing.io, &home_buffer)];
    const Listing = struct {
        var finished_turn: u64 = 1;
        fn list(self: *Self, requests: client.Requests, cursor: protocol_reply.SessionListCursor, archive: protocol.SessionArchiveFilter, page: *protocol_reply.SessionListPage) !?protocol_reply.ReadFailure {
            _ = try fake_operations.list(self, requests, cursor, archive, page);
            page.rows[0].work = fixtureSessionWork(.{ .state = .{ .finished = .{ .since = test_now_s } }, .turn = finished_turn, .operation = finished_turn });
            return null;
        }
    };
    Listing.finished_turn = 1;
    var ops = fake_operations;
    ops.list = Listing.list;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    rig.overview.options.home = home;
    try std.testing.expect(try rig.press("\x1b]7501;?\x1b\\\x1b[?62;22c\x1b[O") == null);
    try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 }) == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 + 60_000 }) == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expect(std.mem.indexOf(u8, rig.signalled(), "\x1b]7501;") == null);
    overview.opened = "k7m2qx".*;
    try observed(overview, .{ .read_version = .{ .instance = @splat(1), .generation = Seen.now.lists + 1 }, .work = fixtureWork(.{ .state = .{ .finished = .{ .since = test_now_s } }, .turn = 2, .operation = 2 }) }, false);
    try std.testing.expectEqualStrings("", rig.signalled());
    Listing.finished_turn = 2;
    try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 + 120_000 }) == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expect(std.mem.startsWith(u8, rig.signalled(), "\x1b]7501;state=done:id=rui/k7m2qx:app=rui:msg=Rml4IHRoZSBmbGFreSB0ZXN0\x1b\\"));
}

test "a finish the conversation opened on is no done record when a listing reads it later, and a later Turn's is" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = home_buffer[0..try tmp.dir.realPath(std.testing.io, &home_buffer)];
    const Listing = struct {
        var finished_turn: ?u64 = null;
        fn list(self: *Self, requests: client.Requests, cursor: protocol_reply.SessionListCursor, archive: protocol.SessionArchiveFilter, page: *protocol_reply.SessionListPage) !?protocol_reply.ReadFailure {
            _ = try fake_operations.list(self, requests, cursor, archive, page);
            if (finished_turn) |finished| page.rows[0].work = fixtureSessionWork(.{ .state = .{ .finished = .{ .since = test_now_s } }, .turn = finished, .operation = finished });
            return null;
        }
    };
    Listing.finished_turn = null;
    var ops = fake_operations;
    ops.list = Listing.list;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    rig.overview.options.home = home;
    try std.testing.expect(try rig.press("\x1b]7501;?\x1b\\\x1b[?62;22c\x1b[O") == null);
    try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 }) == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expect(std.mem.indexOf(u8, rig.signalled(), "\x1b]7501;state=working:id=rui/k7m2qx:") != null);
    Listing.finished_turn = 1;
    try std.testing.expect(try overview.event(.{ .open = "k7m2qx".* }) != null);
    overview.opened = "k7m2qx".*;
    try observed(overview, .{ .read_version = .{ .instance = @splat(1), .generation = Seen.now.lists + 1 }, .work = fixtureWork(.{ .state = .{ .finished = .{ .since = test_now_s } }, .turn = 1, .operation = 1 }) }, true);
    try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 + 60_000 }) == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expect(std.mem.startsWith(u8, rig.signalled(), "\x1b]7501;state=idle:id=rui/k7m2qx:app=rui:msg=Rml4IHRoZSBmbGFreSB0ZXN0\x1b\\"));
    try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 + 120_000 }) == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expect(std.mem.indexOf(u8, rig.signalled(), "\x1b]7501;") == null);
    Listing.finished_turn = 2;
    try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 + 180_000 }) == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expect(std.mem.startsWith(u8, rig.signalled(), "\x1b]7501;state=done:id=rui/k7m2qx:app=rui:msg=Rml4IHRoZSBmbGFreSB0ZXN0\x1b\\"));
}

test "records go out though the terminal never answered the probe, and nothing else does, inside tmux or screen too" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = home_buffer[0..try tmp.dir.realPath(std.testing.io, &home_buffer)];
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests" }, fake_operations, &cancellation);
    defer rig.close();
    try rig.environ.put("TMUX", "/tmp/tmux-1000/default,1,0");
    try rig.environ.put("STY", "1.pts-0.host");
    const overview = rig.overview;
    rig.overview.options.home = home;
    try std.testing.expect(try rig.press("\x1b[O") == null);
    try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 }) == null);
    try std.testing.expect(try rig.settle() == null);
    const written = rig.signalled();
    try std.testing.expect(std.mem.indexOf(u8, written, "\x1b]7501;state=working:id=rui/k7m2qx:app=rui:msg=Rml4IHRoZSBmbGFreSB0ZXN0\x1b\\") != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, written, 0x07) == null);
    overview.opened = "k7m2qx".*;
    try observed(overview, .{ .read_version = .{ .instance = @splat(1), .generation = Seen.now.lists + 1 }, .work = fixtureWork(.{ .state = .{ .finished = .{ .since = test_now_s } }, .turn = 1, .operation = 1 }) }, false);
    try std.testing.expectEqualStrings("", rig.signalled());
}

test "a stop answered under a conversation says so there, and goes before a listing" {
    var ops = fake_operations;
    ops.stop = struct {
        fn stop(_: *Self, _: client.Requests, _: client.SessionStopInput, reply: *Reply) !void {
            Seen.now.stops += 1;
            reply.* = .unconfirmed("stop-handle");
        }
    }.stop;
    const unsure = "! k7m2qx stop unsure; details on exit";
    var cancellation: client.Cancellation = .{};
    const finished = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
    defer finished.close();
    try std.testing.expect(try finished.overview.event(.{ .tick = test_now_s * 1000 }) == null);
    try std.testing.expect(try finished.settle() == null);
    try std.testing.expect(try finished.press("\x1b[H\x1b[B\x1b[B\x18\x18") == null);
    try finished.overview.dispatch(.all);
    try finished.answered();
    try std.testing.expect(try finished.overview.event(.{ .tick = test_now_s * 1000 + view.list_interval_ms }) == null);
    finished.overview.opened = "k7m2qx".*;
    try finished.lend();
    // The first listing, the poll that fell due, and the one the stop's answer asks for.
    try std.testing.expectEqual(@as(usize, 3), Seen.now.lists);
    try say_text.expect(unsure, conversationLine(finished.overview, true).notice.?);

    const queued = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
    defer queued.close();
    try std.testing.expect(try queued.overview.event(.{ .tick = test_now_s * 1000 }) == null);
    try std.testing.expect(try queued.settle() == null);
    try std.testing.expect(try queued.overview.event(.{ .tick = test_now_s * 1000 + view.list_interval_ms }) == null);
    try std.testing.expect(try queued.press("\x1b[H\x1b[B\x1b[B\x18\x18") == null);
    queued.overview.opened = "k7m2qx".*;
    _ = try service(queued.overview);
    try std.testing.expectEqual(Job.stop, std.meta.activeTag(queued.overview.job));
    try queued.lend();
    try std.testing.expectEqual(@as(usize, 1), Seen.now.stops);
    try std.testing.expectEqual(@as(usize, 3), Seen.now.lists);
    try say_text.expect(unsure, conversationLine(queued.overview, true).notice.?);
}

const HostRecovery = struct {
    const Availability = enum { ready, paused, stopping, stopped, incompatible, unreadable };
    var availability: Availability = .ready;
    var last_stop: platform.StoreLease.LastStop = .asked;
    var starts: usize = 0;
    var restores: usize = 0;
    var restore_fails: bool = false;
    var starts_before_restore: usize = 0;
    var fail_start: bool = false;
    var forced_start: ?HostLaunch = null;
    var after_start: ?Availability = null;
    var worker_id: ?std.Thread.Id = null;
    var dir: std.Io.Dir = undefined;
    var files: u8 = 0;

    fn operations() Operations {
        availability = .ready;
        last_stop = .asked;
        starts = 0;
        restores = 0;
        restore_fails = false;
        starts_before_restore = 0;
        fail_start = false;
        forced_start = null;
        after_start = null;
        worker_id = null;
        files = 0;
        var ops = fake_operations;
        ops.host = host;
        ops.start_host = start;
        ops.restore_settings = restoreStored;
        ops.open = openSession;
        ops.list = list;
        return ops;
    }
    fn restoreStored(overview: *Self) anyerror!void {
        std.testing.expectEqualStrings("/store", overview.options.store) catch @panic("wrong restore Store");
        restores += 1;
        starts_before_restore = starts;
        if (restore_fails) return error.InvalidCheckpoint;
    }
    /// The roster reads as the fake does while the Host is up, and fails while it is not.
    fn list(overview: *Self, requests: client.Requests, cursor: protocol_reply.SessionListCursor, archive: protocol.SessionArchiveFilter, page: *protocol_reply.SessionListPage) !?protocol_reply.ReadFailure {
        return switch (availability) {
            .ready, .paused => fake_operations.list(overview, requests, cursor, archive, page),
            else => readFailure("host_not_serving"),
        };
    }
    fn host(_: *Self) HostRead {
        return .{ .observation = switch (availability) {
            .ready, .paused => .{ .ready = .{ .facts = .{ .instance = @splat(1), .started_at = test_now_s, .slots = 4, .slots_in_use = 0 }, .paused = availability == .paused } },
            .stopped => .{ .stopped = last_stop },
            .stopping => .unavailable,
            .incompatible => .incompatible,
            .unreadable => .unreadable,
        } };
    }
    fn start(overview: *Self) HostLaunch {
        std.testing.expectEqualStrings("/store", overview.options.store) catch @panic("wrong launch Store");
        worker_id = std.Thread.getCurrentId();
        starts += 1;
        if (forced_start) |result| {
            if (after_start) |after| availability = after;
            return result;
        }
        if (fail_start) return .{ .failed = .{ .kind = .child_refused, .err = error.HostStartupFailed } };
        availability = .ready;
        return .{ .ready = {} };
    }
    fn scratch(init: std.process.Init) !std.Io.File {
        files += 1;
        return dir.createFile(init.io, &.{'a' + files}, .{ .read = true });
    }
};

test "Host line appears once in overview and chat at wide and narrow widths, never from list failure" {
    const UnavailableList = struct {
        fn read(_: *Self, _: client.Requests, _: protocol_reply.SessionListCursor, _: protocol.SessionArchiveFilter, _: *protocol_reply.SessionListPage) !?protocol_reply.ReadFailure {
            return error.ConnectionRefused;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for (std.enums.values(HostRecovery.Availability)) |availability| for ([_]bool{ false, true }) |open| {
        errdefer std.debug.print("availability={s}, chat={}\n", .{ @tagName(availability), open });
        const ops = HostRecovery.operations();
        HostRecovery.dir = tmp.dir;
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
        defer rig.close();
        _ = try view.step(&rig.overview.state, .{ .launch_size = .{ .size = .{ .width = 46, .height = 30 }, .wide = false } });
        const overview = rig.overview;
        overview.hooks.scratch = HostRecovery.scratch;
        try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 }) == null);
        try std.testing.expect(try rig.settle() == null);
        defer if (overview.app_session) |left| {
            left.frontend.?.stop();
            overview.disposeSession(left);
            overview.app_session = null;
        };
        if (open) try std.testing.expect(try rig.next(.{ .open = .{ .reference = "k7m2qx".* } }) == null);
        overview.ops.list = UnavailableList.read;
        HostRecovery.availability = availability;
        try walkSoon(overview);
        try std.testing.expect(try rig.settle() == null);
        try std.testing.expect(overview.state.walk.stale);
        try std.testing.expectEqual(@as(usize, 0), HostRecovery.starts);
        for ([_]u16{ 140, 46 }) |width| {
            var shown = try rig.shown(width, 30);
            defer shown.deinit();
            const text = try shown.text();
            const expected: ?[]const u8 = switch (availability) {
                .ready => null,
                .paused, .stopping => "▪ Host paused",
                .stopped => "▪ Host stopped ·",
                .incompatible => "▪ Host is a different Rui version",
                .unreadable => "▪ Host unreachable",
            };
            try std.testing.expectEqual(@as(usize, @intFromBool(expected != null)), std.mem.count(u8, text, "Host "));
            if (expected) |line| try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, line));
            try std.testing.expectEqual(availability == .stopped, std.mem.indexOf(u8, text, if (open) "· r start" else "· start") != null);
            try std.testing.expect(std.mem.indexOf(u8, text, "rui host") == null);
            try std.testing.expect(std.mem.indexOf(u8, text, " ago. Run ") == null);
        }
    };
}

test "Host line and Settings tail show together without overlap at wide and narrow widths" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ops = HostRecovery.operations();
    HostRecovery.dir = tmp.dir;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    overview.hooks.scratch = HostRecovery.scratch;
    HostRecovery.availability = .stopped;
    try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 }) == null);
    try std.testing.expect(try rig.settle() == null);
    for ([_]u16{ 46, 140 }) |width| for ([_]u16{ 9, 12, 30 }) |height| {
        errdefer std.debug.print("width={d}, height={d}\n", .{ width, height });
        var shown = try rig.shown(width, height);
        defer shown.deinit();
        const at = view.layout(&overview.state);
        const text = try shown.text();
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "Host stopped ·"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, " Settings "));
        try std.testing.expectEqual(at.list.end, at.host.start);
        // Settings is the card's bottom edge, the last row; the Host line sits just above it, in the mark column.
        try std.testing.expectEqual(@as(u16, 1), at.settings.len());
        try std.testing.expectEqual(height - 1, at.settings.start);
        try std.testing.expectEqual(at.host.end, at.settings.start);
        try std.testing.expectEqual(@as(u16, 1), at.host.len());
        try std.testing.expectEqual(at.host.end, at.input);
        try std.testing.expect(std.mem.startsWith(u8, try shown.line(at.settings.start), "╰──── Settings "));
        try std.testing.expect(std.mem.startsWith(u8, try shown.line(at.host.start), "│   ▪ Host stopped ·"));
        if (at.input < height) try std.testing.expect(std.mem.indexOf(u8, try shown.line(at.input), "enter open") == null);
        for (at.list.start..at.list.end) |row| {
            const line = try shown.line(@intCast(row));
            try std.testing.expect(std.mem.indexOf(u8, line, "Host") == null);
            try std.testing.expect(std.mem.indexOf(u8, line, "Settings") == null);
        }
    };
    HostRecovery.availability = .ready;
    overview.host.observation = .unread;
    var shown = try rig.shown(46, 12);
    defer shown.deinit();
    const at = view.layout(&overview.state);
    try std.testing.expectEqual(@as(u16, 0), at.host.len());
    try std.testing.expectEqual(at.settings.start, at.input);
}

fn sidebarUpgradeStates() !void {
    const rig = try openListed();
    defer rig.close();
    const overview = rig.overview;
    const version: upgrade_status.Version = .{ .schema = 999, .patch = 2 };
    const runs = [_]?upgrade_status.Run{
        null,
        .checking,
        .{ .installing = .{ .found = .{ .host = .none }, .step = .publishing } },
        .{ .ended = .{ .how = .{ .failed = .download }, .outcome = .unchanged } },
        .{ .ended = .{ .how = .{ .upgraded = .{ .version = version, .restarted = true } }, .outcome = .compatible } },
    };
    for ([_]u16{ 46, 100, 140 }) |width| for ([_]u16{ 10, 24, 25, 26, 30, 40 }) |height| for (runs) |active_run| for ([_]bool{ false, true }) |notice| {
        overview.state.upgrade.run = active_run;
        overview.state.upgrade.available = version;
        overview.state.notice = if (notice) .{ .colour = .quiet, .len = "Copied 3 lines".len } else null;
        if (overview.state.notice) |*said| @memcpy(said.bytes[0..said.len], "Copied 3 lines");
        var shown = try rig.shown(width, height);
        defer shown.deinit();
        try std.testing.expect(overview.root.session == null);
        try std.testing.expect(std.mem.startsWith(u8, try shown.line(height - 1), "╰──── Settings "));
        // Settings is the list card's bottom edge, its last row; the card's side runs above it.
        try std.testing.expectEqualStrings("│", shown.screen.readCell(0, height - 2).?.char.grapheme);
        const at = view.layout(&overview.state);
        try std.testing.expectEqual(height - 1, at.settings.start);
        try std.testing.expectEqual(height, at.settings.end);
        if (notice) try std.testing.expect(std.mem.indexOf(u8, try shown.text(), "Copied 3 lines") != null);
        if (active_run) |running| if (running.takesEscape() and !notice) try std.testing.expect(std.mem.indexOf(u8, try shown.text(), "esc cancels") != null);
    };
}

test "Settings composes the Overview list at most once with and without a retained Session" {
    const Count = struct {
        fn widget(surface: vxfw.Surface, target: vxfw.Widget) usize {
            var total: usize = @intFromBool(surface.widget.eql(target));
            for (surface.children) |child| total += @This().widget(child.surface, target);
            return total;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    HostRecovery.dir = tmp.dir;
    HostRecovery.availability = .ready;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests" }, HostRecovery.operations(), &cancellation);
    defer rig.close();
    const overview = rig.overview;
    overview.hooks.scratch = HostRecovery.scratch;
    _ = try overview.event(.{ .tick = test_now_s * 1000 });
    try std.testing.expect(try rig.settle() == null);
    for ([_]bool{ false, true }) |retained| {
        if (retained) {
            try std.testing.expect(try rig.next(.{ .open = .{ .reference = "k7m2qx".* } }) == null);
        }
        defer if (retained) {
            const frontend = overview.app_session.?.frontend.?;
            frontend.stop();
            frontend.reader.join() catch {};
            overview.disposeSession(overview.app_session.?);
            overview.app_session = null;
        };
        var ctx = rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        try overview.root.openSettings(&ctx);
        for ([_]u16{ 46, 100, 140 }) |width| {
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const surface = try overview.root.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 30 }, .cell_size = .{} });
            try std.testing.expectEqual(@as(usize, 0), Count.widget(surface, overview.app_sessions.widget()));
            try std.testing.expectEqual(@as(usize, 0), Count.widget(surface, overview.app_new_session.widget()));
            try std.testing.expectEqual(@as(usize, 0), Count.widget(surface, overview.app_settings_line.widget()));
            try std.testing.expectEqual(@as(usize, 1), Count.widget(surface, overview.root.settings_page.widget()));
            var shown = try rig.shown(width, 30);
            defer shown.deinit();
            try std.testing.expect(std.mem.count(u8, try shown.text(), "Chats  Archived") <= 1);
        }
    }
}

test "Host recovery keeps the open widget drafts and scroll and starts only on an empty draft r" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ops = HostRecovery.operations();
    HostRecovery.dir = tmp.dir;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    overview.hooks.scratch = HostRecovery.scratch;
    _ = try overview.event(.{ .tick = test_now_s * 1000 });
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expect(try rig.press("list draft") == null);
    try std.testing.expect(try rig.next(.{ .open = .{ .reference = "k7m2qx".* } }) == null);
    const frontend = overview.app_session.?.frontend.?;
    defer {
        frontend.stop();
        frontend.reader.join() catch {};
        overview.disposeSession(overview.app_session.?);
        overview.app_session = null;
    }
    const child = overview.root.session.?;
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    try app_events.send(&ctx, "chat draft", overview.root.widget(), child);
    rig.screen.anchor.anchor = .{ .at = .{ .key = .{ .position = 7 }, .line = 1 } };
    const anchor = rig.screen.anchor;
    HostRecovery.availability = .stopped;
    hostLost(overview);
    try child.handleEvent(&ctx, .tick);
    try rig.lend();
    try std.testing.expect(!ctx.quit);
    try std.testing.expectEqual(HostState.stopped, overview.hostState());
    try std.testing.expectEqual(@as(usize, 0), HostRecovery.starts);
    for ([_]u16{ 140, 46 }) |width| {
        var shown = try rig.shown(width, 26);
        defer shown.deinit();
        try std.testing.expect(std.mem.indexOf(u8, try shown.text(), "▪ Host stopped ·") != null);
    }
    try std.testing.expect(overview.root.session.?.eql(child));
    try std.testing.expectEqualStrings("chat draft", frontend.input.composition().bytes);
    try std.testing.expectEqualDeep(anchor, rig.screen.anchor);
    try app_events.send(&ctx, "r", overview.root.widget(), child);
    try std.testing.expectEqualStrings("chat draftr", frontend.input.composition().bytes);
    try std.testing.expectEqual(@as(usize, 0), HostRecovery.starts);
    _ = frontend.input.replace(.{ .start = 0, .end = frontend.input.composition().bytes.len, .text = "" });
    try app_events.send(&ctx, "r", overview.root.widget(), child);
    try std.testing.expectEqual(HostState.starting, overview.hostState());
    try std.testing.expect(!try requestHostStart(overview, &ctx));
    var starting = try rig.shown(46, 26);
    defer starting.deinit();
    try std.testing.expect(std.mem.indexOf(u8, try starting.text(), "Host starting") != null);
    try rig.lend();
    try std.testing.expectEqual(@as(usize, 1), HostRecovery.starts);
    try std.testing.expect(HostRecovery.worker_id.? != std.Thread.getCurrentId());
    try std.testing.expect(hostNotice(overview) == null);
    try std.testing.expect(overview.root.session.?.eql(child));
    try std.testing.expectEqualDeep(anchor, rig.screen.anchor);
    try child.handleEvent(&ctx, .tick);
    try std.testing.expect(frontend.reader.thread != null);
    try std.testing.expect(!ctx.quit);
}

test "Host recovery failed start waits for a retry click and the line also accepts a click" {
    const ops = HostRecovery.operations();
    HostRecovery.availability = .stopped;
    HostRecovery.fail_start = true;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    _ = try overview.event(.{ .tick = test_now_s * 1000 });
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expect(try rig.hostStart() == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expectEqual(@as(usize, 1), HostRecovery.starts);
    try std.testing.expectEqual(HostState.stopped, overview.hostState());
    _ = try overview.event(.{ .tick = test_now_s * 1000 + view.list_interval_ms });
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expectEqual(@as(usize, 1), HostRecovery.starts);
    try std.testing.expectEqual(HostState.stopped, overview.hostState());
    var shown = try rig.shown(46, 26);
    defer shown.deinit();
    try std.testing.expect(std.mem.indexOf(u8, try shown.text(), "× Host stopped · refused to start · retry") != null);
    try std.testing.expect(try rig.hostStart() == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expectEqual(@as(usize, 2), HostRecovery.starts);
    HostRecovery.fail_start = false;
    var row: u16 = 0;
    while (row < shown.screen.height) : (row += 1) {
        if (std.mem.indexOf(u8, try shown.line(row), "Host stopped") != null) break;
    }
    try std.testing.expect(row < shown.screen.height);
    try std.testing.expect(try rig.click(4, row, 46, 26) == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expectEqual(@as(usize, 3), HostRecovery.starts);
    try std.testing.expect(hostNotice(overview) == null);
}

test "Host line offers restore for invalid settings with an applied document and restores before the start" {
    const Find = struct {
        fn restoreCell(rig: anytype) !struct { row: u16, col: u16 } {
            var shown = try rig.shown(46, 26);
            defer shown.deinit();
            var row: u16 = 0;
            while (row < shown.screen.height) : (row += 1) {
                const line = try shown.line(row);
                const at = std.mem.indexOf(u8, line, "restore") orelse continue;
                return .{ .row = row, .col = @import("display_text.zig").width(line[0..at], .terminal) };
            }
            return error.RestoreNotShown;
        }
    };
    const refusal = @import("start_report.zig").Failure.init(.settings_invalid, "settings: must be\na JSON document");
    const ops = HostRecovery.operations();
    HostRecovery.availability = .stopped;
    HostRecovery.forced_start = .{ .failed = .{ .kind = .child_refused, .err = error.HostStartupFailed, .refusal = refusal, .restorable = true } };
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    _ = try overview.event(.{ .tick = test_now_s * 1000 });
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expect(try rig.hostStart() == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expectEqual(@as(usize, 1), HostRecovery.starts);
    try std.testing.expectEqual(@as(?HostLaunch.Next, .retry), overview.hostNext());
    {
        var wide = try rig.shown(140, 26);
        defer wide.deinit();
        try std.testing.expect(std.mem.indexOf(u8, try wide.text(), "settings: must be a JSON document · retry · restore") != null);
    }
    {
        var narrow = try rig.shown(46, 26);
        defer narrow.deinit();
        try std.testing.expect(std.mem.indexOf(u8, try narrow.text(), "× Host stopped · retry · restore") != null);
    }
    const retry_cell = try Find.restoreCell(rig);
    // The retry target stops before the restore tail, so a click on the words starts without restoring.
    try std.testing.expect(try rig.click(4, retry_cell.row, 46, 26) == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expectEqual(@as(usize, 2), HostRecovery.starts);
    try std.testing.expectEqual(@as(usize, 0), HostRecovery.restores);
    HostRecovery.forced_start = null;
    const restore_cell = try Find.restoreCell(rig);
    try std.testing.expect(try rig.click(restore_cell.col, restore_cell.row, 46, 26) == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expectEqual(@as(usize, 1), HostRecovery.restores);
    try std.testing.expectEqual(@as(usize, 2), HostRecovery.starts_before_restore);
    try std.testing.expectEqual(@as(usize, 3), HostRecovery.starts);
    try std.testing.expect(hostNotice(overview) == null);
}

test "Host line drops restore when both keys do not fit, and a failed restore says so without starting" {
    const ops = HostRecovery.operations();
    HostRecovery.availability = .stopped;
    HostRecovery.forced_start = .{ .failed = .{ .kind = .child_refused, .err = error.HostStartupFailed, .refusal = @import("start_report.zig").Failure.init(.settings_invalid, "settings: must be well-formed JSON"), .restorable = true } };
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    _ = try overview.event(.{ .tick = test_now_s * 1000 });
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expect(try rig.hostStart() == null);
    try std.testing.expect(try rig.settle() == null);
    {
        var narrow = try rig.shown(30, 26);
        defer narrow.deinit();
        const text = try narrow.text();
        try std.testing.expect(std.mem.indexOf(u8, text, "retry") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "restore") == null);
        try std.testing.expectEqual(@as(usize, 1), overview.app_host_hover.targets.len);
    }
    HostRecovery.restore_fails = true;
    var line_row: u16 = 0;
    var restore_col: u16 = 0;
    {
        var wide = try rig.shown(140, 26);
        defer wide.deinit();
        while (line_row < wide.screen.height) : (line_row += 1) {
            const line = try wide.line(line_row);
            const at = std.mem.indexOf(u8, line, "restore") orelse continue;
            restore_col = @import("display_text.zig").width(line[0..at], .terminal);
            break;
        }
    }
    try std.testing.expect(try rig.click(restore_col, line_row, 140, 26) == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expectEqual(@as(usize, 1), HostRecovery.restores);
    try std.testing.expectEqual(@as(usize, 1), HostRecovery.starts);
    var after = try rig.shown(140, 26);
    defer after.deinit();
    const text = try after.text();
    try std.testing.expect(std.mem.indexOf(u8, text, "× Host stopped · restore failed · retry") != null);
}

test "Host line hides restore unless a settings refusal has an applied document" {
    const start_report = @import("start_report.zig");
    const cases = [_]HostLaunch{
        .{ .failed = .{ .kind = .child_refused, .err = error.HostStartupFailed, .refusal = start_report.Failure.init(.settings_invalid, "settings: must be a JSON document") } },
        .{ .failed = .{ .kind = .child_refused, .err = error.HostStartupFailed, .refusal = start_report.Failure.init(.store_locked, "another Host owns this Store"), .restorable = true } },
        .{ .failed = .{ .kind = .child_refused, .err = error.HostStartupFailed, .restorable = true } },
    };
    for (cases) |failure| {
        const ops = HostRecovery.operations();
        HostRecovery.availability = .stopped;
        HostRecovery.forced_start = failure;
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
        defer rig.close();
        const overview = rig.overview;
        _ = try overview.event(.{ .tick = test_now_s * 1000 });
        try std.testing.expect(try rig.settle() == null);
        try std.testing.expect(try rig.hostStart() == null);
        try std.testing.expect(try rig.settle() == null);
        try std.testing.expectEqual(@as(usize, 1), HostRecovery.starts);
        try std.testing.expectEqual(@as(?HostLaunch.Next, .retry), overview.hostNext());
        for ([_]u16{ 140, 46 }) |width| {
            var shown = try rig.shown(width, 26);
            defer shown.deinit();
            const text = try shown.text();
            try std.testing.expect(std.mem.indexOf(u8, text, "· retry") != null);
            try std.testing.expect(std.mem.indexOf(u8, text, "restore") == null);
        }
    }
}

test "Host recovery paused shutting down and upgrading offer no start gesture" {
    for ([_]HostRecovery.Availability{ .paused, .stopping }) |availability| {
        const ops = HostRecovery.operations();
        HostRecovery.availability = availability;
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
        defer rig.close();
        const overview = rig.overview;
        _ = try overview.event(.{ .tick = test_now_s * 1000 });
        try std.testing.expect(try rig.settle() == null);
        try std.testing.expectEqual(HostState.paused, overview.hostState());
        var ctx = rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        try std.testing.expect(!try requestHostStart(overview, &ctx));
        try std.testing.expect(try rig.hostStart() == null);
        try std.testing.expectEqual(@as(usize, 0), HostRecovery.starts);
        var shown = try rig.shown(140, 26);
        defer shown.deinit();
        const text = try shown.text();
        try std.testing.expect(std.mem.indexOf(u8, text, "▪ Host paused") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "· start") == null);
        HostRecovery.availability = .ready;
        overview.queue(.{ .host = null });
        try std.testing.expect(try rig.settle() == null);
        try std.testing.expect(hostNotice(overview) == null);
        overview.host.observation = .{ .stopped = .asked };
        overview.state.upgrade.after = .blocked;
        try std.testing.expectEqual(HostState.stopped, overview.hostState());
        try std.testing.expect(!try requestHostStart(overview, &ctx));
        try std.testing.expectEqual(@as(usize, 0), HostRecovery.starts);
    }
}

test "Host recovery availability is independent of admission pause for the whole Session service" {
    const Inspection = struct {
        fn requests(_: std.process.Init, _: client.ReadContext, _: []const u8, _: []const u8, out: *std.Io.Writer, saved: *session_reads.SavedRequests) !void {
            saved.* = .{};
            try out.writeAll("No requests.\n");
        }
    };
    for ([_]HostRecovery.Availability{ .ready, .paused, .stopping, .stopped }) |availability| {
        errdefer std.debug.print("availability={s}\n", .{@tagName(availability)});
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const ops = HostRecovery.operations();
        HostRecovery.dir = tmp.dir;
        var directory_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const directory_length = try tmp.dir.realPath(std.testing.io, &directory_buffer);
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = directory_buffer[0..directory_length] }, ops, &cancellation);
        defer rig.close();
        const overview = rig.overview;
        overview.hooks.scratch = HostRecovery.scratch;
        overview.hooks.requests = Inspection.requests;
        try std.testing.expect(try rig.next(.{ .open = .{ .reference = "k7m2qx".* } }) == null);
        const frontend = overview.app_session.?.frontend.?;
        defer {
            frontend.stop();
            frontend.reader.join() catch {};
            _ = frontend.submission.join();
            overview.disposeSession(overview.app_session.?);
            overview.app_session = null;
        }
        frontend.reading.opening.on(.{ .landed = .opening });
        frontend.pace.update(.hold);
        frontend.live.work = .{ .state = .{ .bash = .{ .since = 1, .call = 0, .description = null, .running = 1, .approvals = 1 } }, .turn = 1, .operation = 2, .first_action = 0xa };
        frontend.queue.queued = .{ .count = 1, .oldest_position = 30, .newest_admission = 9, .newest_position = 30 };
        try frontend.files.action.writePositionalAll(std.testing.io, "pending permission\n", 0);
        frontend.app_consent.apply(.{ .prepared = 0xa });
        overview.queue(.{ .host = null });
        try rig.lend();
        var ctx = rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        const child = overview.root.session.?;
        try child.handleEvent(&ctx, .tick);
        try std.testing.expectEqual(@as(?u64, 0xa), frontend.app_consent.request);
        HostRecovery.availability = availability;
        overview.queue(.{ .host = null });
        try rig.lend();
        const reachable = availability == .ready or availability == .paused;
        try std.testing.expectEqual(!reachable, hostHeld(overview));
        try child.handleEvent(&ctx, .tick);
        try std.testing.expectEqual(if (reachable) @as(?u64, 0xa) else null, frontend.app_consent.request);
        try std.testing.expectEqual(reachable, frontend.app_input.permission != null);
        try std.testing.expectEqual(@as(u64, 1), frontend.queue.queued.count);
        try std.testing.expectEqual(@as(u64, 1), frontend.live.work.state.bash.running);
        // Readers here scan a Store that does not exist, so each one fails as soon as it runs.
        // Retire the feed read before polling, so no tick can settle it and the poll owns the next read.
        try std.testing.expectEqual(reachable, frontend.reader.thread != null);
        frontend.reader.cancel();
        frontend.reader.join() catch {};
        frontend.pace.update(.poll_now);
        try child.handleEvent(&ctx, .tick);
        try std.testing.expectEqual(reachable, frontend.reader.thread != null);
        frontend.reader.cancel();
        frontend.reader.join() catch {};
        frontend.pending.queueCommand("/requests");
        frontend.pace.update(.hold);
        try child.handleEvent(&ctx, .tick);
        try std.testing.expectEqual(reachable, frontend.inspection.running());
        try std.testing.expectEqual(!reachable, frontend.pending.command() != null);
        frontend.reader.cancel();
        frontend.reader.join() catch {};
        frontend.inspection.busy = false;
        _ = frontend.pending.takeCommand();
        frontend.app_consent.apply(.withdraw);
        frontend.app_input.permission = null;
        rig.screen.withdrawAction();
        frontend.live.work.first_action = null;
        try app_events.send(&ctx, "another Message\r", overview.root.widget(), child);
        try std.testing.expectEqual(reachable, frontend.submission.core.intent != null);
        try std.testing.expectEqualStrings(if (reachable) "" else "another Message", frontend.input.composition().bytes);
        try std.testing.expectEqual(@as(usize, 0), HostRecovery.starts);
    }
}

test "Host recovery waits across upgrade swap and reobservation before offering a start" {
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests" }, HostRecovery.operations(), &cancellation);
    defer rig.close();
    const overview = rig.overview;
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    try std.testing.expect(overview.state.upgrade.start());
    HostRecovery.availability = .stopped;
    try std.testing.expect(try overview.takeHostRead(overview.ops.host(overview), null) == null);
    try std.testing.expect(hostHeld(overview));
    try std.testing.expectEqual(HostState.paused, overview.hostState());
    try std.testing.expect(!try requestHostStart(overview, &ctx));
    overview.state.upgrade.run = null;
    overview.state.upgrade.after = .reobserving;
    try std.testing.expectEqual(HostState.stopped, overview.hostState());
    try std.testing.expect(!try requestHostStart(overview, &ctx));
    _ = try view.testWalk(&overview.state);
    try std.testing.expect(try overview.event(.{ .list = .{ .page = .{ .rows = &.{}, .answer = .{ .delta = .full, .since = .{ .instance = @splat(1), .generation = 1 } } } } }) == null);
    try std.testing.expect(!overview.state.holdsHost());
    try std.testing.expectEqual(HostState.paused, overview.hostState());
    try std.testing.expect(!try requestHostStart(overview, &ctx));
    HostRecovery.availability = .stopping;
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expect(hostHeld(overview));
    try std.testing.expectEqual(std.meta.Tag(host_facts.Observation).unavailable, std.meta.activeTag(overview.host.observation));
    try std.testing.expectEqual(HostState.paused, overview.hostState());
    try std.testing.expect(!try requestHostStart(overview, &ctx));
    HostRecovery.availability = .ready;
    try std.testing.expect(try overview.takeHostRead(overview.ops.host(overview), null) == null);
    try std.testing.expect(!hostHeld(overview));
    try std.testing.expect(hostNotice(overview) == null);
    HostRecovery.availability = .stopped;
    try std.testing.expect(try overview.takeHostRead(overview.ops.host(overview), null) == null);
    try std.testing.expectEqual(HostState.stopped, overview.hostState());
    try std.testing.expectEqual(@as(usize, 0), HostRecovery.starts);
}

test "Host recovery derives launch progress from job custody without copying reachability" {
    const Busy = struct {
        fn run(_: *anyopaque, task: *ClientTask) !void {
            while (!task.cancellation.stopped.load(.acquire)) std.Thread.yield() catch {};
            return error.Cancelled;
        }
    };
    const ops = HostRecovery.operations();
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    HostRecovery.availability = .stopped;
    try std.testing.expect(try overview.takeHostRead(overview.ops.host(overview), null) == null);
    try overview.worker.start(std.testing.io, overview, Busy.run);
    defer {
        overview.worker.cancel();
        overview.worker.join() catch {};
    }
    try std.testing.expect(try requestHostStart(overview, &ctx));
    try std.testing.expect(overview.hostStarting());
    try std.testing.expectEqual(HostState.starting, overview.hostState());
    try std.testing.expect(!try requestHostStart(overview, &ctx));
    try std.testing.expectEqual(@as(usize, 0), HostRecovery.starts);
    for ([_]HostRecovery.Availability{ .paused, .ready }) |availability| {
        HostRecovery.availability = availability;
        const read = overview.ops.host(overview);
        try std.testing.expect(try overview.takeHostRead(read, null) == null);
        try std.testing.expectEqual(read.observation.facts(), overview.state.host);
        try std.testing.expect(!hostHeld(overview));
        try std.testing.expect(overview.hostStarting());
        try std.testing.expectEqual(HostState.starting, overview.hostState());
        try std.testing.expect(!try requestHostStart(overview, &ctx));
    }
    overview.worker.cancel();
    overview.worker.join() catch {};
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expectEqual(@as(usize, 1), HostRecovery.starts);
    try std.testing.expect(!overview.hostStarting());
    try std.testing.expectEqual(HostState.ready, overview.hostState());
    hostLost(overview);
    try std.testing.expect(hostHeld(overview));
    try std.testing.expectEqual(HostState.paused, overview.hostState());
    try std.testing.expect(!try requestHostStart(overview, &ctx));
    try std.testing.expectEqual(@as(usize, 1), HostRecovery.starts);
}

test "SUI-133 Host recovery renders the launch result cause without confusing failure and reachability" {
    const Handover = struct {
        fn summary(outcome: @import("host_activation.zig").Outcome) HostLaunch {
            return selectedSummary(.{ .outcome = outcome });
        }
        fn refusal(failure: @import("start_report.zig").Failure) HostLaunch {
            var result: @import("host_launch.zig").Result = .failed(.child_refused, error.HostStartupFailed);
            result.outcome.failed.detail = .{ .refusal = failure };
            return result.summary();
        }
        fn selectedSummary(selected: @import("host_activation.zig").Selected) HostLaunch {
            var result: @import("host_launch.zig").Result = .failed(.setup, error.HostRestartFailed);
            result.outcome.failed.detail = .{ .handover = selected };
            return result.summary();
        }
    };
    const Case = struct { launch: HostLaunch, words: []const u8, retry: bool = false, narrow: ?[]const u8 = null };
    const cases = [_]Case{
        .{ .launch = .{ .ready = {} }, .words = "" },
        .{ .launch = .{ .failed = .{ .kind = .os_launch, .err = error.HostLaunchFailed } }, .words = "could not start", .retry = true },
        .{ .launch = .{ .failed = .{ .kind = .child_refused, .err = error.HostStartupFailed } }, .words = "refused to start", .retry = true },
        .{ .launch = Handover.refusal(.init(.settings_invalid, "settings: must be\na JSON document")), .words = "settings: must be a JSON document", .retry = true, .narrow = "settings invalid" },
        .{ .launch = Handover.refusal(.init(.store_locked, "another Host owns this Store")), .words = "refused to start", .retry = true },
        .{ .launch = .{ .failed = .{ .kind = .readiness_timeout, .err = error.HostReadinessUnconfirmed } }, .words = "start timed out", .retry = true },
        .{ .launch = .{ .failed = .{ .kind = .store_identity, .err = error.StoreIdentityMismatch } }, .words = "not the same Store" },
        .{ .launch = .{ .failed = .{ .kind = .incompatible, .err = error.IncompatibleHost } }, .words = "different Rui version" },
        .{ .launch = .{ .failed = .{ .kind = .provider_unserved, .err = error.HostModelUnavailable } }, .words = "does not serve this provider" },
        .{ .launch = .{ .failed = .{ .kind = .store_format, .err = error.HostStartupFailed } }, .words = "needs a compatible Rui" },
        .{ .launch = Handover.summary(.{ .refused = .{ .stage = .checking, .failure = @import("start_report.zig").Failure.init(.settings_invalid, "invalid") } }), .words = "settings refused", .retry = true },
        .{ .launch = Handover.summary(.{ .failed = .stopping }), .words = "stop failed", .retry = true },
        .{ .launch = Handover.summary(.{ .unconfirmed = .awaiting_retirement }), .words = "retire unconfirmed", .retry = true },
        .{ .launch = Handover.summary(.{ .unconfirmed = .starting }), .words = "start unconfirmed", .retry = true },
        .{ .launch = Handover.summary(.{ .unconfirmed = .verifying }), .words = "verify unconfirmed", .retry = true },
        .{ .launch = Handover.selectedSummary(.{ .failed = .of(.observation, error.OutOfMemory) }), .words = "observation failed", .retry = true },
        .{ .launch = Handover.selectedSummary(.{ .failed = .of(.selection, error.NoVerifiedRelease) }), .words = "build unverified", .retry = true },
    };
    for (cases) |case| for ([_]HostRecovery.Availability{ .ready, .stopping, .stopped }) |after| {
        errdefer std.debug.print("after={s} words={s}\n", .{ @tagName(after), case.words });
        var cancellation: client.Cancellation = .{};
        const ops = HostRecovery.operations();
        HostRecovery.availability = .stopped;
        HostRecovery.forced_start = case.launch;
        HostRecovery.after_start = after;
        const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
        defer rig.close();
        const overview = rig.overview;
        overview.queue(.{ .host = null });
        try std.testing.expect(try rig.settle() == null);
        try std.testing.expect(try rig.hostStart() == null);
        try std.testing.expect(try rig.settle() == null);
        try std.testing.expectEqual(@as(usize, 1), HostRecovery.starts);
        try std.testing.expectEqual(after != .ready, hostHeld(overview));
        const failure = case.launch == .failed;
        if (after == .ready) {
            var first = try rig.shown(140, 26);
            defer first.deinit();
            const text = try first.text();
            try std.testing.expectEqual(!failure and case.words.len != 0, std.mem.indexOf(u8, text, "✓ Host ready · ") != null);
            try std.testing.expect(std.mem.indexOf(u8, text, "× Host") == null);
        }
        const detail = case.words.len != 0 and after != .ready;
        const next: ?HostLaunch.Next = if (after != .stopped) null else if (failure) (if (case.retry) .retry else null) else .start;
        try std.testing.expectEqual(next, overview.hostNext());
        overview.queue(.{ .host = null });
        try std.testing.expect(try rig.settle() == null);
        try std.testing.expectEqual(@as(usize, 1), HostRecovery.starts);
        for ([_]u16{ 140, 46 }) |width| {
            var shown = try rig.shown(width, 26);
            defer shown.deinit();
            const text = try shown.text();
            // In the 44 cells inside a 46-column card a long cause is clipped with an ellipsis rather than wrapped.
            const clipped = clipped: {
                var lines = std.mem.splitScalar(u8, text, '\n');
                while (lines.next()) |line| if (std.mem.indexOf(u8, line, " Host ") != null) break :clipped width < 100 and std.mem.indexOf(u8, line, "…") != null;
                break :clipped false;
            };
            const words = if (width < 100) case.narrow orelse case.words else case.words;
            if (words.len != 0 and !clipped) try std.testing.expectEqual(detail, std.mem.indexOf(u8, text, words) != null);
            try std.testing.expectEqual(next == .retry, std.mem.indexOf(u8, text, "· retry") != null);
            // `start` ends the Host line: only ground and the card's side follow it.
            const start_last = start: {
                const at = std.mem.indexOf(u8, text, "· start") orelse break :start false;
                const end = std.mem.indexOfScalarPos(u8, text, at, '\n') orelse text.len;
                break :start std.mem.eql(u8, std.mem.trim(u8, text[at + "· start".len .. end], " "), "│");
            };
            try std.testing.expectEqual(next == .start, start_last);
            if (after != .ready) try std.testing.expect(std.mem.indexOf(u8, text, if (after == .stopped) "Host stopped" else "Host paused") != null);
            if (failure and after != .ready) try std.testing.expect(std.mem.indexOf(u8, text, "× Host") != null);
            try std.testing.expect(std.mem.indexOf(u8, text, "rui host") == null);
            try std.testing.expect(std.mem.indexOf(u8, text, "HostStartupFailed") == null);
        }
        overview.state.upgrade.after = .blocked;
        try std.testing.expect(overview.hostNext() == null);
        var held = try rig.shown(140, 26);
        defer held.deinit();
        const text = try held.text();
        try std.testing.expectEqual(after == .stopping, std.mem.indexOf(u8, text, "▪ Host paused") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "· retry") == null);
    };
}

/// Reads the Host once for the Overview's facts. A Host that is not up fails the roster's
/// next read too, which sends host_link after the Host; its read decides a restart, which is
/// queued but not run.
fn readHostOnce(rig: *Rig) !void {
    const overview = rig.overview;
    std.debug.assert(overview.commands.queued().len == 0 and overview.worker.thread == null);
    overview.queue(.{ .host = null });
    try overview.dispatch(.all);
    try rig.answered();
    try std.testing.expect(try rig.next(try overview.complete()) == null);
    if (overview.host.observation == .ready) return;
    try walkSoon(overview);
    for (0..6) |_| {
        if (overview.commands.queued().len == 0 or std.meta.activeTag(overview.commands.queued()[0]) == .start_host) return;
        try overview.dispatch(.all);
        try rig.answered();
        try std.testing.expect(try rig.next(try overview.complete()) == null);
    }
}

test "only the Host read host_link asked for answers it; a facts read that says up does not" {
    const ops = HostRecovery.operations();
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    _ = try overview.event(.{ .tick = test_now_s * 1000 });
    try std.testing.expect(try rig.settle() == null);
    HostRecovery.availability = .stopped;
    HostRecovery.last_stop = .unasked;
    // The walk fails, so host_link asks after the Host and that read is queued with its ticket.
    try walkSoon(overview);
    try overview.dispatch(.all);
    try std.testing.expect(overview.job == .list);
    try rig.answered();
    try std.testing.expect(try rig.next(try overview.complete()) == null);
    try std.testing.expectEqual(@as(usize, 1), overview.commands.queued().len);
    try std.testing.expect(overview.commands.queued()[0].host != null);
    // A read taken before host_link asked (here, while the Host was up) shows its facts and answers nothing.
    HostRecovery.availability = .ready;
    try std.testing.expect(try overview.takeHostRead(overview.ops.host(overview), null) == null);
    try std.testing.expectEqual(@as(usize, 1), overview.commands.queued().len);
    try std.testing.expect(overview.commands.queued()[0] == .host);
    // The asked read sees the Host stopped unasked, and host_link starts it.
    HostRecovery.availability = .stopped;
    try overview.dispatch(.all);
    try rig.answered();
    try std.testing.expect(try rig.next(try overview.complete()) == null);
    try std.testing.expect(overview.commands.queued().len == 1 and std.meta.activeTag(overview.commands.queued()[0]) == .start_host);
}

test "a Host loss a chat reports is read by host_link's probe alone, so no stopped frame comes before the start" {
    const Pair = struct {
        var peer: std.posix.fd_t = -1;
        fn dial(_: *Self, _: client.Requests, _: ?*const [16]u8) !Dialed {
            var sockets: [2]std.posix.fd_t = undefined;
            if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &sockets) != 0) return error.TestUnexpectedResult;
            peer = sockets[1];
            return .{ .line = .{ .socket = sockets[0] } };
        }
        fn noStoppedFrame(rig: *Rig) !void {
            try std.testing.expect(rig.overview.hostState() != .stopped);
            var shown = try rig.shown(46, 26);
            defer shown.deinit();
            try std.testing.expect(std.mem.indexOf(u8, try shown.text(), "Host stopped") == null);
        }
    };
    var ops = HostRecovery.operations();
    ops.dial = Pair.dial;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    _ = try overview.event(.{ .tick = test_now_s * 1000 });
    try std.testing.expect(try rig.settle() == null);
    const line_ticket = overview.line_ticket orelse return error.TestUnexpectedResult;
    try std.testing.expect(overview.line != null);

    // The Host crashes unasked; a chat's read sees it before the line does.
    HostRecovery.availability = .stopped;
    HostRecovery.last_stop = .unasked;
    hostLost(overview);
    try std.testing.expectEqual(HostState.paused, overview.hostState());
    try Pair.noStoppedFrame(rig);

    // host_link heard it at once: it dropped the line and queued the one Host read, which the next service sends.
    try std.testing.expect(overview.line == null);
    _ = try service(overview);
    try std.testing.expect(overview.worker.thread != null and overview.job == .host);
    try Pair.noStoppedFrame(rig);

    // The line's close arrives late, while that read is still out.
    _ = std.c.close(Pair.peer);
    try std.testing.expect(try overview.event(.{ .link = .{ .closed = line_ticket } }) == null);

    // The read in flight says stopped: it is the one that starts the Host, so the frame says starting.
    try rig.answered();
    try std.testing.expect(try rig.next(try overview.complete()) == null);
    try Pair.noStoppedFrame(rig);
    try std.testing.expectEqual(HostState.starting, overview.hostState());
    // host_link dropped the line on the loss, so the late close asked for no second read.
    try std.testing.expect(overview.line == null);
    for (overview.commands.queued()) |queued| try std.testing.expect(queued != .host);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expectEqual(@as(usize, 1), HostRecovery.starts);
    try Pair.noStoppedFrame(rig);
}

test "host_link hears a chat's Host loss at once, so leaving the chat first still probes once and a later chat closes no line" {
    const LossLine = struct {
        var peers: [2]std.posix.fd_t = .{ -1, -1 };
        var dials: usize = 0;
        fn dial(_: *Self, _: client.Requests, _: ?*const [16]u8) !Dialed {
            var sockets: [2]std.posix.fd_t = undefined;
            if (dials == peers.len or std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &sockets) != 0) return error.TestUnexpectedResult;
            peers[dials] = sockets[1];
            dials += 1;
            return .{ .line = .{ .socket = sockets[0] } };
        }
        fn hostReads(overview: *const Self) usize {
            var count: usize = 0;
            for (overview.commands.queued()) |queued| if (queued == .host) {
                count += 1;
            };
            return count;
        }
    };
    LossLine.dials = 0;
    defer for (LossLine.peers[0..LossLine.dials]) |peer| {
        _ = std.c.close(peer);
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ops = HostRecovery.operations();
    HostRecovery.dir = tmp.dir;
    ops.dial = LossLine.dial;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    overview.hooks.scratch = HostRecovery.scratch;
    defer {
        if (overview.app_session) |open| {
            open.frontend.?.stop();
            open.frontend.?.reader.join() catch {};
            overview.disposeSession(open);
            overview.app_session = null;
        }
        for (overview.retired.items) |retired| overview.disposeSession(retired.left);
        overview.retired.deinit(std.testing.allocator);
        overview.retired = .empty;
    }
    _ = try overview.event(.{ .tick = test_now_s * 1000 });
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expect(overview.line != null);
    try std.testing.expect(try rig.next(.{ .open = .{ .reference = "k7m2qx".* } }) == null);

    // The chat reports the crash and is left before any service runs.
    HostRecovery.availability = .stopped;
    HostRecovery.last_stop = .unasked;
    hostLost(overview);
    try std.testing.expect(overview.line == null);
    try std.testing.expectEqual(@as(usize, 1), LossLine.hostReads(overview));
    const probe = host_link.testProbe(&overview.state.link) orelse return error.TestUnexpectedResult;
    for (overview.commands.queued()) |queued| if (queued == .host) try std.testing.expectEqual(@as(?host_link.Ticket, probe), queued.host);
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    overview.app_session.?.frontend.?.presence = .{ .leaving = .returned };
    try appSessionLeft(overview, &ctx, .returned);
    try std.testing.expect(overview.app_session == null);

    // That one probe starts the Host once.
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expectEqual(@as(usize, 1), HostRecovery.starts);
    try std.testing.expectEqual(HostState.ready, overview.hostState());

    // host_link redials after its backoff and holds a new line.
    const redial_at = host_link.deadline(&overview.state.link) orelse return error.TestUnexpectedResult;
    _ = try overview.event(.{ .tick = redial_at });
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expectEqual(@as(usize, 2), LossLine.dials);
    const line_ticket = overview.line_ticket;
    try std.testing.expect(overview.line != null);

    // A later chat's service owes host_link nothing: the new line stays open and nothing is read again.
    try std.testing.expect(try rig.next(.{ .open = .{ .reference = "k7m2qx".* } }) == null);
    try rig.lend();
    try std.testing.expect(overview.line != null);
    try std.testing.expectEqual(line_ticket, overview.line_ticket);
    try std.testing.expectEqual(@as(usize, 2), LossLine.dials);
    try std.testing.expectEqual(@as(usize, 1), HostRecovery.starts);
}

test "a Host that stopped unasked starts again once by itself; any other stop waits for a click" {
    const Case = struct { availability: HostRecovery.Availability = .stopped, last_stop: platform.StoreLease.LastStop, upgrading: bool = false, starts: usize };
    const cases = [_]Case{
        .{ .last_stop = .unasked, .starts = 1 },
        .{ .last_stop = .asked, .starts = 0 },
        .{ .last_stop = .unknown, .starts = 0 },
        .{ .last_stop = .unasked, .upgrading = true, .starts = 0 },
        .{ .last_stop = .asked, .upgrading = true, .starts = 0 },
        .{ .last_stop = .unknown, .upgrading = true, .starts = 0 },
        .{ .availability = .stopping, .last_stop = .unasked, .starts = 0 },
        .{ .availability = .incompatible, .last_stop = .unasked, .starts = 0 },
        .{ .availability = .unreadable, .last_stop = .unasked, .starts = 0 },
    };
    for (cases) |case| {
        errdefer std.debug.print("case {any}\n", .{case});
        const ops = HostRecovery.operations();
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
        defer rig.close();
        const overview = rig.overview;
        _ = try overview.event(.{ .tick = test_now_s * 1000 });
        try std.testing.expect(try rig.settle() == null);
        try std.testing.expect(hostNotice(overview) == null);
        if (case.upgrading) overview.state.upgrade.after = .blocked;
        HostRecovery.availability = case.availability;
        HostRecovery.last_stop = case.last_stop;
        try readHostOnce(rig);
        if (case.starts == 1) {
            try std.testing.expectEqual(HostState.starting, overview.hostState());
            var starting = try rig.shown(46, 26);
            defer starting.deinit();
            const text = try starting.text();
            try std.testing.expect(std.mem.indexOf(u8, text, "Host starting") != null);
            try std.testing.expect(std.mem.indexOf(u8, text, "r start") == null);
        } else {
            const held: HostState = switch (case.availability) {
                .stopped => .stopped,
                .stopping => .paused,
                .incompatible => .incompatible,
                .unreadable => .unreadable,
                .ready, .paused => unreachable,
            };
            try std.testing.expectEqual(held, overview.hostState());
        }
        try std.testing.expect(try rig.settle() == null);
        try std.testing.expectEqual(case.starts, HostRecovery.starts);
        if (case.starts == 1) {
            try std.testing.expect(HostRecovery.worker_id.? != std.Thread.getCurrentId());
            try std.testing.expect(hostNotice(overview) == null);
        } else if (!case.upgrading and case.availability == .stopped) {
            var shown = try rig.shown(46, 26);
            defer shown.deinit();
            try std.testing.expect(std.mem.indexOf(u8, try shown.text(), "▪ Host stopped ·") != null);
        }
    }
}

test "the automatic start is spent once per run: a second crash and a failed start leave retry" {
    {
        const ops = HostRecovery.operations();
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
        defer rig.close();
        const overview = rig.overview;
        _ = try overview.event(.{ .tick = test_now_s * 1000 });
        try std.testing.expect(try rig.settle() == null);
        HostRecovery.last_stop = .unasked;
        HostRecovery.availability = .stopped;
        try readHostOnce(rig);
        try std.testing.expect(try rig.settle() == null);
        try std.testing.expectEqual(@as(usize, 1), HostRecovery.starts);
        try std.testing.expect(hostNotice(overview) == null);
        HostRecovery.availability = .stopped;
        try readHostOnce(rig);
        try std.testing.expectEqual(HostState.stopped, overview.hostState());
        try std.testing.expect(try rig.settle() == null);
        try std.testing.expectEqual(@as(usize, 1), HostRecovery.starts);
        var shown = try rig.shown(46, 26);
        defer shown.deinit();
        try std.testing.expect(std.mem.indexOf(u8, try shown.text(), "▪ Host stopped ·") != null);
        try std.testing.expect(try rig.hostStart() == null);
        try std.testing.expect(try rig.settle() == null);
        try std.testing.expectEqual(@as(usize, 2), HostRecovery.starts);
        try std.testing.expect(hostNotice(overview) == null);
    }
    {
        const ops = HostRecovery.operations();
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
        defer rig.close();
        const overview = rig.overview;
        _ = try overview.event(.{ .tick = test_now_s * 1000 });
        try std.testing.expect(try rig.settle() == null);
        HostRecovery.last_stop = .unasked;
        HostRecovery.availability = .stopped;
        HostRecovery.fail_start = true;
        try readHostOnce(rig);
        try std.testing.expect(try rig.settle() == null);
        try std.testing.expectEqual(@as(usize, 1), HostRecovery.starts);
        try std.testing.expectEqual(HostState.stopped, overview.hostState());
        for (0..2) |_| {
            try readHostOnce(rig);
            try std.testing.expect(try rig.settle() == null);
        }
        try std.testing.expectEqual(@as(usize, 1), HostRecovery.starts);
        var shown = try rig.shown(46, 26);
        defer shown.deinit();
        const text = try shown.text();
        try std.testing.expectEqual(HostLaunch.Failure.Kind.child_refused, overview.host.launch.?.failed.kind);
        try std.testing.expect(std.mem.indexOf(u8, text, "× Host stopped · ") != null and std.mem.indexOf(u8, text, " · retry") != null);
    }
}

test "Host recovery retains a worker failure in the same typed launch result" {
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests" }, HostRecovery.operations(), &cancellation);
    defer rig.close();
    const overview = rig.overview;
    overview.host.observation = .{ .stopped = .asked };
    overview.job = .{ .start_host = .{} };
    try std.testing.expect(try overview.deliver(error.SystemResources) == null);
    try std.testing.expectEqual(HostLaunch.Failure.Kind.worker, overview.host.launch.?.failed.kind);
    try std.testing.expectEqual(error.SystemResources, overview.host.launch.?.failed.err);
    var shown = try rig.shown(46, 26);
    defer shown.deinit();
    try std.testing.expect(std.mem.indexOf(u8, try shown.text(), "Host stopped · could not start · retry") != null);
}

test "before the first Host read the screen says nothing about the Host and holds no Session" {
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests" }, HostRecovery.operations(), &cancellation);
    defer rig.close();
    const overview = rig.overview;
    overview.host.observation = .unread;
    try std.testing.expectEqual(HostState.ready, overview.hostState());
    try std.testing.expect(hostNotice(overview) == null);
    try std.testing.expect(!hostHeld(overview));
    try std.testing.expect(overview.hostNext() == null);
    var shown = try rig.shown(46, 26);
    defer shown.deinit();
    try std.testing.expect(std.mem.indexOf(u8, try shown.text(), "Host") == null);
    hostLost(overview);
    try std.testing.expect(hostHeld(overview));
    try std.testing.expectEqual(HostState.paused, overview.hostState());
}

test "a listing failure under a conversation ends the overview once the terminal is restored" {
    var ops = fake_operations;
    ops.list = struct {
        fn list(_: *Self, _: client.Requests, _: protocol_reply.SessionListCursor, _: protocol.SessionArchiveFilter, _: *protocol_reply.SessionListPage) !?protocol_reply.ReadFailure {
            return readFailure("canonical_store_failure");
        }
    }.list;
    ops.open = openSession;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const store = root[0..try tmp.dir.realPath(std.testing.io, &root)];
    const Scratch = struct {
        var dir: std.Io.Dir = undefined;
        var count: u8 = 0;
        fn scratch(init: std.process.Init) !std.Io.File {
            count += 1;
            return dir.createFile(init.io, &.{'a' + count}, .{ .read = true });
        }
    };
    Scratch.dir = tmp.dir;
    Scratch.count = 0;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = store, .workspace = "/work", .home = "/home", .directory = store }, ops, &cancellation);
    defer rig.close();
    rig.overview.hooks.scratch = Scratch.scratch;
    const overview = rig.overview;
    try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 }) == null);
    try rig.untilListQueued();
    try overview.dispatch(.all);
    try std.testing.expectEqual(Job.list, std.meta.activeTag(overview.job));
    try rig.answered();
    try std.testing.expect(try rig.next(.{ .open = .{ .reference = "k7m2qx".* } }) == null);
    try std.testing.expect(overview.app_session.?.frontend != null);
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    try std.testing.expectError(error.CanonicalStoreFailure, appEvent(overview, &ctx, .tick));
    var buffer: [4096]u8 = undefined;
    const written = try finishedWith(rig, error.CanonicalStoreFailure, error.CanonicalStoreFailure, &buffer);
    try std.testing.expectEqualStrings("", written);
}

test "App sets the terminal title once per change, with how many Sessions need the person" {
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests", .provider = "codex", .model = "gpt-5.5" }, fake_operations, &cancellation);
    defer rig.close();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    try appEvent(rig.overview, &ctx, .tick);
    try appEvent(rig.overview, &ctx, .tick);
    _ = try rig.settle();
    rig.overview.state.summary.counts.needs_you = 2;
    try appEvent(rig.overview, &ctx, .tick);
    var titles: std.ArrayList([]const u8) = .empty;
    for (ctx.cmds.items) |command| if (command == .set_title) try titles.append(arena.allocator(), command.set_title);
    try std.testing.expectEqual(@as(usize, 2), titles.items.len);
    try std.testing.expectEqualStrings("rui", titles.items[0]);
    try std.testing.expectEqualStrings("rui · 2 needs you", titles.items[1]);
}

test "a stop captured and then not sent keeps its handle, here and on departure" {
    var ops = fake_operations;
    ops.stop = struct {
        fn stop(_: *Self, _: client.Requests, _: client.SessionStopInput, reply: *Reply) !void {
            const Sent = client.Stepped(client.MutationSendError, protocol_reply.MutationReply);
            return reply.record(Sent{ .failed = .{ .step = .connect, .err = error.FileNotFound } }, "stop-handle");
        }
    }.stop;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
    defer rig.close();
    try std.testing.expect(try rig.overview.event(.{ .tick = test_now_s * 1000 }) == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expect(try rig.press("\x1b[H\x1b[B\x1b[B\x18\x18") == null);
    try std.testing.expect(try rig.settle() == null);
    try say_text.expect("! k7m2qx stop unsure; details on exit", rig.overview.state.notice.?.said());
    var buffer: [1024]u8 = undefined;
    try std.testing.expectEqualStrings("rui: Not sure k7m2qx stopped. Check with: rui request recover stop-handle\n", try finishedGuidance(rig, &buffer));
}

test "leaving with a stop still queued says it was not sent" {
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests" }, fake_operations, &cancellation);
    defer rig.close();
    try std.testing.expect(try rig.overview.event(.{ .tick = test_now_s * 1000 }) == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expect((try rig.press("\x1b[H\x1b[B\x1b[B\x18\x18\x03")).? == .overview);
    var buffer: [1024]u8 = undefined;
    try std.testing.expectEqualStrings("rui: k7m2qx was not stopped.\n", try finishedGuidance(rig, &buffer));
    try std.testing.expectEqual(@as(usize, 0), Seen.now.stops);
}

fn openOverview() !*Rig {
    const Shared = struct {
        var cancellation: client.Cancellation = .{};
    };
    return Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests" }, fake_operations, &Shared.cancellation);
}

fn openListed() !*Rig {
    const rig = try openOverview();
    errdefer rig.close();
    Seen.now.listed = listed_references.len;
    try std.testing.expect(try rig.overview.event(.{ .tick = test_now_s * 1000 }) == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expectEqual(listed_references.len, view.Lines.count(&rig.overview.state));
    try std.testing.expect(try rig.press("\x1b[H\x1b[B\x1b[B\x1b[B\x1b[B") == null);
    try std.testing.expectEqual(shownRow(rig, 2), rig.overview.state.cursor.selected.session);
    return rig;
}

/// Archives a chat the way Chat info and /archive do: the conversation's archive input, with no key left to press.
fn archiveChat(rig: *Rig, reference: view.Reference) !void {
    try std.testing.expect(try rig.overview.event(.{ .conversed = .{ .reference = reference, .work = .working, .input = .{ .archive = .active } } }) == null);
}

fn shownRow(rig: *const Rig, at: usize) view.Reference {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var rows: usize = 0;
    for (0..view.Lines.count(&rig.overview.state)) |line| {
        const target = (view.Lines.at(arena.allocator(), &rig.overview.state, line, 40, rig.overview.caps, 0) catch unreachable).?.target orelse continue;
        if (rows == at) return target.open;
        rows += 1;
    }
    unreachable;
}

test "Shift-Up and Shift-Down select the row above and below after ignored input" {
    const rig = try openListed();
    defer rig.close();
    for ([_][]const u8{ "", "two lines", "junk\xff" }) |draft| {
        for ([_]struct { bytes: []const u8, row: usize }{
            .{ .bytes = "\x1b[1;2A", .row = 1 },
            .{ .bytes = "\x1b[1;2:1A", .row = 1 },
            .{ .bytes = "\x1b[1;2B", .row = 3 },
            .{ .bytes = "\x1b[1;2:1B", .row = 3 },
        }) |case| {
            errdefer std.debug.print("draft={s} key={s}\n", .{ draft, case.bytes[1..] });
            try std.testing.expect(try rig.press(draft) == null);
            rig.overview.state.cursor.selected = .{ .session = shownRow(rig, 2) };
            try std.testing.expect(try rig.press(case.bytes) == null);
            try std.testing.expectEqualStrings(&shownRow(rig, case.row), &(if (rig.overview.state.cursor.selected == .session) rig.overview.state.cursor.selected.session else return error.TestExpectedSelection));
        }
    }
}

fn statusRowsShown(shown: *Shown, first: u16, end: u16) ![]const []const u8 {
    const rows = try shown.arena.allocator().alloc([]const u8, end - first);
    // Status rows sit inside the list card: its sides are not part of the row.
    for (rows, first..) |*row, at| row.* = std.mem.trim(u8, cardInside(try shown.line(@intCast(at))), " ");
    return rows;
}

/// A drawn row of the list card without the card's sides.
fn cardInside(line: []const u8) []const u8 {
    const side = "│";
    const left = if (std.mem.startsWith(u8, line, side)) line[side.len..] else line;
    const trimmed = std.mem.trimEnd(u8, left, " ");
    return if (std.mem.endsWith(u8, trimmed, side)) trimmed[0 .. trimmed.len - side.len] else left;
}

test "Footer notice domain uses production clipping sanitization and colour" {
    const overflowing = "01234567890123456789012345678901234567890123456789" ++
        "01234567890123456789012345678901234567890123456789" ++
        "01234567890123456789012345678901234567890123456789" ++
        "01234567890123456789012345678901234567890123456789";
    const cases = [_]struct { raw: []const u8, displayed: []const u8 }{
        .{ .raw = "Configured.", .displayed = "Configured." },
        .{ .raw = overflowing, .displayed = overflowing },
        .{ .raw = "Saved.\nNext", .displayed = "Saved. Next" },
        .{ .raw = "Saved.\rNext", .displayed = "Saved. Next" },
        .{ .raw = "First\nSecond\rThird\x1b", .displayed = "First Second Third\\x1b" },
        .{ .raw = "Not created: model_required", .displayed = "Not created: model_required" },
        .{ .raw = "Configured.\n! label saved locally only", .displayed = "Configured. ! label saved locally only" },
    };
    const rig = try openListed();
    defer rig.close();
    for ([_]Caps.Depth{ .direct, .indexed, .none }) |depth| for ([_]view.Colour{ .quiet, .attention }) |colour| for (cases) |case| for ([_]u16{ 40, 46, 99, 140 }) |width| {
        errdefer std.debug.print("depth={s}, colour={s}, width={d}, notice={s}\n", .{ @tagName(depth), @tagName(colour), width, case.raw });
        rig.overview.caps.depth = depth;
        var notice: view.Notice = .{ .colour = colour, .len = case.raw.len };
        @memcpy(notice.bytes[0..notice.len], case.raw);
        rig.overview.state.notice = notice;
        var shown = try rig.shown(width, 24);
        defer shown.deinit();
        var drawn_buffer: [1024]u8 = undefined;
        const drawn = try std.fmt.bufPrint(&drawn_buffer, "{s}{s}", .{ if (colour == .attention) "! " else "", case.displayed });
        // The footer runs inside the list card, whose sides take the outermost columns; Settings is its bottom edge.
        const inside = width - 2;
        const visible = drawn[0..@min(drawn.len, inside)];
        const footer_row = view.layout(&rig.overview.state).settings.start - 1;
        const footer = cardInside(try shown.line(footer_row));
        try std.testing.expectEqual(@as(u16, 23), footer_row + 1);
        try std.testing.expectEqualStrings("╰", shown.screen.readCell(0, footer_row + 1).?.char.grapheme);
        try std.testing.expectEqualStrings(visible, footer[footer.len - @min(footer.len, visible.len) ..]);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, try shown.text(), visible));
        try std.testing.expectEqual(@as(usize, 0), (try statusRowsShown(&shown, view.layout(&rig.overview.state).input, footer_row)).len);
        try std.testing.expect(std.mem.indexOf(u8, footer, "enter open") == null);
        const style = @import("widget_style.zig").of(rig.overview.caps, .{ .colour = colour });
        for (visible, width - 1 - visible.len..width - 1) |byte, col| {
            const cell = shown.screen.readCell(@intCast(col), footer_row).?;
            try std.testing.expectEqualStrings(&.{byte}, cell.char.grapheme);
            try std.testing.expectEqual(style, cell.style);
        }
    };
}

test "Footer notices fit or truncate on the right without adding rows; persistent recovery keeps its rows" {
    const key: [36]u8 = "01234567-89ab-4cde-8012-0123456789ab".*;
    const cases = [_]struct { notice: ?[]const u8, displayed: []const u8 }{
        .{ .notice = "Configured.", .displayed = "Configured." },
        .{ .notice = "Configured.\n! label saved locally only", .displayed = "Configured. ! label saved locally only" },
        .{ .notice = "The selected Session is already being archived; waiting for its work to settle before trying again.", .displayed = "The selected Session is already being archived; waiting for its work to settle before trying again." },
        .{ .notice = null, .displayed = "! Not confirmed · rui request recover " ++ key },
    };
    for (cases) |case| {
        const rig = try openListed();
        defer rig.close();
        if (case.notice) |text| {
            rig.overview.state.notice = .{ .colour = .normal, .len = text.len };
            @memcpy(rig.overview.state.notice.?.bytes[0..text.len], text);
        } else {
            const reference = rig.overview.state.cursor.selected.session;
            _ = try view.step(&rig.overview.state, .{ .unconfirmed = .{ .reference = reference, .recovery = .{ .saved = .{ .original = .{ .kind = .message, .key = key }, .rejected = false } } } });
        }
        for ([_]u16{ 46, 80, 140 }) |width| {
            var shown = try rig.shown(width, 24);
            defer shown.deinit();
            const at = view.layout(&rig.overview.state);
            const footer_row = at.settings.start - @as(u16, @intFromBool(case.notice != null));
            const rows = try statusRowsShown(&shown, at.input, footer_row);
            const footer = cardInside(try shown.line(if (case.notice != null) footer_row else at.settings.start));
            if (case.notice != null) {
                try std.testing.expectEqual(@as(usize, 0), rows.len);
                const visible = case.displayed[0..@min(case.displayed.len, width - 2)];
                try std.testing.expect(std.mem.endsWith(u8, footer, std.mem.trimEnd(u8, visible, " ")));
                try std.testing.expect(std.mem.indexOf(u8, footer, "enter open") == null);
            } else {
                const joined = try std.mem.join(shown.arena.allocator(), " ", rows);
                try std.testing.expectEqualStrings(case.displayed, joined);
                try std.testing.expect(rows.len >= 1);
                try std.testing.expect(std.mem.indexOf(u8, footer, "enter open") == null);
            }
        }
    }
}

fn sui4NestedKeys() !void {
    for ([_]u16{ 46, 140 }) |width| {
        const rig = try openListed();
        defer rig.close();
        const overview = rig.overview;
        const selected = overview.state.cursor.selected;
        var ctx = rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        try overview.root.openSettings(&ctx);
        overview.root.settings_page.select(.keys);
        try overview.root.settings_page.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.enter } });
        try std.testing.expect(overview.root.settings_page.shown.referenceOpen());
        var shown = try rig.shown(width, 24);
        defer shown.deinit();
        const text = try shown.text();
        try std.testing.expect(std.mem.indexOf(u8, text, "ctrl+x") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "stop") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "/help") == null);
        try std.testing.expect(std.mem.indexOf(u8, text, "Ctrl-X twice") == null);
        try std.testing.expect(try rig.press("\x1b") == null);
        try std.testing.expect(!overview.root.settings_page.shown.referenceOpen());
        try std.testing.expect(overview.root.input.layer.settingsOpen());
        try std.testing.expect(overview.root.session == null);
        try std.testing.expect(try rig.press("\x1b") == null);
        try std.testing.expect(!overview.root.input.layer.settingsOpen());
        try std.testing.expectEqual(selected, overview.state.cursor.selected);
    }
}

test "a wheel over the Archived list reports one viewport, after the draw that applies it" {
    const Window = struct {
        fn window(self: *Self, requests: client.Requests, asked: session_list.ArchivedWindow, page: *protocol_reply.ArchivedWindowPage) !?protocol_reply.ReadFailure {
            _ = self;
            _ = requests;
            _ = asked;
            const identity: content_value.Reference = .{ .length = 7, .digest = @splat(0x5c) };
            const wire: protocol.ArchivedRow.Fields = .{ .reference = "k7m2qx", .archive_seq = 42, .stopped_at = test_now_s, .label = null, .first = .{ .position = 3, .admission = 9, .admitted_at = 1, .sender = null, .content = .{ .value = .{ .parts = .{ .identity = identity, .owner = .{ .message = 9 } } } } }, .first_prefix = null };
            var json: [protocol.ArchivedRow.Fields.max_json_bytes]u8 = undefined;
            var out = std.Io.Writer.fixed(&json);
            try wire.writeJson(&out);
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            page.* = .{ .since = .{ .instance = @splat(1), .generation = Seen.now.lists }, .count = 1, .first = 42, .last = 42, .more_above = false, .more_below = false };
            page.rows[0] = try std.json.parseFromSliceLeaky(protocol_reply.ArchivedRowRead, arena.allocator(), out.buffered(), .{});
            return null;
        }
    };
    var ops = fake_operations;
    ops.window = Window.window;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    Seen.now.listed = listed_references.len;
    try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 }) == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expect(try overview.event(.{ .clicked = .{ .target = .archived } }) == null);
    try std.testing.expect(try rig.settle() == null);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const draw: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 140, .height = 8 }, .cell_size = .{} };
    const frame = try overview.root.widget().draw(draw);
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    try app_events.mouse(&ctx, frame, .{ .col = 4, .row = 4, .button = .wheel_down, .type = .press, .mods = .{} });
    try std.testing.expect(overview.state.viewport == null);
    _ = try overview.root.widget().draw(draw);
    try overview.root.widget().handleEvent(&ctx, .tick);
    try std.testing.expect(overview.state.viewport != null);
    overview.state.viewport = null;
    try overview.root.widget().handleEvent(&ctx, .tick);
    try std.testing.expect(overview.state.viewport == null);
}

test "overview Archived window effect runs one job and its reply becomes the window event" {
    const Window = struct {
        var calls: usize = 0;
        var last: session_list.ArchivedCursor = .head;

        fn window(self: *Self, requests: client.Requests, asked: session_list.ArchivedWindow, page: *protocol_reply.ArchivedWindowPage) !?protocol_reply.ReadFailure {
            _ = self;
            _ = requests;
            calls += 1;
            last = asked.cursor;
            const identity: content_value.Reference = .{ .length = 7, .digest = @splat(0x5c) };
            const wire: protocol.ArchivedRow.Fields = .{ .reference = "k7m2qx", .archive_seq = 42, .stopped_at = test_now_s, .label = null, .first = .{ .position = 3, .admission = 9, .admitted_at = 1, .sender = null, .content = .{ .value = .{ .parts = .{ .identity = identity, .owner = .{ .message = 9 } } } } }, .first_prefix = null };
            var json: [protocol.ArchivedRow.Fields.max_json_bytes]u8 = undefined;
            var out = std.Io.Writer.fixed(&json);
            try wire.writeJson(&out);
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            page.* = .{ .since = .{ .instance = @splat(1), .generation = Seen.now.lists }, .count = 1, .first = 42, .last = 42, .more_above = false, .more_below = false };
            page.rows[0] = try std.json.parseFromSliceLeaky(protocol_reply.ArchivedRowRead, arena.allocator(), out.buffered(), .{});
            return null;
        }
    };
    var ops = fake_operations;
    ops.window = Window.window;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 }) == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expect(try overview.event(.{ .clicked = .{ .target = .archived } }) == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expectEqual(@as(usize, 1), Window.calls);
    try std.testing.expectEqual(session_list.ArchivedCursor.head, Window.last);
    try std.testing.expect(overview.state.find("k7m2qx".*) != null);
    try std.testing.expectEqual(@as(usize, 1), overview.state.order.items.len);
    try std.testing.expect(overview.state.archived.inflight == null);
    try std.testing.expect(overview.state.archived.at_head);
    try std.testing.expectEqualSlices(u8, "k7m2qx", &Seen.now.line.session);
    try std.testing.expectEqual(@as(u64, 3), Seen.now.line.position);
}

test "overview archive effects preserve server filter, pending visibility, and restore intent (SUI-25)" {
    const Listing = struct {
        var archive_state: protocol.SessionArchiveState = .active;
        fn list(self: *Self, requests: client.Requests, cursor: protocol_reply.SessionListCursor, archive: protocol.SessionArchiveFilter, page: *protocol_reply.SessionListPage) !?protocol_reply.ReadFailure {
            _ = try fake_operations.list(self, requests, cursor, archive, page);
            for (page.rows[0..page.count]) |*row| {
                row.archive_state = archive_state;
                row.work.state = switch (archive_state) {
                    .active => .{ .working = .{ .since = test_now_s } },
                    .archiving => .{ .stopping = .{ .since = test_now_s } },
                    .archived => .{ .stopped = .{ .since = test_now_s, .cause = .stop } },
                };
                row.work = fixtureSessionWork(row.work.core());
            }
            return null;
        }
    };
    const Windowing = struct {
        fn window(_: *Self, _: client.Requests, _: session_list.ArchivedWindow, page: *protocol_reply.ArchivedWindowPage) !?protocol_reply.ReadFailure {
            page.* = .{ .since = .{ .instance = @splat(1), .generation = Seen.now.lists }, .count = 0 };
            if (Listing.archive_state != .archived) return null;
            page.* = .{ .since = .{ .instance = @splat(1), .generation = Seen.now.lists }, .count = 1, .first = 42, .last = 42, .more_above = false, .more_below = false };
            page.rows[0] = .{ .reference = .{ .value = protocol.Bounded(protocol.max_session_bytes).from("k7m2qx") catch unreachable }, .archive_seq = 42, .stopped_at = test_now_s, .label = null, .first = .{ .position = 3, .admission = 4, .admitted_at = 1, .sender = null, .content = .{ .value = .{ .text = .{ .length = 1, .digest = @splat(0x1) } } } }, .first_prefix = null };
            return null;
        }
    };
    var ops = fake_operations;
    ops.list = Listing.list;
    ops.window = Windowing.window;
    Listing.archive_state = .active;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 }) == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expectEqual(protocol.SessionArchiveFilter.active, Seen.now.archive_filter);
    overview.state.cursor.selected = .{ .session = "k7m2qx".* };
    try archiveChat(rig, "k7m2qx".*);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expectEqual(@as(usize, 1), Seen.now.archives);
    try std.testing.expectEqual(@as(usize, 0), Seen.now.stops);
    try std.testing.expectEqualStrings("k7m2qx", &Seen.now.archive_session);
    try std.testing.expect(Seen.now.archive_requested);
    try std.testing.expectEqual(@as(usize, 1), overview.state.rows.items.len);
    try std.testing.expectEqual(view.ArchiveState.active, overview.state.rows.items[0].archive_state);
    Listing.archive_state = .archiving;
    try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 + view.list_interval_ms }) == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expectEqual(view.ArchiveState.archiving, overview.state.rows.items[0].archive_state);
    Listing.archive_state = .archived;
    try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 + 2 * view.list_interval_ms }) == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expectEqual(@as(usize, 0), overview.state.rows.items.len);
    try std.testing.expect(try rig.press("\x1b[H\x1b[B\x1b[C\r") == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expectEqual(protocol.SessionArchiveFilter.active, Seen.now.archive_filter);
    try std.testing.expectEqual(@as(usize, 1), overview.state.rows.items.len);
    // The Host lists the session as active once it answers the restore, and the answer asks for the roster at once.
    Listing.archive_state = .active;
    _ = try overview.event(.{ .conversed = .{ .reference = "k7m2qx".*, .work = .stopped, .input = .unarchive } });
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expectEqual(@as(usize, 2), Seen.now.archives);
    try std.testing.expect(!Seen.now.archive_requested);
    try std.testing.expectEqual(@as(usize, 1), overview.state.rows.items.len);
    try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 + 3 * view.list_interval_ms }) == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expectEqual(@as(usize, 1), overview.state.rows.items.len);
    try std.testing.expect(try rig.press("\x1b") == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expectEqual(protocol.SessionArchiveFilter.active, Seen.now.archive_filter);
    try std.testing.expectEqual(@as(usize, 1), overview.state.rows.items.len);
}

test "Option-letter encodings archive nothing in the overview" {
    for ([_][]const u8{ "\x1ba", "\x1b[97;3u", "\x1b[27;3;97~" }) |chord| {
        const rig = try openListed();
        defer rig.close();
        try std.testing.expect(try rig.press(chord) == null);
        try std.testing.expect(try rig.settle() == null);
        try std.testing.expectEqual(@as(usize, 0), Seen.now.archives);
        try std.testing.expectEqual(@as(usize, 0), Seen.now.stops);
    }
}

test "the needs-you edge of the session list is a click that opens the next question" {
    const Listing = struct {
        fn list(self: *Self, requests: client.Requests, cursor: protocol_reply.SessionListCursor, archive: protocol.SessionArchiveFilter, page: *protocol_reply.SessionListPage) !?protocol_reply.ReadFailure {
            const failure = try fake_operations.list(self, requests, cursor, archive, page);
            const waiting = &page.rows[page.count - 1];
            waiting.work.state = .{ .approval = .{ .since = test_now_s - 10 } };
            waiting.work = fixtureSessionWork(waiting.work.core());
            return failure;
        }
    };
    var ops = fake_operations;
    ops.list = Listing.list;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
    defer rig.close();
    rig.overview.caps = .{ .unicode = true };
    Seen.now.listed = listed_references.len;
    try std.testing.expect(try rig.overview.event(.{ .tick = test_now_s * 1000 }) == null);
    try std.testing.expect(try rig.settle() == null);
    const width = 80;
    const height = 5;
    var frame = try rig.shown(width, height);
    defer frame.deinit();
    var mark: ?struct { row: u16, col: u16 } = null;
    for (0..height) |row| {
        const line = try frame.line(@intCast(row));
        const at = std.mem.indexOf(u8, line, "↓ 1 needs you") orelse continue;
        mark = .{ .row = @intCast(row), .col = @intCast(try std.unicode.utf8CountCodepoints(line[0..at])) };
    }
    const edge = mark orelse return error.TestExpectedRow;
    try std.testing.expect(try rig.click(edge.col, edge.row, width, height) == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expectEqualStrings(listed_references[listed_references.len - 1], &rig.overview.state.cursor.selected.session);
    try std.testing.expectEqual(@as(usize, 0), Seen.now.stops);
}

test "a stop that ends with no answer reads as failed, whatever the job before it left" {
    const rig = try openListed();
    defer rig.close();
    const overview = rig.overview;
    try archiveChat(rig, overview.state.cursor.selected.session);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expectEqual(@as(usize, 1), Seen.now.archives);
    overview.ops.stop = struct {
        fn stop(_: *Self, _: client.Requests, _: client.SessionStopInput, _: *Reply) !void {
            Seen.now.stops += 1;
            return error.ConnectionRefused;
        }
    }.stop;
    overview.state.notice = null;
    const first = shownRow(rig, 0);
    try std.testing.expect(try rig.press("\x1b[H\x1b[B\x1b[B\x18\x18") == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expectEqual(@as(usize, 1), Seen.now.stops);
    var expected: [64]u8 = undefined;
    try say_text.expect(try std.fmt.bufPrint(&expected, "! {s} not stopped: stop_request_failed", .{&first}), overview.state.notice.?.said());
}

test "conversation archive and restore use the exact unlisted opened reference through the existing worker" {
    const rig = try openListed();
    defer rig.close();
    rig.overview.opened = "x9y8z7".*;
    const selected = rig.overview.state.cursor.selected.session;
    _ = try conversed(rig.overview, .idle, .{ .archive = .active });
    try rig.lend();
    try std.testing.expectEqual(@as(usize, 1), Seen.now.archives);
    try std.testing.expectEqualStrings("x9y8z7", &Seen.now.archive_session);
    try std.testing.expect(Seen.now.archive_requested);
    _ = try conversed(rig.overview, .idle, .unarchive);
    try rig.lend();
    try std.testing.expectEqual(@as(usize, 2), Seen.now.archives);
    try std.testing.expect(!Seen.now.archive_requested);
    try std.testing.expectEqualStrings("x9y8z7", &Seen.now.archive_session);
    try std.testing.expectEqualStrings(&selected, &rig.overview.state.cursor.selected.session);
}

test "upgrade quiescence settles accepted queued and running archive mutations before releasing the panel" {
    const Gate = struct {
        var entered: std.atomic.Value(bool) = .init(false);
        var release: std.atomic.Value(bool) = .init(false);
        var observed_cancel: bool = false;
        var calls: usize = 0;

        fn archive(_: *Self, requests: client.Requests, _: client.SessionArchiveInput, reply: *Reply) !void {
            calls += 1;
            entered.store(true, .release);
            try test_poll.waitUntil(requests.io, test_poll.after(requests.io, .fromSeconds(10)), &release, test_poll.isSet);
            observed_cancel = requests.cancellation.?.stopped.load(.acquire);
            reply.* = .unconfirmed("original-archive-handle");
        }

        fn completed(overview: *Self) bool {
            return overview.worker.completed();
        }
    };
    for ([_]bool{ false, true }) |running| for ([_]bool{ false, true }) |archived| {
        var ops = fake_operations;
        ops.archive = Gate.archive;
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
        defer rig.close();
        Gate.entered.store(false, .release);
        Gate.release.store(false, .release);
        Gate.observed_cancel = false;
        Gate.calls = 0;
        defer Gate.release.store(true, .release);
        const overview = rig.overview;
        _ = try overview.event(.{ .conversed = .{ .reference = "k7m2qx".*, .work = .idle, .input = if (archived) .{ .archive = .active } else .unarchive } });
        try std.testing.expectEqual(@as(usize, 1), overview.commands.queued().len);
        if (running) try overview.dispatch(.all);
        try overview.startUpgrade();
        try std.testing.expect(overview.state.upgrading());
        try std.testing.expect(!try overview.quiesceUpgrade());
        try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), &Gate.entered, test_poll.isSet);
        try std.testing.expect(!try overview.quiesceUpgrade());
        try std.testing.expectEqual(@as(usize, 1), overview.state.request_count);
        try std.testing.expectEqual(@as(@FieldType(view.Request, "status"), .pending), overview.state.requests[0].status);
        _ = try overview.event(.{ .conversed = .{ .reference = "b4n8wd".*, .work = .idle, .input = if (archived) .unarchive else .{ .archive = .active } } });
        try std.testing.expectEqual(@as(usize, 1), overview.state.request_count);
        try std.testing.expectEqual(@as(usize, 0), overview.commands.queued().len);
        Gate.release.store(true, .release);
        try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), overview, Gate.completed);
        try std.testing.expect(try overview.quiesceUpgrade());
        try std.testing.expect(!Gate.observed_cancel);
        try std.testing.expectEqual(@as(usize, 1), Gate.calls);
        try std.testing.expectEqual(@as(@FieldType(view.Request, "status"), .unknown), overview.state.requests[0].status);
        var bytes: [1024]u8 = undefined;
        var writer = std.Io.Writer.fixed(&bytes);
        try view.writeDeparture(&overview.state, null, &writer);
        try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "original-archive-handle") != null);
        try std.testing.expect(overview.worker.thread == null);
    };
}

test "Esc while Upgrade waits for a held archive keeps the cancel: nothing checks or installs" {
    const Gate = struct {
        var entered: std.atomic.Value(bool) = .init(false);
        var release: std.atomic.Value(bool) = .init(false);

        fn archive(_: *Self, requests: client.Requests, _: client.SessionArchiveInput, reply: *Reply) !void {
            entered.store(true, .release);
            try test_poll.waitUntil(requests.io, test_poll.after(requests.io, .fromSeconds(10)), &release, test_poll.isSet);
            reply.* = .{ .outcome = .accepted };
        }

        fn completed(overview: *Self) bool {
            return overview.worker.completed();
        }
    };
    var ops = fake_operations;
    ops.archive = Gate.archive;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
    defer rig.close();
    Gate.entered.store(false, .release);
    Gate.release.store(false, .release);
    defer Gate.release.store(true, .release);
    const overview = rig.overview;
    _ = try overview.event(.{ .conversed = .{ .reference = "k7m2qx".*, .work = .idle, .input = .{ .archive = .active } } });
    try overview.dispatch(.all);
    try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), &Gate.entered, test_poll.isSet);
    try overview.startUpgrade();
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    try overview.appUpgrade(&ctx);
    try std.testing.expect(overview.state.upgrading() and !overview.upgrade_job.life.started());
    try std.testing.expect(try rig.press("\x1b[27u") == null);
    Gate.release.store(true, .release);
    try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), overview, Gate.completed);
    var turns: usize = 0;
    while (overview.state.upgrading()) : (turns += 1) {
        try std.testing.expect(turns < 100);
        try overview.appUpgrade(&ctx);
    }
    try std.testing.expect(overview.state.notice == null);
    var cancellation_line: [upgrade_status.max_line_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("Upgrade cancelled; nothing changed", upgrade_status.line(overview.state.upgrade.run.?, &cancellation_line, .unicode).text);
    try std.testing.expect(overview.upgrade_report == null);
}

test "displayed memory override is captured at Overview initialization" {
    var cancellation: client.Cancellation = .{};
    const options: Options = .{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests" };
    const rig = try Rig.open(options, fake_operations, &cancellation);
    defer rig.close();
    try rig.environ.put("RUI_TEST_MEMORY_BYTES", "12345");
    const overview = try create(rig.init, options, undefined, fake_operations, &cancellation);
    defer overview.destroy();
    try rig.environ.put("RUI_TEST_MEMORY_BYTES", "67890");
    try std.testing.expectEqual(view.Memory{ .rui = 12345, .tools = null }, overview.liveMemory(null));
    try std.testing.expectEqual(view.Memory{ .rui = 12345, .tools = null }, overview.liveMemory(null));
    try std.testing.expect(rig.overview.memory_override == null);
}

test "memory counts this TUI alone while no Host runs, at open and after a Host it sampled is gone" {
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests" }, fake_operations, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    const first = overview.hostFacts();
    try std.testing.expect(first.observation.facts() == null);
    const alone = first.memory orelse return error.TestUnexpectedResult;
    try std.testing.expect(alone.rui > 0 and alone.tools == null);
    overview.host_process = .{ .started_at = 1, .pid = std.c.getpid() };
    const second = overview.hostFacts();
    try std.testing.expect(second.observation.facts() == null);
    try std.testing.expect(overview.host_process == null);
    const after = second.memory orelse return error.TestUnexpectedResult;
    try std.testing.expect(after.rui > 0 and after.tools == null);
}

test "a conversation's Upgrade waits for the conversation's running read, though the overview ticks first" {
    const Worker = struct {
        fn read(_: *anyopaque, task: *ClientTask) !void {
            while (!task.cancellation.stopped.load(.acquire)) std.Thread.yield() catch {};
            return error.Cancelled;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = home_buffer[0..try tmp.dir.realPath(std.testing.io, &home_buffer)];
    var ops = fake_operations;
    ops.open = openSession;
    const Scratch = struct {
        var dir: std.Io.Dir = undefined;
        var count: u8 = 0;
        fn scratch(init: std.process.Init) !std.Io.File {
            count += 1;
            return dir.createFile(init.io, &.{'a' + count}, .{ .read = true });
        }
    };
    Scratch.dir = tmp.dir;
    Scratch.count = 0;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = home, .workspace = "/work", .home = home, .directory = home, .provider = "codex", .model = "gpt-6-luna" }, ops, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    overview.hooks.scratch = Scratch.scratch;
    try std.testing.expect(try rig.next(.{ .open = .{ .reference = "k7m2qx".* } }) == null);
    defer {
        for (overview.retired.items) |retired| overview.disposeSession(retired.left);
        overview.retired.deinit(std.testing.allocator);
        overview.retired = .empty;
    }
    try std.testing.expect(try rig.settle() == null);
    const frontend = overview.app_session.?.frontend.?;
    try std.testing.expect(overview.root.session != null);
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    const backend = overview.settingsBackend();
    for ([_]bool{ false, true }) |typed| for ([_]bool{ false, true }) |queued| for ([_]bool{ false, true }) |running| {
        if (!typed and !queued and !running) continue;
        if (typed) try frontend.pending.queueEdit(.{ .permission = .ask });
        if (queued) frontend.pending.queueCommand("/requests");
        frontend.inspection.busy = running;
        try std.testing.expectError(error.UpgradeUnavailable, backend.upgrade(backend.context));
        try std.testing.expect(!overview.state.upgrading());
        if (typed) try std.testing.expectEqual(@as(@FieldType(@import("status_page.zig").Session, "permission"), .ask), frontend.pending.edit().?.permission);
        if (queued) try std.testing.expectEqualStrings("/requests", frontend.pending.takeCommand().?);
        _ = frontend.pending.takeEdit();
        frontend.inspection.busy = false;
    };
    try frontend.reader.start(std.testing.io, frontend, Worker.read);
    try overview.startUpgrade();
    try std.testing.expect(overview.state.upgrading());
    for (0..3) |_| try overview.appUpgrade(&ctx);
    try std.testing.expect(overview.state.upgrading() and !overview.upgrade_job.life.started());
    _ = try conversed(overview, .idle, .cancel_upgrade);
    frontend.reader.cancel();
    frontend.reader.join() catch {};
    var turns: usize = 0;
    while (overview.state.upgrading()) : (turns += 1) {
        try std.testing.expect(turns < 100);
        try overview.appUpgrade(&ctx);
    }
    try std.testing.expect(overview.state.notice == null);
    var cancellation_line: [upgrade_status.max_line_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("Upgrade cancelled; nothing changed", upgrade_status.line(overview.state.upgrade.run.?, &cancellation_line, .unicode).text);
    try std.testing.expect(overview.upgrade_report == null);
    frontend.presence = .{ .leaving = .returned };
    try appSessionLeft(overview, &ctx, .returned);
}

test "pending model discovery yields to queued Session work and list reads" {
    const Stub = struct {
        var requests: usize = 0;
        var overtook = false;
        fn models(_: *Self, _: client.Requests, _: std.mem.Allocator, job: ModelWork) !ModelBody {
            requests += 1;
            if (job != .refresh) return error.TestUnexpectedResult;
            if (job.refresh == .observe and (Seen.now.stops == 0 or Seen.now.archives == 0 or Seen.now.lists == 0)) overtook = true;
            return .{ .refresh = .{ .ticket = .{ .instance = @splat(1), .generation = 1 }, .status = .pending, .cause = .none, .menu = .{} } };
        }
    };
    var ops = fake_operations;
    ops.models = Stub.models;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
    defer rig.close();
    Stub.requests = 0;
    Stub.overtook = false;
    const overview = rig.overview;
    _ = try overview.event(.{ .conversed = .{ .reference = "k7m2qx".*, .work = .idle, .input = .{ .configure = .{ .reserve = .{ .text = "account" } } } } });
    _ = try overview.event(.{ .conversed = .{ .reference = "k7m2qx".*, .work = .idle, .input = .{ .configure = .{ .completed = .{ .outcome = .{ .accepted = null } } } } } });
    view.checkConnection(&overview.state, @import("connection.zig").Name.parse("work").?);
    try overview.dispatch(.all);
    try rig.answered();
    _ = try overview.complete();
    try std.testing.expect(overview.worker.thread == null);
    _ = try overview.event(.{ .conversed = .{ .reference = "k7m2qx".*, .work = .working, .input = .{ .stop = true } } });
    _ = try overview.event(.{ .conversed = .{ .reference = "b4n8wd".*, .work = .idle, .input = .{ .archive = .active } } });
    _ = try overview.event(.{ .tick = test_now_s * 1000 });
    _ = try rig.settle();
    try std.testing.expectEqual(@as(usize, 1), Seen.now.stops);
    try std.testing.expectEqual(@as(usize, 1), Seen.now.archives);
    try std.testing.expect(Seen.now.lists > 0);
    try std.testing.expect(Stub.requests >= 1);
    try std.testing.expect(!Stub.overtook);
}

test "new connection checks supersede pending refreshes and expiry preserves the last menu" {
    const Stub = struct {
        var requests: usize = 0;
        fn models(_: *Self, _: client.Requests, _: std.mem.Allocator, job: ModelWork) !ModelBody {
            requests += 1;
            if (job != .refresh or job.refresh != .begin) return error.TestUnexpectedResult;
            return .{ .refresh = .{ .ticket = .{ .instance = @splat(1), .generation = requests }, .status = .pending, .cause = .none, .menu = .{} } };
        }
    };
    var ops = fake_operations;
    ops.models = Stub.models;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
    defer rig.close();
    Stub.requests = 0;
    const overview = rig.overview;
    _ = try overview.event(.{ .models = .{ .menu = try model_picker.testMenu(&.{.{ .provider = provider_route.nameOf(.codex), .list = .{ .live = .{ .bytes = "last-good\n" } } }}) } });
    const account = @import("connection.zig").Name.parse("work").?;
    view.checkConnection(&overview.state, account);
    try overview.dispatch(.all);
    try rig.answered();
    _ = try overview.complete();
    try std.testing.expectEqual(@as(usize, 1), Stub.requests);
    view.checkConnection(&overview.state, account);
    try overview.dispatch(.all);
    try rig.answered();
    _ = try overview.complete();
    try std.testing.expectEqual(@as(usize, 2), Stub.requests);
    try std.testing.expectEqualStrings("last-good", view.models(&overview.state).menu.?.entries[0].id);
    view.checkConnection(&overview.state, account);
    view.checkConnection(&overview.state, account);
    try overview.dispatch(.all);
    try rig.answered();
    _ = try overview.complete();
    try std.testing.expectEqual(@as(usize, 3), Stub.requests);
    try std.testing.expectEqualStrings("last-good", view.models(&overview.state).menu.?.entries[0].id);
}

test "model refresh worker installs a successful reply" {
    const Stub = struct {
        fn models(_: *Self, _: client.Requests, _: std.mem.Allocator, job: ModelWork) !ModelBody {
            if (job != .refresh) return error.TestUnexpectedResult;
            const ticket: client.ModelRefreshTicket = .{ .instance = @splat(1), .generation = 4 };
            if (job.refresh == .begin) return .{ .refresh = .{ .ticket = ticket, .status = .pending, .cause = .none, .menu = .{} } };
            if (!std.mem.eql(u8, &job.refresh.observe.ticket.instance, &ticket.instance) or job.refresh.observe.ticket.generation != ticket.generation) return error.TestUnexpectedResult;
            return .{ .refresh = .{ .ticket = ticket, .status = .succeeded, .cause = .none, .menu = try model_picker.testMenu(&.{.{ .provider = provider_route.nameOf(.codex), .list = .{ .live = .{ .bytes = "fresh\n" } } }}) } };
        }
    };
    var ops = fake_operations;
    ops.models = Stub.models;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    _ = try overview.event(.{ .models = .{ .menu = try model_picker.testMenu(&.{.{ .provider = provider_route.nameOf(.codex), .list = .{ .live = .{ .bytes = "old\n" } } }}) } });
    _ = try overview.event(.{ .conversed = .{ .reference = "k7m2qx".*, .work = .idle, .input = .{ .configure = .{ .reserve = .{ .text = "account" } } } } });
    _ = try overview.event(.{ .conversed = .{ .reference = "k7m2qx".*, .work = .idle, .input = .{ .configure = .{ .completed = .{ .outcome = .{ .accepted = null } } } } } });
    view.checkConnection(&overview.state, @import("connection.zig").Name.parse("work").?);
    try overview.dispatch(.all);
    try rig.answered();
    _ = try overview.complete();
    try std.testing.expectEqualStrings("old", view.models(&overview.state).menu.?.entries[0].id);
    const Observation = struct {
        fn started(current: *Self) !bool {
            try current.dispatch(.all);
            return current.worker.thread != null;
        }
    };
    try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), overview, Observation.started);
    try rig.answered();
    _ = try overview.complete();
    try std.testing.expectEqualStrings("fresh", view.models(&overview.state).menu.?.entries[0].id);
}

test "Settings' check of a connection runs the model refresh and reads back why it failed, for that connection alone" {
    const Stub = struct {
        fn models(_: *Self, _: client.Requests, _: std.mem.Allocator, job: ModelWork) !ModelBody {
            if (job != .refresh) return error.TestUnexpectedResult;
            const ticket: client.ModelRefreshTicket = .{ .instance = @splat(1), .generation = 2 };
            if (job.refresh == .begin) return .{ .refresh = .{ .ticket = ticket, .status = .pending, .cause = .none, .menu = .{} } };
            return .{ .refresh = .{ .ticket = ticket, .status = .failed, .cause = .unauthorized, .menu = .{} } };
        }
    };
    var ops = fake_operations;
    ops.models = Stub.models;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    const checked = @import("connection.zig").Name.parse("work").?;
    const other = @import("connection.zig").Name.parse("home").?;
    const backend = overview.settingsBackend();
    try std.testing.expectEqual(Refresh.Check.idle, backend.check_of.?(backend.context, checked));
    backend.check_connection.?(backend.context, checked);
    try std.testing.expectEqual(Refresh.Check.checking, backend.check_of.?(backend.context, checked));
    try std.testing.expectEqual(Refresh.Check.idle, backend.check_of.?(backend.context, other));
    const Observation = struct {
        fn started(current: *Self) !bool {
            try current.dispatch(.all);
            return current.worker.thread != null;
        }
    };
    // The tick's dispatcher, not the callback, starts the refresh.
    try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), overview, Observation.started);
    try rig.answered();
    _ = try overview.complete();
    try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), overview, Observation.started);
    try rig.answered();
    _ = try overview.complete();
    try std.testing.expectEqualDeep(Refresh.Check{ .done = .{ .failed = .unauthorized } }, backend.check_of.?(backend.context, checked));
    try std.testing.expectEqual(Refresh.Check.idle, backend.check_of.?(backend.context, other));
}

test "Draft Test checks on the command queue cancel by ticket and free what they withdraw" {
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, fake_operations, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    const name = @import("connection.zig").Name.parse("work").?;
    const backend = overview.settingsBackend();
    const check = backend.edit_connections.?.check.?;
    const Held = struct {
        fn count(owner: *const Self, ticket: u64) usize {
            var held: usize = 0;
            for (owner.commands.queued()) |job| {
                if (job == .connection_check and job.connection_check.ticket == ticket) held += 1;
            }
            return held;
        }
    };
    // Queued before any dispatch, so no worker runs; each Request is owned by its queued Command.
    const base = overview.commands.queued().len;
    try check.submit(backend.context, 1, name, .{ .remove = @splat(0) });
    try check.submit(backend.context, 2, name, .{ .remove = @splat(0) });
    try std.testing.expectEqual(base + 2, overview.commands.queued().len);
    check.cancel(backend.context, 1);
    try std.testing.expectEqual(@as(usize, 0), Held.count(overview, 1));
    try std.testing.expectEqual(@as(usize, 1), Held.count(overview, 2));
    try std.testing.expectEqual(base + 1, overview.commands.queued().len);
    // A stale ticket withdraws nothing.
    check.cancel(backend.context, 99);
    try std.testing.expectEqual(@as(usize, 1), Held.count(overview, 2));
    try std.testing.expectEqual(base + 1, overview.commands.queued().len);
}

test "upgrade quiescence cancels read jobs rather than granting them mutation custody" {
    const Read = struct {
        var cancelled: bool = false;

        fn models(_: *Self, requests: client.Requests, _: std.mem.Allocator, _: ModelWork) !ModelBody {
            try test_poll.waitUntil(requests.io, test_poll.after(requests.io, .fromSeconds(10)), &requests.cancellation.?.stopped, test_poll.isSet);
            cancelled = requests.cancellation.?.stopped.load(.acquire);
            return error.Cancelled;
        }

        fn settled(overview: *Self) !bool {
            return overview.quiesceUpgrade();
        }
    };
    var ops = fake_operations;
    ops.models = Read.models;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
    defer rig.close();
    Read.cancelled = false;
    rig.overview.queue(.{ .models = .list });
    try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), rig.overview, Read.settled);
    try std.testing.expect(Read.cancelled);
    try std.testing.expect(rig.overview.worker.thread == null);
    try std.testing.expectEqual(@as(usize, 0), rig.overview.commands.queued().len);
}

test "SUI-29 overview top space and drawn controls accept clicks" {
    try overviewGround();
    try controlsAboveScroll();
    try controlsAboveProvider();
    for ([_]u16{ 46, 60, 140 }) |width| {
        for ([_]enum { new_session, settings }{ .new_session, .settings }) |control| {
            const rig = try openListed();
            defer rig.close();
            rig.overview.state.default = view.Default.of("codex", "gpt-6-luna");
            var shown = try rig.shown(width, 30);
            defer shown.deinit();
            // The top row is the list card's top edge; a click on its line, left of the tabs, does nothing.
            try std.testing.expect(std.mem.startsWith(u8, try shown.line(0), "╭───"));
            try std.testing.expect(try rig.click(3, 0, width, 30) == null);
            try std.testing.expectEqual(@as(usize, 0), Seen.now.conversations);
            try std.testing.expect(!rig.overview.root.input.layer.settingsOpen());

            var column: u16 = undefined;
            const row: u16 = if (control == .new_session) at: {
                const mark = try newChatMark(&shown, 30);
                column = mark.col;
                break :at mark.row;
            } else for (0..30) |at| {
                const line = try shown.line(@intCast(at));
                if (std.mem.indexOf(u8, line, "Settings")) |col| {
                    column = @intCast(try std.unicode.utf8CountCodepoints(line[0..col]));
                    break @intCast(at);
                }
            } else return error.TestExpectedRow;
            try std.testing.expect(try rig.click(column, row, width, 30) == null);
            if (control == .new_session) {
                try std.testing.expectEqual(view.Selection.new_session, rig.overview.state.cursor.selected);
                try std.testing.expect(rig.overview.app_session.?.frontend.?.isDraft());
                try std.testing.expect(try rig.settle() == null);
                try std.testing.expect(rig.overview.app_session.?.frontend.?.isDraft());
            } else {
                try std.testing.expect(rig.overview.root.input.layer.settingsOpen());
                try std.testing.expectEqual(@as(usize, 0), Seen.now.conversations);
            }
        }
    }
}

/// Where the tab row's new-chat mark is drawn: the last `+` on the row that holds the tabs.
fn newChatMark(shown: anytype, height: u16) !struct { row: u16, col: u16 } {
    for (0..height) |row| {
        const line = try shown.line(@intCast(row));
        if (std.mem.indexOf(u8, line, "Chats  Archived") == null) continue;
        const at = std.mem.lastIndexOf(u8, line, view.new_icon) orelse std.mem.lastIndexOfScalar(u8, line, '+') orelse return error.NewSessionNotDrawn;
        return .{ .row = @intCast(row), .col = @intCast(try std.unicode.utf8CountCodepoints(line[0..at])) };
    }
    return error.NewSessionNotDrawn;
}

test "SUI-104 overview End then Up shows the tail title before its age" {
    const Listing = struct {
        fn list(self: *Self, requests: client.Requests, cursor: protocol_reply.SessionListCursor, archive: protocol.SessionArchiveFilter, page: *protocol_reply.SessionListPage) !?protocol_reply.ReadFailure {
            const failure = try fake_operations.list(self, requests, cursor, archive, page);
            for (page.rows[0..page.count], 0..) |*row, at| {
                row.state_change_at = test_now_s - 10 - at;
                row.subtree_state_change_at = row.state_change_at;
            }
            const tail = &page.rows[page.count - 1];
            const since = test_now_s - 999 * 86400;
            tail.label = try protocol.Bounded(protocol.max_label_bytes).from("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789");
            tail.work.state = .{ .finished = .{ .since = since } };
            tail.work = fixtureSessionWork(tail.work.core());
            tail.state_change_at = since;
            tail.subtree_state_change_at = since;
            return failure;
        }
    };
    var ops = fake_operations;
    ops.list = Listing.list;
    const cases = [_]struct { width: u16, prefix: []const u8, age: []const u8 = "" }{
        .{ .width = 30, .prefix = "ABCDEFGHIJKLMNOPQRS" },
        .{ .width = 36, .prefix = "ABCDEFGHIJKLMNOPQRSTUVWXY" },
        .{ .width = 37, .prefix = "ABCDEFGHIJKLMNOPQRSTUVWXYZ" },
        .{ .width = 38, .prefix = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0" },
        .{ .width = 39, .prefix = "ABCDEFGHIJKLMNOPQRSTUVW", .age = " 999d" },
    };
    const widget_style = @import("widget_style.zig");
    const height = 10;
    for ([_]bool{ false, true }) |unicode| for (cases) |case| {
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
        defer rig.close();
        rig.overview.caps = .{ .unicode = unicode };
        Seen.now.listed = listed_references.len;
        _ = try rig.overview.event(.{ .tick = test_now_s * 1000 });
        try std.testing.expect(try rig.settle() == null);
        var initial = try rig.shown(case.width, height);
        initial.deinit();
        try std.testing.expect(try rig.press("\x1b[F") == null);
        var end = try rig.shown(case.width, height);
        defer end.deinit();
        const settings = try end.line(height - 1);
        const settings_at = std.mem.indexOf(u8, settings, "Settings") orelse return error.TestExpectedRow;
        const settings_col: u16 = @intCast(try std.unicode.utf8CountCodepoints(settings[0..settings_at]));
        const tint = widget_style.of(rig.overview.caps, .{ .background = .selection }).bg;
        try std.testing.expectEqualDeep(tint, end.screen.readCell(settings_col, height - 1).?.style.bg);

        try std.testing.expect(try rig.press("\x1b[A") == null);
        var selected = try rig.shown(case.width, height);
        defer selected.deinit();
        const tail_row: u16 = for (1..height - 1) |y| {
            if (std.mem.indexOf(u8, try selected.line(@intCast(y)), "ABCDEFGHIJ") != null) break @intCast(y);
        } else return error.TestExpectedRow;
        const border = if (unicode) "│" else "|";
        const want = try std.fmt.allocPrint(selected.arena.allocator(), "{s}     {s}{s}{s}   {s}", .{ border, case.prefix, if (unicode) "…" else ".", case.age, border });
        try std.testing.expectEqualStrings(want, try selected.line(tail_row));
        try std.testing.expectEqualDeep(tint, selected.screen.readCell(6, tail_row).?.style.bg);
    };
}

test "SUI-30 clicking a scrolled Session opens the drawn row" {
    for ([_]u16{ 46, 60, 140 }) |width| {
        const rig = try openListed();
        defer rig.close();
        rig.overview.state.cursor.selected = .{ .session = shownRow(rig, 4) };
        const target = shownRow(rig, 3);
        for (rig.overview.state.rows.items) |*listed| {
            if (std.mem.eql(u8, &listed.reference, &target)) listed.label = try @import("bounded.zig").Bounded(view.max_label_bytes).from("Click this Session");
        }
        var shown = try rig.shown(width, 13);
        defer shown.deinit();
        const row: u16 = for (0..11) |at| {
            const line = try shown.line(@intCast(at));
            if (std.mem.indexOf(u8, line, "Click this Session") != null) break @intCast(at);
        } else return error.TestExpectedRow;
        try std.testing.expect(try rig.click(10, row, width, 13) == null);
        try std.testing.expectEqual(@as(usize, 1), Seen.now.conversations);
        try std.testing.expectEqualStrings(&target, &Seen.now.conversed);
    }
}

test "a followed Session link opens the peer, Esc reopens the Session it left, then the overview" {
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests" }, fake_operations, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    overview.follow.pending = "m3n4p5".*;
    try overview.followNext(&ctx, "k7m2qx".*);
    try std.testing.expectEqual(@as(usize, 1), Seen.now.conversations);
    try std.testing.expectEqualStrings("m3n4p5", &Seen.now.conversed);
    try overview.followNext(&ctx, "m3n4p5".*);
    try std.testing.expectEqual(@as(usize, 2), Seen.now.conversations);
    try std.testing.expectEqualStrings("k7m2qx", &Seen.now.conversed);
    try overview.followNext(&ctx, "k7m2qx".*);
    try std.testing.expectEqual(@as(usize, 2), Seen.now.conversations);
    try std.testing.expect(!ctx.quit);
}

test "a Session link that no longer opens returns to the Session it left with a notice" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = home_buffer[0..try tmp.dir.realPath(std.testing.io, &home_buffer)];
    const Scratch = struct {
        var dir: std.Io.Dir = undefined;
        var count: u8 = 0;
        fn scratch(init: std.process.Init) !std.Io.File {
            count += 1;
            return dir.createFile(init.io, &.{'a' + count}, .{ .read = true });
        }
    };
    Scratch.dir = tmp.dir;
    Scratch.count = 0;
    var ops = fake_operations;
    ops.open = openSession;
    ops.confirm = struct {
        fn confirm(self: *Self) !void {
            if (std.mem.eql(u8, &self.opened, "m3n4p5")) return error.SessionNotFound;
        }
    }.confirm;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = home, .workspace = "/work", .home = home, .directory = home, .provider = "codex", .model = "gpt-6-luna" }, ops, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    overview.hooks.scratch = Scratch.scratch;
    defer if (overview.app_session) |left| overview.disposeSession(left);
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    overview.follow.pending = "m3n4p5".*;
    try overview.followNext(&ctx, "k7m2qx".*);
    try std.testing.expect(!ctx.quit);
    const reopened = overview.app_session.?;
    try std.testing.expectEqualStrings("k7m2qx", &reopened.session);
    const now_ms: u64 = @intCast(@max(std.Io.Clock.real.now(overview.init.io).toMilliseconds(), 0));
    try say_text.expect("That Session no longer exists.", reopened.frontend.?.notice.current(now_ms).?);
    try std.testing.expectEqual(@as(?view.Reference, null), overview.follow.return_to);
    try std.testing.expectEqual(@as(?view.Reference, null), overview.follow.pending);
}

test "a Session link that fails to open for another reason still ends the app, naming that Session" {
    var ops = fake_operations;
    ops.open = struct {
        fn open(_: *Self, _: *vxfw.EventContext) !void {
            return error.Unexpected;
        }
    }.open;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    overview.follow.pending = "m3n4p5".*;
    try overview.followNext(&ctx, "k7m2qx".*);
    try std.testing.expect(ctx.quit);
    const unopened = overview.app_session.?;
    try std.testing.expectEqualStrings("m3n4p5", &unopened.session);
    try std.testing.expectError(error.Unexpected, unopened.ended);
    try std.testing.expectEqualStrings("k7m2qx", &overview.follow.return_to.?);
    try std.testing.expectEqual(@as(?view.Reference, null), overview.follow.pending);
    overview.app_session = null;
}

test "App overview schedules spinning rows only while Root shows the list" {
    const session: vxfw.Text = .{ .text = "Session" };
    for ([_]bool{ false, true }) |spinning| {
        const rig = try openOverview();
        defer rig.close();
        _ = try view.step(&rig.overview.state, .{ .launch_size = .{ .size = .{ .width = 46, .height = 30 }, .wide = false } });
        const overview = rig.overview;
        overview.caps = .{};
        Seen.now.working = @intFromBool(spinning);
        try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 }) == null);
        try std.testing.expect(try rig.settle() == null);
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        const Layout = struct { width: u16, open: bool, visible: bool };
        for ([_]Layout{
            .{ .width = 140, .open = false, .visible = true },
            .{ .width = 99, .open = false, .visible = true },
            .{ .width = 100, .open = false, .visible = true },
            .{ .width = 46, .open = false, .visible = true },
            .{ .width = 46, .open = true, .visible = false },
            .{ .width = 99, .open = true, .visible = false },
            .{ .width = 100, .open = true, .visible = true },
            .{ .width = 99, .open = true, .visible = false },
            .{ .width = 140, .open = true, .visible = true },
            .{ .width = 46, .open = true, .visible = false },
            .{ .width = 46, .open = false, .visible = true },
        }) |layout| {
            if (layout.open and overview.root.session == null) try overview.root.openSession(&ctx, session.widget(), null);
            if (!layout.open and overview.root.session != null) try overview.root.closeSession(&ctx);
            _ = try overview.root.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = layout.width, .height = 24 }, .cell_size = .{} });
            const drawn: view.Drawn = .{ .first = overview.app_sessions.shown.first, .end = overview.app_sessions.shown.end };
            const awake_ms = overview.animationMs();
            const deadline = view.nextRedrawAt(&overview.state, drawn, overview.caps, awake_ms);
            try std.testing.expectEqual(spinning, if (deadline) |at| at <= awake_ms + view.spin_interval_ms else false);
            const caps = overview.caps;
            overview.caps.depth = .none;
            const quiet = view.nextRedrawAt(&overview.state, drawn, overview.caps, awake_ms);
            try std.testing.expect(if (quiet) |at| at > awake_ms + view.spin_interval_ms else true);
            overview.caps = caps;
            try view.testWalkTo(&overview.state, true);
            const stale = view.nextRedrawAt(&overview.state, drawn, overview.caps, awake_ms);
            try std.testing.expect(if (stale) |at| at > awake_ms + view.spin_interval_ms else true);
            try view.testWalkTo(&overview.state, false);
            const row_state = overview.state.rows.items[0].state;
            overview.state.rows.items[0].state = .{ .idle = .{ .since = test_now_s } };
            const idle = view.nextRedrawAt(&overview.state, drawn, overview.caps, awake_ms);
            try std.testing.expect(if (idle) |at| at > awake_ms + view.spin_interval_ms else true);
            overview.state.rows.items[0].state = row_state;
            for (0..2) |_| {
                overview.app_redraw_at = if (spinning) awake_ms else deadline;
                ctx.redraw = false;
                try overview.root.widget().handleEvent(&ctx, .tick);
                try std.testing.expectEqual(spinning and layout.visible, ctx.redraw);
            }
        }
    }
}

test "App overview prepares full-width list rows and splits only beside a Session" {
    const Find = struct {
        fn count(surface: vxfw.Surface, target: vxfw.Widget) usize {
            var found: usize = @intFromBool(surface.widget.eql(target));
            for (surface.children) |child| found += count(child.surface, target);
            return found;
        }
    };
    const rig = try openListed();
    defer rig.close();
    const overview = rig.overview;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const header = overview.app_header.widget();
    for ([_]u16{ 46, 140 }) |width| {
        const surface = try overview.root.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 40 }, .cell_size = .{} });
        // The full list lays out inside its card too, one column in from each side.
        try std.testing.expectEqual(width - 2, overview.state.size.width);
        try std.testing.expectEqual(@as(usize, 1), Find.count(surface, header));
        try std.testing.expectEqual(@as(usize, 1), Find.count(surface, overview.widget()));
    }
    const chat: vxfw.Text = .{ .text = "Chat", .width_basis = .parent };
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    try overview.root.openSession(&ctx, chat.widget(), null);
    const wide = try overview.root.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 140, .height = 40 }, .cell_size = .{} });
    const panes = wide.children[0].surface.children;
    // The list lays out inside the sidebar card, one column in from each side.
    try std.testing.expectEqual(@as(u16, 38), overview.state.size.width);
    try std.testing.expectEqual(@as(u16, 40), panes[0].surface.size.width);
    try std.testing.expectEqual(@as(u16, 99), panes[2].surface.size.width);
    try std.testing.expectEqual(@as(usize, 1), Find.count(panes[0].surface, header));
    try std.testing.expectEqual(@as(usize, 1), Find.count(panes[2].surface, chat.widget()));
}

fn keyboardSelectionCase() !void {
    const chat: vxfw.Text = .{ .text = "Chat", .width_basis = .parent };
    for ([_]bool{ false, true }) |sidebar| for ([_]bool{ false, true }) |shift| {
        const rig = try openListed();
        defer rig.close();
        const overview = rig.overview;
        if (sidebar) {
            overview.root.session = chat.widget();
            overview.root.input.area = .list;
        }
        overview.state.cursor.selected = .{ .session = shownRow(rig, 0) };
        var initial = try rig.shown(if (sidebar) 140 else 46, 7);
        defer initial.deinit();
        const span = overview.app_sessions.shown_at[0];
        var ctx = rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        try overview.app_sessions.widget().handleEvent(&ctx, .{ .mouse = .{ .col = 1, .row = @intCast(span.row), .button = .none, .type = .motion, .mods = .{} } });
        try std.testing.expect(overview.app_sessions.anchor != null);
        for (0..4) |_| try appKey(overview, &ctx, .{ .key_press = .{ .codepoint = vaxis.Key.down, .mods = .{ .shift = shift } } }, .{ .under = .main, .pasted = false, .wide = sidebar });
        var after = try rig.shown(if (sidebar) 140 else 46, 7);
        defer after.deinit();
        const selected = overview.app_sessions.props.selected orelse return error.TestExpectedEqual;
        try std.testing.expect(selected >= overview.app_sessions.shown.first and selected < overview.app_sessions.shown.end);
    };
}

fn keyboardOriginCase() !void {
    const rig = try openListed();
    defer rig.close();
    const overview = rig.overview;
    overview.state.cursor.selected = .{ .session = shownRow(rig, 0) };
    var initial = try rig.shown(46, 7);
    defer initial.deinit();
    const span = overview.app_sessions.shown_at[0];
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    try overview.app_sessions.widget().handleEvent(&ctx, .{ .mouse = .{ .col = 1, .row = @intCast(span.row), .button = .none, .type = .motion, .mods = .{} } });
    const anchor = overview.app_sessions.anchor orelse return error.TestExpectedEqual;
    try appKey(overview, &ctx, .{ .key_press = .{ .codepoint = vaxis.Key.page_down } }, .{ .under = .main, .pasted = false });
    try std.testing.expectEqualDeep(anchor, overview.app_sessions.anchor.?);
    try appKey(overview, &ctx, .{ .key_press = .{ .codepoint = vaxis.Key.down, .mods = .{ .shift = true } } }, .{ .under = .main, .pasted = false, .list_origin = false });
    try std.testing.expectEqualDeep(anchor, overview.app_sessions.anchor.?);
    try appKey(overview, &ctx, .{ .key_press = .{ .codepoint = vaxis.Key.end } }, .{ .under = .main, .pasted = false });
    try std.testing.expect(overview.state.cursor.selected == .settings);
    var after = try rig.shown(46, 7);
    defer after.deinit();
    try std.testing.expect(overview.app_sessions.pointer_row != null);
}

test "SUI-41 sidebar stays live and wheels route to their pane" {
    const Peer = struct {
        wheels: usize = 0,
        fn widget(self: *@This()) vxfw.Widget {
            return .{ .userdata = self, .eventHandler = @This().event, .drawFn = @This().draw };
        }
        fn event(raw: *anyopaque, ctx: *vxfw.EventContext, input: vxfw.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (input == .mouse and (input.mouse.button == .wheel_down or input.mouse.button == .wheel_up)) {
                self.wheels += 1;
                ctx.consumeEvent();
            }
        }
        fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return .{ .widget = self.widget(), .size = ctx.max.size(), .buffer = &.{}, .children = &.{} };
        }
    };
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests" }, fake_operations, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    Seen.now.listed = listed_references.len;
    try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 }) == null);
    try std.testing.expect(try rig.settle() == null);
    var peer: Peer = .{};
    overview.root.session = peer.widget();
    overview.root.input.area = .main;
    _ = try overview.event(.{ .conversation = "k7m2qx".* });
    overview.state.cursor.selected = .{ .session = "b4n8wd".* };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    // Six rows leave the card three list rows, fewer than the listed chats, so the wheel has somewhere to scroll.
    const draw: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 140, .height = 6 }, .cell_size = .{} };
    const frame = try overview.root.widget().draw(draw);
    const selected = overview.app_sessions.props.selected.?;
    const target = (try view.Lines.at(arena.allocator(), &overview.state, selected, 38, overview.caps, 0)).?.target.?;
    try std.testing.expectEqualStrings("k7m2qx", &target.open);
    try std.testing.expectEqualStrings("b4n8wd", &overview.state.cursor.selected.session);
    const before = overview.app_sessions.list.scroll;
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    try app_events.mouse(&ctx, frame, .{ .col = 4, .row = 4, .button = .wheel_down, .type = .press, .mods = .{} });
    try std.testing.expectEqual(@as(usize, 0), peer.wheels);
    try std.testing.expect(!std.meta.eql(before, overview.app_sessions.list.scroll));
    const scrolled = overview.app_sessions.list.scroll;
    try app_events.mouse(&ctx, frame, .{ .col = 45, .row = 3, .button = .wheel_down, .type = .press, .mods = .{} });
    try std.testing.expectEqual(@as(usize, 1), peer.wheels);
    try std.testing.expectEqualDeep(scrolled, overview.app_sessions.list.scroll);
    Seen.now.listed = 2;
    Seen.now.full_answers = true;
    try walkSoon(overview);
    const revision = overview.state.presentation_revision;
    _ = try service(overview);
    try rig.answered();
    ctx.redraw = false;
    try appEvent(overview, &ctx, .tick);
    try std.testing.expect(!ctx.redraw);
    try rig.lend();
    try std.testing.expect(overview.state.presentation_revision != revision);
    _ = try overview.root.widget().draw(draw);
    try std.testing.expectEqual(@as(usize, 2), overview.state.rows.items.len);
    try std.testing.expectEqual(@as(u16, 38), overview.state.size.width);
    try std.testing.expect(overview.root.session.?.eql(peer.widget()));
}
test "App overview list press follows only after the open child settles and opens once" {
    const Scratch = struct {
        var dir: std.Io.Dir = undefined;
        var count: u8 = 0;
        fn scratch(init: std.process.Init) !std.Io.File {
            count += 1;
            return dir.createFile(init.io, &.{'a' + count}, .{ .read = true });
        }
    };
    const Find = struct {
        fn origin(surface: vxfw.Surface, target: vxfw.Widget, at: vxfw.RelativePoint) ?vxfw.RelativePoint {
            if (surface.widget.eql(target)) return at;
            for (surface.children) |child| {
                if (@This().origin(child.surface, target, .{ .row = at.row + child.origin.row, .col = at.col + child.origin.col })) |found| return found;
            }
            return null;
        }
        fn row(overview: *Self, id: []const u8) i17 {
            for (overview.app_sessions.shown_at) |span| if (span.target) |target| {
                if (target == .open and std.mem.eql(u8, &target.open, id)) return span.row;
            };
            unreachable;
        }
        fn leave(raw: *anyopaque, ctx: *vxfw.EventContext, outcome: SessionFrontend.Outcome) !void {
            const overview: *Self = @ptrCast(@alignCast(raw));
            try std.testing.expectEqualStrings("b4n8wd", &overview.follow.pending.?);
            const frontend = overview.app_session.?.frontend.?;
            try std.testing.expect(frontend.reader.thread == null);
            try std.testing.expect(frontend.skill_task.thread == null);
            try appSessionLeft(raw, ctx, outcome);
        }
        fn open(overview: *Self, ctx: *vxfw.EventContext) !void {
            try std.testing.expect(overview.root.session == null);
            try std.testing.expectEqual(@as(usize, 1), overview.retired.items.len);
            try std.testing.expectEqualStrings("k7m2qx", &overview.follow.return_to.?);
            try std.testing.expectEqualStrings("b4n8wd", &overview.opened);
            Seen.now.conversations += 1;
            Seen.now.conversed = overview.opened;
            try overview.root.openSession(ctx, overview.app_sessions.widget(), null);
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    Scratch.dir = tmp.dir;
    Scratch.count = 0;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests" }, fake_operations, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    Seen.now.listed = 2;
    try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 }) == null);
    try std.testing.expect(try rig.settle() == null);
    overview.ops.open = openSession;
    overview.hooks.scratch = Scratch.scratch;
    try std.testing.expect(try rig.next(.{ .open = .{ .reference = "k7m2qx".* } }) == null);
    defer {
        if (overview.app_session) |left| {
            if (left.frontend) |frontend| frontend.stop();
            overview.disposeSession(left);
            overview.app_session = null;
        }
        for (overview.retired.items) |retired| overview.disposeSession(retired.left);
        overview.retired.deinit(std.testing.allocator);
        overview.retired = .empty;
    }
    overview.app_session.?.frontend.?.app_hooks.leave = Find.leave;
    overview.ops.open = Find.open;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const frame = try overview.root.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 140, .height = 40 }, .cell_size = .{} });
    const origin = Find.origin(frame, overview.app_sessions.widget(), .{ .row = 0, .col = 0 }).?;
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    const original = overview.root.session.?;
    try app_events.mouse(&ctx, frame, .{ .col = 4, .row = @intCast(origin.row + Find.row(overview, "k7m2qx")), .button = .left, .type = .press, .mods = .{} });
    try std.testing.expect(overview.root.session.?.eql(original));
    try std.testing.expect(overview.follow.pending == null);
    try std.testing.expectEqual(@as(usize, 0), Seen.now.conversations);
    try app_events.mouse(&ctx, frame, .{ .col = 4, .row = @intCast(origin.row + Find.row(overview, "b4n8wd")), .button = .left, .type = .press, .mods = .{} });
    try std.testing.expectEqual(@as(usize, 1), Seen.now.conversations);
    try std.testing.expectEqualStrings("b4n8wd", &Seen.now.conversed);
    try std.testing.expect(overview.follow.pending == null);
    try std.testing.expect(!ctx.quit);
}

test "a chat row pressed in the list and released on the Archived tab archives it, and a release on a row or off every list does not" {
    const Find = struct {
        fn originOf(surface: vxfw.Surface, target: vxfw.Widget, from: vxfw.RelativePoint) ?vxfw.RelativePoint {
            if (surface.widget.eql(target)) return from;
            for (surface.children) |child| {
                if (originOf(child.surface, target, .{ .row = from.row + child.origin.row, .col = from.col + child.origin.col })) |found| return found;
            }
            return null;
        }
        fn cell(rig: *Rig, arena: std.mem.Allocator, width: u16, what: union(enum) { row: view.Reference, archived }) !struct { frame: vxfw.Surface, col: u16, row: u16 } {
            var tab: ?struct { col: u16, row: u16 } = null;
            if (what == .archived) {
                var shown = try rig.shown(width, 30);
                defer shown.deinit();
                for (0..30) |row| if (std.mem.indexOf(u8, try shown.line(@intCast(row)), "Archived")) |column| {
                    const line = try shown.line(@intCast(row));
                    tab = .{ .col = @intCast(try std.unicode.utf8CountCodepoints(line[0..column]) + 2), .row = @intCast(row) };
                    break;
                };
            }
            const frame = try rig.overview.root.widget().draw(.{ .arena = arena, .cell_arena = arena, .min = .{}, .max = .{ .width = width, .height = 30 }, .cell_size = .{} });
            switch (what) {
                .row => |reference| {
                    const list = originOf(frame, rig.overview.app_sessions.widget(), .{ .row = 0, .col = 0 }).?;
                    for (rig.overview.app_sessions.shown_at) |span| if (span.target) |target| {
                        if (target == .open and std.mem.eql(u8, &target.open, &reference)) return .{ .frame = frame, .col = @intCast(list.col + 4), .row = @intCast(list.row + span.row) };
                    };
                    return error.RowNotDrawn;
                },
                .archived => {
                    const found = tab orelse return error.ArchivedTabNotDrawn;
                    return .{ .frame = frame, .col = found.col, .row = found.row };
                },
            }
        }
    };
    const Release = enum { tab, row, outside };
    for (std.enums.values(Release)) |released| {
        const on_tab = released == .tab;
        const rig = try openListed();
        defer rig.close();
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var ctx = rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        const carried = shownRow(rig, 1);
        const other = shownRow(rig, 3);
        const press = try Find.cell(rig, arena.allocator(), 140, .{ .row = carried });
        try app_events.mouse(&ctx, press.frame, .{ .col = @intCast(press.col), .row = @intCast(press.row), .button = .left, .type = .press, .mods = .{} });
        try std.testing.expectEqualStrings(&carried, &rig.overview.state.carry.pressed.?);
        const away = try Find.cell(rig, arena.allocator(), 140, .{ .row = other });
        try app_events.mouse(&ctx, away.frame, .{ .col = @intCast(away.col), .row = @intCast(away.row), .button = .left, .type = .drag, .mods = .{} });
        try std.testing.expect(rig.overview.state.carry.carrying);
        var drawn = try rig.shown(140, 30);
        var hint = false;
        for (0..30) |row| hint = hint or std.mem.indexOf(u8, try drawn.line(@intCast(row)), "Archived  · drop here") != null;
        drawn.deinit();
        try std.testing.expect(hint);
        var release = switch (released) {
            .tab => try Find.cell(rig, arena.allocator(), 140, .archived),
            .row => try Find.cell(rig, arena.allocator(), 140, .{ .row = other }),
            .outside => try Find.cell(rig, arena.allocator(), 140, .{ .row = other }),
        };
        if (released == .outside) {
            var shown = try rig.shown(140, 30);
            defer shown.deinit();
            for (0..30) |row| if (std.mem.indexOf(u8, try shown.line(@intCast(row)), "Settings")) |column| {
                release = try Find.cell(rig, arena.allocator(), 140, .{ .row = other });
                release.col = @intCast(column + 2);
                release.row = @intCast(row);
                break;
            };
        }
        try app_events.mouse(&ctx, release.frame, .{ .col = @intCast(release.col), .row = @intCast(release.row), .button = .left, .type = .drag, .mods = .{} });
        try app_events.mouse(&ctx, release.frame, .{ .col = @intCast(release.col), .row = @intCast(release.row), .button = .left, .type = .release, .mods = .{} });
        try std.testing.expect(!rig.overview.state.carry.carrying);
        try std.testing.expect(rig.overview.state.carry.pressed == null);
        if (released == .outside) {
            const tab = try Find.cell(rig, arena.allocator(), 140, .archived);
            try app_events.mouse(&ctx, tab.frame, .{ .col = 100, .row = 20, .button = .left, .type = .press, .mods = .{} });
            try app_events.mouse(&ctx, tab.frame, .{ .col = @intCast(tab.col), .row = @intCast(tab.row), .button = .left, .type = .drag, .mods = .{} });
            try app_events.mouse(&ctx, tab.frame, .{ .col = @intCast(tab.col), .row = @intCast(tab.row), .button = .left, .type = .release, .mods = .{} });
        }
        try std.testing.expect(try rig.settle() == null);
        try std.testing.expectEqual(@as(usize, if (on_tab) 1 else 0), Seen.now.archives);
        if (on_tab) {
            try std.testing.expectEqualStrings(&carried, &Seen.now.archive_session);
            try std.testing.expect(Seen.now.archive_requested);
        }
    }
}

test "NO_COLOR leaves the terminal background alone" {
    const rig = try openOverview();
    defer rig.close();
    try rig.environ.put("NO_COLOR", "1");
    var cancellation: client.Cancellation = .{};
    const overview = try create(rig.init, rig.overview.options, undefined, fake_operations, &cancellation);
    defer overview.destroy();
    overview.attention = &rig.attention;
    try std.testing.expectEqual(Caps.Depth.none, overview.caps.depth);
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    try appEvent(overview, &ctx, .{ .color_report = .{ .kind = .bg, .value = .{ 255, 255, 255 } } });
    try std.testing.expectEqualStrings("", rig.signalled());
}

test "App sidebar card follows overview locale across layouts and screen selection" {
    const rig = try openOverview();
    defer rig.close();
    try rig.environ.put("NO_COLOR", "1");
    const session: vxfw.Text = .{ .text = "Session" };
    for ([_]struct { locale: []const u8, glyph: []const u8, unicode: bool }{
        .{ .locale = "C", .glyph = "|", .unicode = false },
        .{ .locale = "en_US.UTF-8", .glyph = "│", .unicode = true },
    }) |case| {
        try rig.environ.put("LC_ALL", case.locale);
        var cancellation: client.Cancellation = .{};
        const overview = try create(rig.init, rig.overview.options, undefined, fake_operations, &cancellation);
        defer overview.destroy();
        overview.attention = &rig.attention;
        try std.testing.expectEqual(case.unicode, overview.caps.unicode);
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        for (0..2) |paint| {
            if (paint != 0) try overview.paintCursor();
            for ([_]bool{ false, true }) |open| {
                if (open) try overview.root.openSession(&events, session.widget(), null) else try overview.root.closeSession(&events);
                for ([_]u16{ 46, 99, 100, 140 }) |width| {
                    const surface = try overview.root.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 24 }, .cell_size = .{} });
                    const layout = surface.children[0].surface;
                    if (open and width >= Root.split_at) {
                        const gap = layout.children[1].surface;
                        for (gap.buffer) |cell| try std.testing.expectEqualStrings(" ", cell.char.grapheme);
                        const card = layout.children[0].surface;
                        try std.testing.expectEqualStrings(case.glyph, card.buffer[@as(usize, 5) * card.size.width].char.grapheme);
                    } else try std.testing.expect(layout.widget.eql(if (open) session.widget() else overview.widget()));
                    var screen: vaxis.Screen = try .init(arena.allocator(), .{ .cols = width, .rows = 24, .x_pixel = 0, .y_pixel = 0 });
                    const window: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = width, .height = 24, .screen = &screen };
                    try surface.render(window, (overview.root.session orelse overview.widget()));
                    if (!case.unicode) for (screen.buf) |cell| {
                        for (cell.char.grapheme) |byte| try std.testing.expect(byte < 0x80);
                    };
                }
            }
        }
    }
}

test "App list clicks validate present and removed targets with open and closed chats" {
    const Click = struct {
        var dir: std.Io.Dir = undefined;
        var files: u8 = 0;
        fn scratch(init: std.process.Init) !std.Io.File {
            files += 1;
            return dir.createFile(init.io, &.{'a' + files}, .{ .read = true });
        }
        fn origin(surface: vxfw.Surface, target: vxfw.Widget, at: vxfw.RelativePoint) ?vxfw.RelativePoint {
            if (surface.widget.eql(target)) return at;
            for (surface.children) |child| {
                if (origin(child.surface, target, .{ .row = at.row + child.origin.row, .col = at.col + child.origin.col })) |found| return found;
            }
            return null;
        }
        fn leave(raw: *anyopaque, ctx: *vxfw.EventContext, outcome: SessionFrontend.Outcome) !void {
            const overview: *Self = @ptrCast(@alignCast(raw));
            try std.testing.expectEqualStrings("b4n8wd", &overview.follow.pending.?);
            const frontend = overview.app_session.?.frontend.?;
            try std.testing.expect(frontend.reader.thread == null);
            try std.testing.expect(frontend.skill_task.thread == null);
            try appSessionLeft(raw, ctx, outcome);
        }
        fn open(overview: *Self, ctx: *vxfw.EventContext) !void {
            try std.testing.expect(overview.root.session == null);
            Seen.now.conversations += 1;
            Seen.now.conversed = overview.opened;
            try overview.root.openSession(ctx, overview.app_sessions.widget(), null);
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    Click.dir = tmp.dir;
    for ([_]bool{ false, true }) |open| {
        for ([_]bool{ true, false }) |present| {
            Click.files = 0;
            var cancellation: client.Cancellation = .{};
            const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests" }, fake_operations, &cancellation);
            defer rig.close();
            const overview = rig.overview;
            Seen.now.listed = 2;
            Seen.now.full_answers = true;
            try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 }) == null);
            try std.testing.expect(try rig.settle() == null);
            defer {
                if (overview.app_session) |left| {
                    if (left.frontend) |frontend| frontend.stop();
                    overview.disposeSession(left);
                    overview.app_session = null;
                }
                for (overview.retired.items) |retired| overview.disposeSession(retired.left);
                overview.retired.deinit(std.testing.allocator);
                overview.retired = .empty;
            }
            if (open) {
                overview.hooks.scratch = Click.scratch;
                overview.ops.open = openSession;
                try std.testing.expect(try rig.next(.{ .open = .{ .reference = "k7m2qx".* } }) == null);
                overview.app_session.?.frontend.?.app_hooks.leave = Click.leave;
            }
            overview.ops.open = Click.open;
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const frame = try overview.root.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 140, .height = 40 }, .cell_size = .{} });
            const at = Click.origin(frame, overview.app_sessions.widget(), .{ .row = 0, .col = 0 }).?;
            const row = for (overview.app_sessions.shown_at) |span| {
                if (span.target) |target| if (target == .open and std.mem.eql(u8, &target.open, "b4n8wd")) break span.row;
            } else unreachable;
            if (!present) {
                Seen.now.listed = 1;
                try walkSoon(overview);
                try std.testing.expect(try rig.settle() == null);
                try std.testing.expect(overview.state.find("b4n8wd".*) == null);
            }
            const previous = overview.root.session;
            const selected = overview.state.cursor.selected;
            var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
            try app_events.mouse(&ctx, frame, .{ .col = 4, .row = @intCast(at.row + row), .button = .left, .type = .press, .mods = .{} });
            try std.testing.expectEqual(@as(usize, @intFromBool(present)), Seen.now.conversations);
            try std.testing.expect(overview.follow.pending == null);
            try std.testing.expect(!ctx.quit);
            if (present) {
                try std.testing.expectEqualStrings("b4n8wd", &Seen.now.conversed);
                try std.testing.expectEqualStrings("b4n8wd", &overview.state.cursor.selected.session);
                try std.testing.expectEqual(@as(usize, @intFromBool(open)), overview.retired.items.len);
            } else {
                try std.testing.expectEqual(selected, overview.state.cursor.selected);
                try std.testing.expectEqual(@as(usize, 0), overview.retired.items.len);
                if (previous) |widget_| try std.testing.expect(overview.root.session.?.eql(widget_)) else try std.testing.expect(overview.root.session == null);
            }
        }
    }
}

test "App root navigation shows and focuses the main pane before every Session selection" {
    const Nav = struct {
        var dir: std.Io.Dir = undefined;
        var files: u8 = 0;
        var inits: usize = 0;
        fn scratch(init: std.process.Init) !std.Io.File {
            files += 1;
            return dir.createFile(init.io, &.{'a' + files}, .{ .read = true });
        }
        fn open(overview: *Self, ctx: *vxfw.EventContext) !void {
            try std.testing.expect(overview.root.session == null);
            try std.testing.expect(!overview.root.input.layer.settingsOpen());
            try std.testing.expect((try focus(ctx)).eql(overview.widget()));
            Seen.now.conversations += 1;
            Seen.now.conversed = overview.opened;
            try overview.root.openSession(ctx, @This().widget(overview), null);
        }
        fn widget(overview: *Self) vxfw.Widget {
            return .{ .userdata = overview, .eventHandler = @This().event, .drawFn = @This().draw };
        }
        fn event(_: *anyopaque, _: *vxfw.EventContext, input: vxfw.Event) !void {
            if (input == .init) inits += 1;
        }
        fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
            const overview: *Self = @ptrCast(@alignCast(raw));
            return .{ .widget = @This().widget(overview), .size = ctx.max.size(), .buffer = &.{}, .children = &.{} };
        }
        fn contains(surface: vxfw.Surface, target: vxfw.Widget) bool {
            if (surface.widget.eql(target)) return true;
            for (surface.children) |child| if (contains(child.surface, target)) return true;
            return false;
        }
        fn focus(ctx: *vxfw.EventContext) !vxfw.Widget {
            var i = ctx.cmds.items.len;
            while (i > 0) {
                i -= 1;
                if (ctx.cmds.items[i] == .request_focus) return ctx.cmds.items[i].request_focus;
            }
            return error.TestUnexpectedResult;
        }
    };
    const Guard = enum { allowed, pending, action, command };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    Nav.dir = tmp.dir;
    for ([_]bool{ true, false }) |settings_open| {
        for ([_]u16{ 140, 46 }) |width| {
            for ([_]bool{ false, true }) |retained| {
                for ([_]view.Reference{ "k7m2qx".*, "b4n8wd".* }) |target| {
                    for (std.enums.values(Guard)) |guard| {
                        if (!retained and guard != .allowed) continue;
                        errdefer std.debug.print("navigation: settings={any}, width={d}, retained={any}, target={s}, guard={s}\n", .{ settings_open, width, retained, target, @tagName(guard) });
                        Nav.files = 0;
                        Nav.inits = 0;
                        var cancellation: client.Cancellation = .{};
                        const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests" }, fake_operations, &cancellation);
                        defer rig.close();
                        const overview = rig.overview;
                        Seen.now.listed = 2;
                        try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 }) == null);
                        try std.testing.expect(try rig.settle() == null);
                        defer {
                            if (overview.app_session) |left| {
                                if (left.frontend) |frontend| frontend.stop();
                                overview.disposeSession(left);
                                overview.app_session = null;
                            }
                            for (overview.retired.items) |retired_session| overview.disposeSession(retired_session.left);
                            overview.retired.deinit(std.testing.allocator);
                            overview.retired = .empty;
                        }
                        if (retained) {
                            overview.hooks.scratch = Nav.scratch;
                            overview.ops.open = openSession;
                            try std.testing.expect(try rig.next(.{ .open = .{ .reference = "k7m2qx".* } }) == null);
                        }
                        overview.ops.open = Nav.open;
                        const original = overview.root.session;
                        const frontend = if (overview.app_session) |left| left.frontend else null;
                        const same = retained and std.mem.eql(u8, &target, "k7m2qx");
                        if (frontend) |held| {
                            held.reading.opening.on(.{ .landed = .opening });
                            switch (guard) {
                                .allowed => {},
                                .pending => {
                                    held.submission.core.intent = .{ .message = held.input.submitText("pending message") };
                                    held.submission.core.progress.state = .submitting;
                                },
                                .action => held.app_consent.apply(.{ .prepared = 42 }),
                                .command => held.inspection.busy = true,
                            }
                        }
                        var ctx = rig.context();
                        defer ctx.cmds.deinit(std.testing.allocator);
                        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
                        defer arena.deinit();
                        const draw_context: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 24 }, .cell_size = .{} };
                        _ = try overview.root.widget().draw(draw_context);
                        if (settings_open) {
                            try overview.root.openSettings(&ctx);
                            const settings = try overview.root.widget().draw(draw_context);
                            try std.testing.expect(Nav.contains(settings, overview.root.settings_page.widget()));
                            try std.testing.expect((try Nav.focus(&ctx)).eql(overview.root.settings_page.widget()));
                        }
                        ctx.cmds.clearRetainingCapacity();
                        ctx.redraw = false;
                        try overview.appNext(&ctx, try overview.event(.{ .clicked = .{ .target = .{ .open = target } } }));
                        try std.testing.expect(!ctx.quit);
                        try std.testing.expect(ctx.redraw);
                        try std.testing.expect(!overview.root.input.layer.settingsOpen());
                        try std.testing.expect(!overview.root.settings_page.hasChoice());
                        try std.testing.expect(overview.follow.pending == null);
                        const kept = retained and (same or guard != .allowed);
                        try std.testing.expectEqual(@as(usize, @intFromBool(!kept)), Seen.now.conversations);
                        try std.testing.expectEqual(@as(usize, @intFromBool(!kept)), Nav.inits);
                        try std.testing.expectEqual(@as(usize, @intFromBool(retained and !kept)), overview.retired.items.len);
                        const notice: ?[]const u8 = if (kept and !same) switch (guard) {
                            .allowed => unreachable,
                            .pending => "Esc returns to the overview once the original is confirmed.",
                            .action => "Links open once the Action is decided.",
                            .command => "Links open once the command ends.",
                        } else null;
                        if (kept) {
                            if (notice) |reason| {
                                try say_text.expect(reason, frontend.?.notice.pending() orelse return error.TestUnexpectedResult);
                            } else try std.testing.expect(frontend.?.notice.pending() == null);
                        }
                        const requested = try Nav.focus(&ctx);
                        try std.testing.expect(requested.eql(overview.root.session.?));
                        try requested.handleEvent(&ctx, .focus_in);
                        const selected = try overview.root.widget().draw(draw_context);
                        try std.testing.expect(Nav.contains(selected, overview.root.session.?));
                        try std.testing.expect(!Nav.contains(selected, overview.root.settings_page.widget()));
                        const focused = try Nav.focus(&ctx);
                        try std.testing.expect(focused.eventHandler != null);
                        try std.testing.expect(Nav.contains(selected, focused));
                        try std.testing.expectEqual(width >= Root.split_at, overview.root.listVisible());
                        if (kept) {
                            const held = frontend.?;
                            try std.testing.expect(overview.root.session.?.eql(original.?));
                            try std.testing.expect(overview.app_session.?.frontend.? == held);
                            try std.testing.expect(focused.eql(held.app_input.composer.widget()));
                            switch (guard) {
                                .allowed => {},
                                .pending => {
                                    try std.testing.expectEqual(.submitting, held.submission.core.progress.state);
                                    try std.testing.expectEqualStrings("pending message", try held.input.message(held.submission.core.intent.?.message));
                                },
                                .action => try std.testing.expectEqual(@as(?u64, 42), held.app_consent.ready()),
                                .command => try std.testing.expect(held.inspection.running()),
                            }
                            if (notice) |reason| {
                                var shown = try rig.shown(width, 24);
                                defer shown.deinit();
                                try std.testing.expect(std.mem.indexOf(u8, try shown.text(), reason[0..31]) != null);
                            }
                        } else try std.testing.expectEqualStrings(&target, &Seen.now.conversed);
                    }
                }
            }
        }
    }
}

fn sui4SettingsEntry() !void {
    const Settings = struct {
        var dir: std.Io.Dir = undefined;
        var files: u8 = 0;
        fn scratch(init: std.process.Init) !std.Io.File {
            files += 1;
            return dir.createFile(init.io, &.{'a' + files}, .{ .read = true });
        }
        fn origin(surface: vxfw.Surface, target: vxfw.Widget, at: vxfw.RelativePoint) ?vxfw.RelativePoint {
            if (surface.widget.eql(target)) return at;
            for (surface.children) |child| {
                if (origin(child.surface, target, .{ .row = at.row + child.origin.row, .col = at.col + child.origin.col })) |found| return found;
            }
            return null;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    Settings.dir = tmp.dir;
    for ([_]u16{ 46, 140 }) |width| {
        for ([_]bool{ false, true }) |retained| {
            errdefer std.debug.print("Settings row: width={d}, retained={any}\n", .{ width, retained });
            Settings.files = 0;
            var cancellation: client.Cancellation = .{};
            const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests" }, fake_operations, &cancellation);
            defer rig.close();
            const overview = rig.overview;
            Seen.now.listed = 2;
            Seen.now.full_answers = true;
            try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 }) == null);
            try std.testing.expect(try rig.settle() == null);
            defer {
                if (overview.app_session) |left| {
                    if (left.frontend) |frontend| frontend.stop();
                    overview.disposeSession(left);
                    overview.app_session = null;
                }
                overview.retired.deinit(std.testing.allocator);
                overview.retired = .empty;
            }
            if (retained) {
                overview.hooks.scratch = Settings.scratch;
                overview.ops.open = openSession;
                try std.testing.expect(try rig.next(.{ .open = .{ .reference = "k7m2qx".* } }) == null);
                _ = overview.app_session.?.frontend.?.input.append("retained draft");
            }
            const previous = overview.root.session;
            const previous_selection = overview.state.cursor.selected;
            const frontend = if (overview.app_session) |left| left.frontend else null;
            var ctx = rig.context();
            defer ctx.cmds.deinit(std.testing.allocator);
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const draw_context: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 24 }, .cell_size = .{} };
            _ = try overview.root.widget().draw(draw_context);
            if (retained) {
                try appClick(overview, &ctx, .settings);
            } else {
                try app_events.send(&ctx, "\x1b[F", overview.root.widget(), overview.widget());
                try std.testing.expect(overview.state.cursor.selected == .settings);
                try std.testing.expect(!overview.root.input.layer.settingsOpen());
                try app_events.send(&ctx, "\r", overview.root.widget(), overview.widget());
            }
            try std.testing.expect(overview.root.input.layer.settingsOpen());
            if (retained) {
                try std.testing.expectEqual(previous_selection, overview.state.cursor.selected);
            } else {
                try std.testing.expect(overview.state.cursor.selected == .settings);
            }
            try std.testing.expect(!ctx.quit);
            try std.testing.expect(ctx.redraw);
            const focus = ctx.cmds.items[ctx.cmds.items.len - 1].request_focus;
            try std.testing.expect(focus.eql(overview.root.settings_page.widget()));
            try focus.handleEvent(&ctx, .focus_in);
            const opened = try overview.root.widget().draw(draw_context);
            try std.testing.expect(Settings.origin(opened, focus, .{ .row = 0, .col = 0 }) != null);
            try std.testing.expectEqual(width >= Root.split_at, overview.root.listVisible());
            var shown = try rig.shown(width, 24);
            defer shown.deinit();
            const settings_origin = Settings.origin(opened, focus, .{ .row = 0, .col = 0 }).?;
            try std.testing.expect(std.mem.indexOf(u8, try shown.line(@intCast(settings_origin.row)), "Rui") != null);
            try std.testing.expect(std.mem.indexOf(u8, try shown.text(), "Notifications") != null);
            if (previous) |widget_| {
                try std.testing.expect(overview.root.session.?.eql(widget_));
                try std.testing.expect(overview.app_session.?.frontend.? == frontend.?);
                try std.testing.expectEqualStrings("retained draft", frontend.?.input.composition().bytes);
                // The chat behind Settings keeps its draft but is not shown while the dialog is open.
                try std.testing.expect(std.mem.indexOf(u8, try shown.text(), "retained draft") == null);
            } else try std.testing.expect(overview.root.session == null);
            try std.testing.expectEqual(@as(usize, 0), Seen.now.conversations);
            try std.testing.expectEqual(@as(usize, 0), overview.retired.items.len);
        }
    }
}

test "App settings receives the build version from its Overview owner" {
    const rig = try openOverview();
    defer rig.close();
    try std.testing.expectEqualStrings(@import("build_identity.zig").version(), rig.overview.root.settings_page.version);
}

test "App settings typed saves own their strings and settle through the Overview worker" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = path[0..try tmp.dir.realPath(std.testing.io, &path)];
    const confirmed: preferences.LastChat = .{
        .store = try .from("/store"),
        .connection = provider_route.nameOf(.codex),
        .model = try .from("remembered-model"),
        .effort = .high,
    };
    const original_revision = (try preferences.load(home)).defaults_revision;
    try std.testing.expect(try preferences.rememberChat(home, original_revision, confirmed, .keep));
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = home, .directory = "/requests", .provider = "codex", .model = "gpt-6-luna" }, fake_operations, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    const backend = overview.root.settings_page.backend.?;
    try std.testing.expectEqual(AppSettings.SaveState.idle, backend.save_state(backend.context));
    try std.testing.expect(try rig.press("kept draft") == null);
    var provider = "codex".*;
    var model = "gpt-5.5".*;
    try overview.saveDefaults(.{ .provider = .{ .set = &provider }, .model = .{ .set = &model }, .reasoning_effort = .{ .set = .low }, .notifications = false, .permission_mode = .{ .set = .ask } });
    @memset(&provider, 'x');
    @memset(&model, 'x');
    try std.testing.expectEqual(AppSettings.SaveState.pending, backend.save_state(backend.context));
    try std.testing.expect((try preferences.load(home)).notifications);
    try std.testing.expectError(error.DefaultsUnavailable, overview.saveDefaults(.{ .notifications = true }));
    try std.testing.expect(try rig.settle() == null);
    const saved = try preferences.load(home);
    try std.testing.expect(saved.last_chat == null and saved.defaults_revision > original_revision);
    try std.testing.expectEqualStrings("codex", saved.provider.slice());
    try std.testing.expectEqualStrings("gpt-5.5", saved.model.slice());
    try std.testing.expectEqual(@as(?model_capability.ReasoningEffort, .low), saved.reasoning_effort);
    try std.testing.expect(!saved.notifications);
    try std.testing.expectEqual(@as(?protocol.PermissionMode, .ask), saved.permission_mode);
    try std.testing.expectEqual(AppSettings.SaveState.saved, backend.save_state(backend.context));
    try std.testing.expectEqualStrings("gpt-5.5", overview.state.default.?.model.slice());

    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    try overview.root.openSettings(&ctx);
    const page = &overview.root.settings_page;
    try std.testing.expect(try preferences.rememberChat(home, saved.defaults_revision, confirmed, .keep));
    page.select(.notifications);
    try page.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.enter } });
    try std.testing.expectEqual(AppSettings.SaveState.pending, backend.save_state(backend.context));
    try std.testing.expect(!page.stored.values.notifications);
    try std.testing.expect(try rig.settle() == null);
    try page.widget().handleEvent(&ctx, .tick);
    try std.testing.expect(page.stored.values.notifications);
    try std.testing.expect(page.failures.get(.notifications) == null);
    try std.testing.expect((try preferences.load(home)).lastChat("/store") != null);

    page.select(.permissions);
    for ([_]protocol.PermissionMode{ .bypass, .ask }) |mode| {
        try page.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.enter } });
        try std.testing.expect(page.hasChoice());
        page.panel.cursor.point(if (mode == .bypass) 0 else 1);
        try page.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.enter } });
        try std.testing.expectEqual(AppSettings.SaveState.pending, backend.save_state(backend.context));
        try std.testing.expectEqual(@as(?AppSettings.Row, .permissions), page.requests.saving);
        try std.testing.expect(try rig.settle() == null);
        try page.widget().handleEvent(&ctx, .tick);
        try std.testing.expectEqual(mode, (try preferences.load(home)).permission_mode.?);
        try std.testing.expectEqual(@as(?protocol.PermissionMode, mode), page.stored.values.permission_mode);
        try std.testing.expectEqual(@as(?AppSettings.Row, null), page.requests.saving);
        try std.testing.expectEqualStrings("gpt-5.5", overview.state.default.?.model.slice());
    }
}

test "startup model survives unrelated Settings saves before and after choice" {
    const unrelated = [_]preferences.Edit{
        .{ .notifications = false },
        .{ .permission_mode = .{ .set = .ask } },
        .{ .reasoning_effort = .{ .set = .low } },
    };
    for ([_]bool{ false, true }) |chosen| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const home = path[0..try tmp.dir.realPath(std.testing.io, &path)];
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = home, .workspace = "/work", .home = home, .directory = home, .provider = "openai", .model = "", .selectors = .{ .provider = "openai" } }, fake_operations, &cancellation);
        defer rig.close();
        const overview = rig.overview;
        const pending = view.Default.of("openai", "").?;
        if (chosen) try std.testing.expect(try rig.next(try overview.event(.{ .startup_model_picked = view.Default.of("openai", "local-model").? })) == null);
        for (unrelated) |edit| {
            try overview.saveDefaults(edit);
            try overview.flushSaves();
            try std.testing.expectEqual(AppSettings.SaveState.saved, overview.defaultsSave());
            try std.testing.expect(pending.eql(&overview.state.nextStart().?));
            if (chosen) {
                const draft = overview.app_session.?.frontend.?.draftCreation().?;
                try std.testing.expectEqualStrings("local-model", draft.route.model.slice());
            }
        }
        try overview.saveDefaults(.{ .provider = .{ .set = "openai" }, .model = .{ .set = "replacement-model" } });
        try overview.flushSaves();
        try std.testing.expectEqualStrings("replacement-model", overview.state.nextStart().?.model.slice());
    }
}

test "App settings typed worker failure reaches its row and a later save recovers" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = path[0..try tmp.dir.realPath(std.testing.io, &path)];
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = home, .directory = "/requests" }, fake_operations, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    try overview.root.openSettings(&ctx);
    const page = &overview.root.settings_page;
    page.select(.notifications);
    try page.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.enter } });
    const obstruction = try tmp.dir.createFile(std.testing.io, ".config", .{});
    obstruction.close(std.testing.io);
    try std.testing.expect(try rig.settle() == null);
    try page.widget().handleEvent(&ctx, .tick);
    try std.testing.expect(overview.defaultsSave() == .failed);
    try std.testing.expectEqualStrings(" · couldn't save", page.failures.get(.notifications).?);
    try std.testing.expect(!overview.state.left);
    try tmp.dir.deleteFile(std.testing.io, ".config");
    try std.testing.expect((try preferences.load(home)).notifications);
    try page.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.enter } });
    try std.testing.expect(try rig.settle() == null);
    try page.widget().handleEvent(&ctx, .tick);
    try std.testing.expect(!page.stored.values.notifications);
    try std.testing.expect(page.failures.get(.notifications) == null);
    try std.testing.expect(overview.defaultsSave() == .saved);
}

test "App settings typed admission and Upgrade stay within the Overview owner" {
    const rig = try openOverview();
    defer rig.close();
    const overview = rig.overview;
    const backend = overview.root.settings_page.backend.?;
    const gpa = overview.init.gpa;
    var failing: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = 0 });
    overview.init.gpa = failing.allocator();
    const refused = overview.saveDefaults(.{ .model = .{ .set = "example-chat" } });
    overview.init.gpa = gpa;
    try std.testing.expectError(error.OutOfMemory, refused);
    try std.testing.expectEqual(@as(usize, 0), overview.commands.queued().len);
    try std.testing.expectEqual(AppSettings.SaveState.idle, backend.save_state(backend.context));
    while (!overview.commands.full()) try overview.commands.add(.list);
    try std.testing.expectError(error.DefaultsUnavailable, overview.saveDefaults(.{ .notifications = false }));
    overview.commands = .{};
    try overview.startUpgrade();
    try std.testing.expectEqual(@as(?upgrade_status.Run, .checking), backend.run(backend.context));
    try std.testing.expect(!overview.upgrade_job.life.started());
    try std.testing.expectEqual(@as(usize, 0), overview.commands.queued().len);
    try std.testing.expectError(error.DefaultsUnavailable, overview.saveDefaults(.{ .notifications = false }));
    try overview.startUpgrade();
    try std.testing.expectEqual(@as(?upgrade_status.Run, .checking), backend.run(backend.context));
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    try overview.root.openSettings(&ctx);
    ctx.phase = .capturing;
    try overview.root.widget().captureEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.escape } });
    try std.testing.expect(overview.upgrade_job.life.cancelling);
    try std.testing.expect(overview.root.input.layer.settingsOpen());
    const page = overview.root.settings_page.widget();
    const selected = overview.state.cursor.selected;
    try app_events.send(&ctx, "x\x1b[H\x18", overview.root.widget(), page);
    try std.testing.expectEqual(selected, overview.state.cursor.selected);
    try std.testing.expect(!ctx.quit and overview.root.input.layer.settingsOpen());
    try app_events.send(&ctx, "\x03", overview.root.widget(), page);
    try std.testing.expect(ctx.quit);
    ctx.quit = false;
    _ = try overview.event(.leave);
    try std.testing.expectError(error.UpgradeUnavailable, overview.startUpgrade());
    try std.testing.expectError(error.DefaultsUnavailable, overview.saveDefaults(.{ .notifications = false }));
}

test "Settings' reorder of a connection runs off the event loop, shows saving until the file answers, and takes one ask at a time" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = path[0..try tmp.dir.realPath(std.testing.io, &path)];
    var private = try tmp.dir.createDirPathOpen(std.testing.io, "store", .{ .permissions = .fromMode(0o700) });
    defer private.close(std.testing.io);
    var store_path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const store = store_path[0..try private.realPath(std.testing.io, &store_path)];
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = store, .workspace = "/work", .home = home, .directory = "/requests" }, fake_operations, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    const moved = @import("connection.zig").Name.parse("work").?;
    const other = @import("connection.zig").Name.parse("home").?;
    const backend = overview.settingsBackend();
    try std.testing.expectEqual(@as(?@import("connections_panel.zig").Moved, null), backend.moved_of.?(backend.context, moved));
    backend.move_connection.?(backend.context, moved, .down);
    try std.testing.expectEqual(@as(?@import("connections_panel.zig").Moved, .moving), backend.moved_of.?(backend.context, moved));
    try std.testing.expectEqual(@as(?@import("connections_panel.zig").Moved, null), backend.moved_of.?(backend.context, other));
    // A second ask while the first is being written is not queued: a retry of a non-idempotent move would move twice.
    const queued = overview.commands.queued().len;
    backend.move_connection.?(backend.context, other, .up);
    try std.testing.expectEqual(queued, overview.commands.queued().len);
    try std.testing.expect(try rig.settle() == null);
    // The store has no settings document, so there is nothing to move.
    try std.testing.expectEqual(@as(?@import("connections_panel.zig").Moved, .absent), backend.moved_of.?(backend.context, moved));
    backend.move_connection.?(backend.context, other, .up);
    try std.testing.expectEqual(@as(?@import("connections_panel.zig").Moved, .moving), backend.moved_of.?(backend.context, other));
    try std.testing.expectEqual(@as(?@import("connections_panel.zig").Moved, null), backend.moved_of.?(backend.context, moved));
}

test "Connections keeps staged key cleanup instructions after a failed save on screen or departure" {
    for ([_]bool{ false, true }) |leaving| {
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, fake_operations, &cancellation);
        defer rig.close();
        const overview = rig.overview;
        const backend = overview.settingsBackend();
        const name = ConnectionName.parse("edge").?;
        try backend.edit_connections.?.submit(backend.context, name, .{ .remove = @splat(0) });
        overview.job = overview.commands.next(false).?;
        if (leaving) _ = try overview.event(.leave);
        overview.answer = .{ .connection_edit = .{ .saved = null, .result = .{ .answered = .{ .failed = .{
            .cause = error.InputOutput,
            .cleanup = .{ .cause = error.AccessDenied, .key_file = try .from("/store/owner's staged key") },
        } } } } };
        if (leaving) {
            try std.testing.expectError(error.InputOutput, overview.deliver({}));
        } else {
            try std.testing.expectEqual(null, try overview.deliver({}));
            try std.testing.expectEqualStrings("Could not save. Exit Rui for private key cleanup instructions.", overview.root.settings_page.connection_notice.?);
        }
        var bytes: [512]u8 = undefined;
        var receipt = std.Io.Writer.fixed(&bytes);
        try overview.writeConnectionFailures(&receipt);
        try std.testing.expectEqualStrings(
            "Connection not saved (InputOutput); private key cleanup unconfirmed (AccessDenied). Remove the unreferenced staged key with: rm -f -- $'/store/owner\\'s staged key'\n",
            receipt.buffered(),
        );
    }
}

test "Settings' restart of the Host runs off the event loop, shows running until it answers, and reports a failure on departure" {
    const Fake = struct {
        fn restarted(_: *Self, _: client.Requests) anyerror!Restarted {
            var out: Restarted = .{ .category = .restarted };
            out.words.set("restarted") catch unreachable;
            return out;
        }
    };
    var cancellation: client.Cancellation = .{};
    var ops = fake_operations;
    ops.restart = Fake.restarted;
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    const backend = overview.settingsBackend();
    try std.testing.expect(backend.restart_of.?(backend.context).view == .idle);
    backend.restart_host.?(backend.context);
    try std.testing.expect(backend.restart_of.?(backend.context).view == .running);
    // A second ask while the first runs is not queued.
    const queued = overview.commands.queued().len;
    backend.restart_host.?(backend.context);
    try std.testing.expectEqual(queued, overview.commands.queued().len);
    try std.testing.expect(try rig.settle() == null);
    const shown = backend.restart_of.?(backend.context);
    try std.testing.expect(shown.view == .done);
    try std.testing.expectEqualStrings("restarted", shown.words);
    // A restart that fails reaches the departure, which has no row left to show it on.
    _ = try overview.event(.leave);
    overview.job = .restart;
    overview.answer = .none;
    try std.testing.expectError(error.HostRefused, overview.deliver(error.HostRefused));
    try std.testing.expect(backend.restart_of.?(backend.context).view == .done);
    // A restart still queued when the terminal leaves is run and reported, whatever it came to.
    for ([_]?anyerror{ null, error.HostRefused }) |failure| {
        const Later = struct {
            var failing: ?anyerror = null;
            fn run(_: *Self, _: client.Requests) anyerror!Restarted {
                var out: Restarted = .{ .category = .restarted, .failure = failing };
                out.words.set("restarted") catch unreachable;
                return out;
            }
        };
        Later.failing = failure;
        var later_cancellation: client.Cancellation = .{};
        var later_ops = fake_operations;
        later_ops.restart = Later.run;
        const later = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, later_ops, &later_cancellation);
        defer later.close();
        const later_backend = later.overview.settingsBackend();
        later_backend.restart_host.?(later_backend.context);
        _ = try later.overview.event(.leave);
        if (failure) |err| {
            try std.testing.expectError(err, later.overview.flushSaves());
        } else {
            try later.overview.flushSaves();
        }
        try std.testing.expect(later_backend.restart_of.?(later_backend.context).view == .done);
    }
}

test "A reorder asked before the terminal leaves is written and reported on departure, whatever it came to" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = path[0..try tmp.dir.realPath(std.testing.io, &path)];
    var private = try tmp.dir.createDirPathOpen(std.testing.io, "store", .{ .permissions = .fromMode(0o700) });
    defer private.close(std.testing.io);
    var store_path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const store = store_path[0..try private.realPath(std.testing.io, &store_path)];
    const name = @import("connection.zig").Name.parse("work").?;
    const Moved = @import("connections_panel.zig").Moved;
    // Written and settled: the store has no settings document, so the answer is "not in host.json" and nothing is reported.
    {
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = store, .workspace = "/work", .home = home, .directory = "/requests" }, fake_operations, &cancellation);
        defer rig.close();
        const overview = rig.overview;
        const backend = overview.settingsBackend();
        backend.move_connection.?(backend.context, name, .down);
        _ = try overview.event(.leave);
        try overview.flushSaves();
        try std.testing.expectEqual(@as(?Moved, .absent), backend.moved_of.?(backend.context, name));
    }
    // Refused by the store: the departure carries the failure.
    {
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = "/nonexistent-store-for-reorder/a", .workspace = "/work", .home = home, .directory = "/requests" }, fake_operations, &cancellation);
        defer rig.close();
        const overview = rig.overview;
        const backend = overview.settingsBackend();
        backend.move_connection.?(backend.context, name, .down);
        _ = try overview.event(.leave);
        try std.testing.expect(std.meta.isError(overview.flushSaves()));
        try std.testing.expectEqual(@as(?Moved, .failed), backend.moved_of.?(backend.context, name));
    }
    // Published but unconfirmed: the departure says so, though no error came from the write itself.
    {
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = store, .workspace = "/work", .home = home, .directory = "/requests" }, fake_operations, &cancellation);
        defer rig.close();
        const overview = rig.overview;
        _ = try overview.event(.leave);
        overview.job = .{ .move = .{ .name = name, .direction = .down } };
        overview.answer = .{ .moved = .{ .uncertain = error.DirectorySyncFailed } };
        try std.testing.expectError(error.SavedOrderUnconfirmed, overview.deliver({}));
        try std.testing.expectEqual(@as(?Moved, .uncertain), overview.settingsBackend().moved_of.?(overview.settingsBackend().context, name));
    }
}

test "App settings typed queued saves settle on departure and retain failures" {
    for ([_]bool{ false, true }) |fail| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const home = path[0..try tmp.dir.realPath(std.testing.io, &path)];
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = home, .directory = "/requests" }, fake_operations, &cancellation);
        defer rig.close();
        const overview = rig.overview;
        if (fail) try overview.saveDefaults(.{ .provider = .{ .set = "not-a-provider" } }) else try overview.saveDefaults(.{ .notifications = false });
        _ = try overview.event(.leave);
        if (fail) {
            try std.testing.expectError(error.UnsupportedPreferenceProvider, overview.flushSaves());
            try std.testing.expect(overview.defaultsSave() == .failed);
        } else {
            try overview.flushSaves();
            try std.testing.expect(!(try preferences.load(home)).notifications);
            try std.testing.expect(overview.defaultsSave() == .saved);
        }
        try std.testing.expectEqual(@as(usize, 0), overview.commands.queued().len);
    }
}

fn controlsAboveScroll() !void {
    for ([_]u16{ 46, 140 }) |width| {
        const rig = try openListed();
        defer rig.close();
        rig.overview.state.default = view.Default.of("codex", "gpt-6-luna");
        _ = try rig.press("\x1b[F\x1b[A");
        const selected = rig.overview.state.cursor.selected.session;
        // Seven rows leave the card four list rows for five chats, so the list scrolls.
        for (0..2) |_| {
            var shown = try rig.shown(width, 7);
            defer shown.deinit();
            var control: ?usize = null;
            var marker: ?usize = null;
            for (0..7) |row| {
                const line = try shown.line(@intCast(row));
                if (std.mem.indexOf(u8, line, "Chats  Archived") != null) control = row;
                if (std.mem.indexOf(u8, line, "↑") != null) marker = row;
            }
            try std.testing.expect(control != null and marker != null and control.? < marker.?);
            const span = for (rig.overview.app_sessions.shown_at) |span| {
                if (span.target) |target| if (target == .open and std.mem.eql(u8, &target.open, &selected)) break span;
            } else return error.SelectedSessionMissing;
            try std.testing.expectEqual(@as(u16, 1), span.height);
        }
        try std.testing.expect(try rig.clickNewSession(width, 7) == null);
        try std.testing.expect(rig.overview.app_session.?.frontend.?.isDraft());
        try std.testing.expect(try rig.settle() == null);
        try std.testing.expect(rig.overview.app_session.?.frontend.?.isDraft());
    }
}

test "SUI-42 sidebar controls and footer survive chat and listing changes" {
    try sidebarControls();
    try sidebarLateListing();
    try sidebarUpgradeStates();
}

fn sidebarControls() !void {
    const Chat = struct {
        const child: vxfw.Text = .{ .text = "Chat transcript" };
        fn open(overview: *Self, ctx: *vxfw.EventContext) !void {
            _ = try overview.event(.{ .conversation = overview.opened });
            try overview.root.openSession(ctx, child.widget(), null);
        }
    };
    const rig = try openListed();
    defer rig.close();
    rig.overview.ops.open = Chat.open;
    _ = try rig.press("\x1b[F\x1b[A");
    var before = try rig.shown(140, 11);
    defer before.deinit();
    try std.testing.expect(std.mem.indexOf(u8, try before.text(), "Chats  Archived") != null);
    const selected = rig.overview.state.cursor.selected.session;
    _ = try rig.press("\r");
    for ([_]u16{ 140, 46, 140, 46 }) |width| {
        var shown = try rig.shown(width, 20);
        defer shown.deinit();
        const text = try shown.text();
        try std.testing.expect(std.mem.indexOf(u8, text, "Chat transcript") != null);
        try std.testing.expectEqual(width == 140, std.mem.indexOf(u8, text, "Chats  Archived") != null);
        try std.testing.expectEqual(width == 140, std.mem.indexOf(u8, text, "Archived") != null);
        if (width == 140) {
            const line = rig.overview.app_sessions.props.selected.?;
            const target = (try view.Lines.at(shown.arena.allocator(), &rig.overview.state, line, 38, rig.overview.caps, 0)).?.target.?;
            try std.testing.expectEqualStrings(&selected, &target.open);
        }
    }
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    _ = try rig.overview.event(.{ .conversation = null });
    try rig.overview.root.closeSession(&ctx);
    for ([_]u16{ 46, 140 }) |width| {
        var shown = try rig.shown(width, 20);
        defer shown.deinit();
        try std.testing.expect(std.mem.indexOf(u8, try shown.text(), "Chats  Archived") != null);
        try std.testing.expect(std.mem.indexOf(u8, try shown.text(), "Chats") != null);
        try std.testing.expect(std.mem.indexOf(u8, try shown.text(), "Archived") != null);
    }
}

fn sidebarLateListing() !void {
    const Chat = struct {
        var dir: std.Io.Dir = undefined;
        var files: u8 = 0;
        fn scratch(init: std.process.Init) !std.Io.File {
            files += 1;
            return dir.createFile(init.io, &.{'a' + files}, .{ .read = true });
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    Chat.dir = tmp.dir;
    Chat.files = 0;
    const rig = try openOverview();
    defer rig.close();
    const overview = rig.overview;
    overview.hooks.scratch = Chat.scratch;
    overview.ops.open = openSession;
    try std.testing.expect(try rig.next(.{ .open = .{ .reference = "k7m2qx".* } }) == null);
    defer {
        if (overview.app_session) |left| {
            if (left.frontend) |frontend| frontend.stop();
            overview.disposeSession(left);
            overview.app_session = null;
        }
        overview.retired.deinit(std.testing.allocator);
        overview.retired = .empty;
    }
    overview.app_session.?.frontend.?.reading.opening.on(.{ .landed = .opening });
    for ([_]bool{ false, true }) |listed| {
        if (listed) {
            Seen.now.listed = listed_references.len;
            try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 }) == null);
            try std.testing.expect(try rig.settle() == null);
        }
        for ([_]vxfw.Size{ .{ .width = 140, .height = 40 }, .{ .width = 46, .height = 30 }, .{ .width = 140, .height = 30 } }) |size| {
            var shown = try rig.shown(size.width, size.height);
            defer shown.deinit();
            try std.testing.expectEqual(size.width == 140, std.mem.indexOf(u8, try shown.text(), "Chats  Archived") != null);
            try std.testing.expect(std.mem.indexOf(u8, try shown.line(size.height - 1), "alt+i info") == null);
            if (size.width == 140) {
                try std.testing.expectEqual(if (listed) listed_references.len else 1, overview.app_sessions.shown_at.len);
                if (listed) {
                    try std.testing.expect(std.mem.indexOf(u8, try shown.text(), "Fix the flaky test") != null);
                    for (overview.app_sessions.shown_at, 0..) |span, index| {
                        try std.testing.expectEqual(@as(i17, @intCast(index)), span.row);
                        try std.testing.expectEqual(@as(u16, 1), span.height);
                    }
                }
            }
        }
    }
    const frontend = overview.app_session.?.frontend.?;
    for ([_]bool{ false, true }) |unicode| for ([_][]const u8{ "", "one\ntwo\nthree" }) |draft| for ([_]bool{ false, true }) |panel| {
        overview.caps.unicode = unicode;
        try std.testing.expect(frontend.input.editor().set(draft, draft.len) == null);
        frontend.panel.open = panel;
        for ([_]u16{ 46, 99, 100, 140 }) |width| for ([_]u16{ 10, 24, 25, 26, 30, 40 }) |height| {
            var shown = try rig.shown(width, height);
            defer shown.deinit();
            const last_row = height - 1;
            // The box's footer rule is the last terminal row; its top rule sits above the typing rows, lifted by a multi-line draft.
            const box_rows: u16 = if (draft.len == 0) 3 else 5;
            // The box is the feed column of the chat pane, so its top rule starts at that column's left edge. Hand-computed:
            // the chat pane starts 41 columns in at 100 and above (sidebar 40 plus its divider). The feed column is at most
            // 84 cells, centred in the room left after the feed inset: at 46 that room is 45 cells, so the column starts at 1;
            // at 99 it is 84 of 98 cells, starting at 1 + 7; at 100 and 140 the chat pane is 59 and 99 wide.
            const box_left: u16 = switch (width) {
                46 => 1,
                99 => 8,
                100 => 43,
                140 => 49,
                else => unreachable,
            };
            // An open info panel grows the box upward past the rule, so its top rule is not seated there.
            if (!panel) try std.testing.expectEqualStrings(if (unicode) "─" else "-", shown.screen.readCell(box_left + 1, last_row + 1 - box_rows).?.char.grapheme);
            try std.testing.expectEqualStrings(if (unicode) "╰" else "+", shown.screen.readCell(box_left, last_row).?.char.grapheme);
            if (width >= Root.split_at) {
                // The sidebar card ends on the composer's bottom row, whatever the draft, with Settings on its edge and
                // page ground (no rule) between the card and the chat.
                try std.testing.expectEqualStrings(if (unicode) "╰" else "+", shown.screen.readCell(0, last_row).?.char.grapheme);
                try std.testing.expectEqualStrings(if (unicode) "╯" else "+", shown.screen.readCell(Root.list_width - 1, last_row).?.char.grapheme);
                try std.testing.expectEqualStrings(" ", shown.screen.readCell(Root.list_width, last_row).?.char.grapheme);
                try std.testing.expectEqualStrings("S", shown.screen.readCell(6, last_row).?.char.grapheme);
            }
            try std.testing.expectEqualStrings(draft, frontend.input.composition().bytes);
        };
    };
    frontend.panel.open = false;
    var focus_ctx = rig.context();
    defer focus_ctx.cmds.deinit(std.testing.allocator);
    try overview.root.focusChat(&focus_ctx);
    try std.testing.expect(try rig.click(6, 29, 140, 30) == null);
    try std.testing.expect(overview.root.input.layer.settingsOpen());
    try std.testing.expect(try rig.press("\x1b") == null);
    try std.testing.expect(frontend.input.editor().set("", 0) == null);
    var laid: @import("draft_layout.zig").FixedBottom = undefined;
    frontend.app_input.bottom = &laid;
    for ([_]u16{ 46, 140 }) |width| for ([_]enum { idle, notice, unconfirmed, rejected, info }{ .idle, .notice, .unconfirmed, .rejected, .info }) |mode| {
        errdefer std.debug.print("geometry mode={s} width={d}\n", .{ @tagName(mode), width });
        frontend.notice.update(.dismiss);
        frontend.submission.core.intent = null;
        frontend.panel.open = mode == .info;
        if (mode == .notice) frontend.notice.update(.{ .show = .{ .say = @import("marks.zig").Say.quiet("Copied 3 lines"), .now_ms = @intCast(@max(std.Io.Clock.real.now(overview.init.io).toMilliseconds(), 0)) } });
        if (mode == .unconfirmed or mode == .rejected or mode == .info) {
            frontend.submission.core.intent = .{ .decision = .{ .action = 19, .choice = .allow_once } };
            frontend.submission.core.progress.state = if (mode == .rejected) .rejected else .unconfirmed;
            frontend.submission.core.key = @splat('K');
        }
        var shown = try rig.shown(width, 30);
        defer shown.deinit();
        const row: u16 = if (mode == .unconfirmed or mode == .rejected) 26 else 27;
        try std.testing.expectEqual(row, laid.rule.?);
        // An open info panel grows the box upward past the rule, so its top rule is not seated there.
        // Hand-computed as above: the feed column starts at 1 in the 46-wide pane and at 49 in the 140-wide one (41 + 8).
        const box_left: u16 = if (width == 46) 1 else 49;
        if (mode != .info) try std.testing.expectEqualStrings(if (overview.caps.unicode) "─" else "-", shown.screen.readCell(box_left + 1, row).?.char.grapheme);
        if (mode == .notice) try std.testing.expect(std.mem.indexOf(u8, try shown.line(29), "Copied 3 lines") != null);
        if (mode == .unconfirmed) try std.testing.expect(std.mem.indexOf(u8, try shown.text(), "Decision not confirmed") != null);
        if (mode == .rejected) try std.testing.expect(std.mem.indexOf(u8, try shown.text(), "Rejected") != null);
        if (width >= Root.split_at) {
            // Settings is the card's bottom edge, on the composer's bottom row whatever sits above the box.
            try std.testing.expectEqual(@as(u16, 29), view.layout(&overview.state).settings.start);
            try std.testing.expectEqualStrings("╰", shown.screen.readCell(0, 29).?.char.grapheme);
            try std.testing.expectEqualStrings(" ", shown.screen.readCell(Root.list_width, row).?.char.grapheme);
            try std.testing.expect(std.mem.indexOf(u8, try shown.line(29), "Settings") != null);
        }
    };
    frontend.panel.open = false;
    for ([_]bool{ false, true }) |decision| for (1..9) |h| {
        frontend.submission.core.intent = if (decision) .{ .decision = .{ .action = 19, .choice = .allow_once } } else null;
        frontend.submission.core.progress.state = .unconfirmed;
        frontend.submission.core.key = @splat('K');
        const height: u16 = @intCast(h);
        var shown = try rig.shown(140, height);
        defer shown.deinit();
        const bottom = laid;
        if (bottom.rule) |row| {
            // The open line box's bottom rule runs along the feed column, from its left edge: 41 + 8 at 140 columns (the 99-cell chat pane, inset 2, 84 cells centred).
            const box_left: u16 = 49;
            try std.testing.expectEqualStrings(if (overview.caps.unicode) "─" else "-", shown.screen.readCell(box_left + 1, row).?.char.grapheme);
        }
        // However short the screen, the card closes on its last row and no rule stands between it and the chat.
        for (0..height) |row| try std.testing.expectEqualStrings(" ", shown.screen.readCell(Root.list_width, @intCast(row)).?.char.grapheme);
        if (height >= 2) try std.testing.expectEqualStrings("╰", shown.screen.readCell(0, height - 1).?.char.grapheme);
    };
    frontend.submission.core.intent = null;
    frontend.panel.open = false;
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    _ = try overview.event(.{ .conversation = null });
    try overview.root.closeSession(&ctx);
    for ([_]u16{ 140, 46 }) |width| {
        var shown = try rig.shown(width, 30);
        defer shown.deinit();
        try std.testing.expect(std.mem.indexOf(u8, try shown.text(), "Chats  Archived") != null);
        try std.testing.expect(std.mem.indexOf(u8, try shown.text(), "Chats") != null);
        try std.testing.expect(std.mem.indexOf(u8, try shown.text(), "Archived") != null);
        try std.testing.expect(std.mem.indexOf(u8, try shown.text(), "Fix the flaky test") != null);
        try std.testing.expect(std.mem.startsWith(u8, try shown.line(29), "╰──── Settings "));
        try std.testing.expectEqualStrings("│", shown.screen.readCell(0, 28).?.char.grapheme);
    }
    try std.testing.expect(try rig.click(6, 29, 46, 30) == null);
    try std.testing.expect(overview.root.input.layer.settingsOpen());
}

fn controlsAboveProvider() !void {
    for ([_]u16{ 46, 140 }) |width| {
        const rig = try openListed();
        defer rig.close();
        const state = &rig.overview.state;
        const row = &state.rows.items[state.order.items[0]];
        row.state = .{ .failed = .{ .since = test_now_s, .code = .{}, .resets_at = null } };
        try row.state.failed.code.set("provider_http_401");
        try std.testing.expect(view.band(state) != null);
        var shown = try rig.shown(width, 4);
        defer shown.deinit();
        // The tabs stay on the card's top edge, above the provider band.
        try std.testing.expect(std.mem.indexOf(u8, try shown.line(0), "Chats  Archived") != null);
    }
}
test "relaunch departure matrix preserves every screen and all unsent drafts" {
    const gpa = std.testing.allocator;
    for (std.enums.values(session_upgrade.Outcome)) |outcome| {
        for ([_]bool{ false, true }) |conversation| {
            for ([_]bool{ false, true }) |guidance| {
                for ([_]bool{ false, true }) |drafted| {
                    var cancellation: client.Cancellation = .{};
                    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "", .directory = "/requests" }, fake_operations, &cancellation);
                    defer rig.close();
                    const overview = rig.overview;
                    var arena: std.heap.ArenaAllocator = .init(gpa);
                    defer arena.deinit();
                    const a = arena.allocator();
                    const receipt: @import("Installation.zig").Receipt = .{
                        .operation_build = try a.dupe(u8, "/published/build"),
                        .selected_after = try a.dupe(u8, "/published/build"),
                        .selected_version = .{ .schema = 60, .patch = 0 },
                    };
                    overview.upgrade_job = .{
                        .allocator = a,
                        .life = .{ .stage = .{ .finished = .install } },
                        .outcome = outcome,
                        .failure = if (guidance) error.ConnectionRefused else null,
                        .checked = .{
                            .candidate = .{
                                .version = .{ .schema = 60, .patch = 0 },
                                .tag = try a.dupe(u8, "v0.60.0"),
                                .archive_name = try a.dupe(u8, "fixture"),
                                .archive_url = try a.dupe(u8, "fixture"),
                                .checksum_url = try a.dupe(u8, "fixture"),
                                .sha256 = @splat(0),
                            },
                            .selected = .absent,
                            .hosts = .{},
                            .home = try a.dupe(u8, "/home"),
                            .store = try a.dupe(u8, "/store"),
                            .running_executable = try a.dupeSentinel(u8, "/old/rui", 0),
                            .path = .{ .state = .selected },
                        },
                        .result = .{
                            .installation = if (outcome == .unchanged) .{ .unchanged = receipt } else .{ .installed = receipt },
                            .hosts = .{ .version = .{ .schema = 1, .patch = 2 }, .entries = try a.dupe(@import("host_restart_report.zig").Entry, &.{.{ .socket = try a.dupe(u8, ""), .store = try a.dupe(u8, "/store"), .state = .{ .outcome = switch (outcome) {
                                .unchanged => .not_needed,
                                .compatible => .{ .ready = .{ .instance = @splat(1), .pid = 42 } },
                                .incompatible => .{ .client_incompatible = 42 },
                            } } }}) },
                            .store = try a.dupe(u8, "/store"),
                        },
                    };
                    overview.state.upgrade.run = overview.upgrade_job.status();
                    try overview.keepUpgrade();
                    try std.testing.expectEqual(guidance, overview.upgrade_guidance);
                    var ending_buffer: [upgrade_status.max_line_bytes]u8 = undefined;
                    const ending = upgrade_status.relaunchLine(overview.state.upgrade.run.?, &ending_buffer, .unicode);
                    if (outcome == .incompatible) {
                        const report = overview.upgrade_report.?.written();
                        try std.testing.expect(std.mem.indexOf(u8, report, "This client cannot safely resume Host requests") != null);
                        try std.testing.expect(std.mem.indexOf(u8, report, "Next: inspect") == null);
                        try std.testing.expect(std.mem.indexOf(u8, ending, "restart rui") == null);
                    }
                    if (drafted) {
                        try overview.session_drafts.put(gpa, "aaaaaa", .{ .bytes = "inactive α", .cursor = 2, .anchor = .{ .position = 7, .end = 9 } });
                        try overview.session_drafts.put(gpa, "bbbbbb", .{ .bytes = "another", .cursor = 0, .rejected = .invalid });
                    }
                    if (conversation) {
                        overview.opened = "cccccc".*;
                        const frontend = try gpa.create(SessionFrontend);
                        frontend.begin(rig.init, "/store", &overview.opened, "/requests", undefined, undefined, undefined, undefined, rig.screen, &cancellation, undefined);
                        frontend.app_hooks.drafts = &overview.session_drafts;
                        if (drafted) frontend.input.restore(.{ .bytes = "open α", .cursor = 2, .anchor = .{ .position = 11, .end = 13 } });
                        overview.app_session = .{ .session = overview.opened, .frontend = frontend, .files = null, .ended = .detached };
                        _ = try overview.event(.{ .conversation = overview.opened });
                    }
                    var ctx = rig.context();
                    defer ctx.cmds.deinit(gpa);
                    overview.leaveForUpgrade(&ctx, outcome);
                    try std.testing.expectEqual(session_upgrade.relaunch(outcome, guidance), ctx.quit);
                    const request = try overview.finishApp({});
                    try std.testing.expectEqual(session_upgrade.relaunch(outcome, guidance), request != null);
                    if (request) |value| {
                        defer value.deinit(gpa);
                        try std.testing.expectEqualStrings("/published/build/bin/rui", value.executable);
                        if (outcome == .incompatible) try std.testing.expect(std.mem.indexOf(u8, value.receipt, "This client cannot safely resume Host requests") != null);
                        try std.testing.expectEqual(conversation, value.open != null);
                        var parsed = try handoff.decode(gpa, value.handoff, "/store");
                        defer parsed.deinit();
                        try std.testing.expectEqual(conversation, parsed.value.open != null);
                        if (conversation) try std.testing.expectEqualStrings("cccccc", parsed.value.open.?);
                        try std.testing.expectEqualStrings("", parsed.value.overview.bytes);
                        try std.testing.expectEqual(@as(usize, 0), parsed.value.overview.cursor);
                        try std.testing.expectEqual(@as(usize, if (drafted) (if (conversation) 3 else 2) else 0), parsed.value.drafts.len);
                        for (parsed.value.drafts) |entry| {
                            if (std.mem.eql(u8, entry.id, "aaaaaa")) {
                                try std.testing.expectEqualStrings("inactive α", entry.snapshot.bytes);
                                try std.testing.expectEqual(@as(usize, 2), entry.snapshot.cursor);
                                try std.testing.expectEqual(SessionInput.Recalled{ .position = 7, .end = 9 }, entry.snapshot.anchor.?);
                            } else if (std.mem.eql(u8, entry.id, "bbbbbb")) {
                                try std.testing.expectEqualStrings("another", entry.snapshot.bytes);
                                try std.testing.expectEqual(.invalid, entry.snapshot.rejected.?);
                            } else {
                                try std.testing.expectEqualStrings("cccccc", entry.id);
                                try std.testing.expectEqualStrings("open α", entry.snapshot.bytes);
                                try std.testing.expectEqual(SessionInput.Recalled{ .position = 11, .end = 13 }, entry.snapshot.anchor.?);
                            }
                        }
                        try std.testing.expectEqualStrings(ending, parsed.value.line);
                    }
                }
            }
        }
    }
}

test "relaunch startup restores chat drafts and open conversation without upgrade notices" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = home_buffer[0..try tmp.dir.realPath(std.testing.io, &home_buffer)];
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = home, .directory = "/requests" }, fake_operations, &cancellation);
    defer rig.close();
    const overview_draft: SessionInput.Snapshot = .{ .bytes = "overview α", .cursor = 3, .rejected = .overflow };
    const chat: SessionInput.Snapshot = .{ .bytes = "chat β", .cursor = 2, .anchor = .{ .position = 7, .end = 9 }, .rejected = .invalid };
    const line = "Upgraded to 0.60.0 · Host restarted";
    const bytes = try handoff.encode(gpa, .{
        .v = 1,
        .store = "/store",
        .open = "bbbbbb",
        .overview = overview_draft,
        .drafts = &.{ .{ .id = "aaaaaa", .snapshot = chat }, .{ .id = "bbbbbb", .snapshot = .{ .bytes = "open draft", .cursor = 1 } } },
        .line = line,
    });
    defer gpa.free(bytes);
    const parsed = try handoff.decode(gpa, bytes, "/store");
    rig.overview.options.restoration = &parsed.value;
    try rig.overview.restoreRelaunch();
    parsed.deinit();
    try std.testing.expectEqualStrings("bbbbbb", &rig.overview.options.open.?);
    try std.testing.expect(view.footerNotice(&rig.overview.state) == null);
    var status: view.StatusBuffer = undefined;
    try std.testing.expect(view.statusLine(&rig.overview.state, rig.overview.caps, &status) == null);
    for ([_][]const u8{ "aaaaaa", "bbbbbb" }) |id| {
        const draft = rig.overview.session_drafts.take(gpa, id).?;
        defer draft.deinit(gpa);
        if (std.mem.eql(u8, id, "aaaaaa")) {
            try std.testing.expectEqualStrings(chat.bytes, draft.snapshot.bytes);
            try std.testing.expectEqual(chat.cursor, draft.snapshot.cursor);
            try std.testing.expectEqual(chat.anchor, draft.snapshot.anchor);
            try std.testing.expectEqual(chat.rejected, draft.snapshot.rejected);
        } else try std.testing.expectEqualStrings("open draft", draft.snapshot.bytes);
    }
    try rig.overview.restoreRelaunch();
    try std.testing.expect(rig.overview.session_drafts.first == null);
    try std.testing.expect(rig.overview.options.restoration == null);
}

test "draft images cross a relaunch in the handed-over store, and a paste sweeps images no draft holds" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = home_buffer[0..try tmp.dir.realPath(io, &home_buffer)];
    const png = @embedFile("codecs/fixtures/image-input/pixel.png");
    const jpeg = @embedFile("testing/fixtures/input-baseline.jpg");
    const image = try SessionInput.Image.validate(png);
    const other = try SessionInput.Image.validate(jpeg);
    var cancellation: client.Cancellation = .{};
    const options: Options = .{ .store = "/store", .workspace = "/work", .home = home, .directory = "/requests" };
    const parsed = parsed: {
        const old = try Rig.open(options, fake_operations, &cancellation);
        defer old.close();
        old.overview.openImageStore();
        try keepImage(old.overview, image, png);
        try old.overview.session_drafts.putDraft(gpa, "aaaaaa", .{ .bytes = "look", .cursor = 4 }, &.{image});
        old.overview.relaunch_build = try gpa.dupe(u8, "/build");
        const request = try old.overview.makeRelaunch(null);
        defer request.deinit(gpa);
        break :parsed try handoff.decode(gpa, request.handoff, "/store");
    };
    defer parsed.deinit();
    // The old TUI left its folder to the new one, which reads the image back from it.
    const new = try Rig.open(options, fake_operations, &cancellation);
    new.overview.options.restoration = &parsed.value;
    new.overview.openImageStore();
    try new.overview.restoreRelaunch();
    const store = new.overview.image_store.?;
    try std.testing.expectEqualStrings(parsed.value.image_store.?.owner, &store.owner);
    {
        const draft = new.overview.session_drafts.take(gpa, "aaaaaa").?;
        defer draft.deinit(gpa);
        try std.testing.expectEqual(image.digest(), draft.images.slice()[0].digest());
        // With the draft gone, the next paste deletes the image no draft holds.
        try keepImage(new.overview, other, jpeg);
    }
    const kept = try store.read(gpa, io, other.digest());
    gpa.free(kept);
    try std.testing.expectError(error.FileNotFound, store.read(gpa, io, image.digest()));
    new.close();
    // Leaving removes the folder.
    var drafts = try tmp.dir.openDir(io, draft_image_store.directory_name, .{ .iterate = true });
    defer drafts.close(io);
    var entries = drafts.iterate();
    try std.testing.expect(try entries.next(io) == null);
}

test "a sweep keeps the images of held history rows and deletes the rest" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = home_buffer[0..try tmp.dir.realPath(io, &home_buffer)];
    var cancellation: client.Cancellation = .{};
    const options: Options = .{ .store = "/store", .workspace = "/work", .home = home, .directory = "/requests" };
    const rig = try Rig.open(options, fake_operations, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    overview.openImageStore();
    const store = overview.image_store.?;
    const held: draft_image_store.Digest = @splat(1);
    const stray: draft_image_store.Digest = @splat(2);
    try store.put(io, held, "held");
    try store.put(io, stray, "stray");
    // A history row on screen holds the image; the frontend is otherwise idle.
    var frontend: SessionFrontend = undefined;
    frontend.screen = rig.screen;
    frontend.input.init();
    defer frontend.input.deinit();
    var pictured: feed_window.Entry = .{ .key = .{ .position = 20 }, .text = .{ .bytes = "a" } };
    pictured.images.add(.{ .digest = held, .media = .{ .format = .png, .width = 4, .height = 3 } });
    try rig.screen.feed.append(&.{pictured});
    overview.app_session = .{ .session = @splat(0), .frontend = &frontend, .files = null, .ended = .detached };
    defer overview.app_session = null;
    overview.sweepImages();
    try std.testing.expect(store.has(io, held));
    try std.testing.expect(!store.has(io, stray));
}

// A replaced menu rebinds the open picker by entry id, so a focused row that survives is still chosen by Enter.
// A release ends the borrow: the next input cancels it before the Enter reaches the Model row.
test "App settings Model borrow rebinds on every Overview menu replacement and ends on release" {
    for ([_]bool{ false, true }) |release| {
        const rig = try openOverview();
        defer rig.close();
        const overview = rig.overview;
        try std.testing.expect(try overview.event(.{ .models = .{ .menu = try model_picker.testMenu(&.{.{ .provider = provider_route.nameOf(.codex), .list = .{ .live = .{ .bytes = "future-chat\ngpt-5.5\n" } } }}) } }) == null);
        var ctx = rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        try overview.root.openSettings(&ctx);
        const page = &overview.root.settings_page;
        try page.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.enter } });
        try std.testing.expect(page.model_choice.state.active);
        try std.testing.expectEqual(view.models(&overview.state).menu.?, page.model_choice.menu);
        try std.testing.expect(try overview.event(.{ .models = .unanswered }) == null);
        try std.testing.expect(page.model_choice.state.active);
        if (release) {
            try std.testing.expect(try overview.event(.leave) == null);
        } else {
            try std.testing.expect(try overview.event(.{ .models = .{ .menu = try model_picker.testMenu(&.{.{ .provider = provider_route.nameOf(.codex), .list = .{ .live = .{ .bytes = "gpt-5.5\n" } } }}) } }) == null);
        }
        try page.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.enter } });
        try std.testing.expect(!page.hasChoice());
        // Released: no row is chosen, so nothing saves. Replaced: the retained focused row (gpt-5.5) is chosen and saves.
        try std.testing.expectEqual(if (release) AppSettings.SaveState.idle else AppSettings.SaveState.pending, overview.defaultsSave());
        try std.testing.expect(overview.root.input.layer.settingsOpen());
    }
}

test "bare CSI and SS3 arrows move between view tabs through the existing key table" {
    for ([_][]const u8{ "\x1b[C", "\x1bOC" }) |right| for ([_][]const u8{ "\x1b[D", "\x1bOD" }) |left| {
        const rig = try openOverview();
        defer rig.close();
        rig.overview.state.cursor.selected = .sessions;
        _ = try rig.press(right);
        try std.testing.expectEqual(view.Selection.archived, rig.overview.state.cursor.selected);
        _ = try rig.press(left);
        try std.testing.expectEqual(view.Selection.sessions, rig.overview.state.cursor.selected);
        _ = try rig.press("\x1b[1;5C");
        _ = try rig.press("\x1b[1;3C");
        try std.testing.expectEqual(view.Selection.sessions, rig.overview.state.cursor.selected);
    };
}

fn sui4ModelKeys() !void {
    for (std.enums.values(keymap.Key)) |key| for (key_encodings.get(key)) |bytes| {
        if (std.mem.eql(u8, bytes, "\x1b")) continue;
        errdefer std.debug.print("settings Model key={s} bytes={x}\n", .{ @tagName(key), bytes });
        const rig = try openOverview();
        defer rig.close();
        const overview = rig.overview;
        var ctx = rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        try overview.root.openSettings(&ctx);
        const page = &overview.root.settings_page;
        try page.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.enter } });
        try std.testing.expect(page.hasChoice());
        const selected = overview.state.cursor.selected;
        try app_events.send(&ctx, bytes, overview.root.widget(), page.widget());
        const action = view.keys.get(key);
        try std.testing.expectEqual(action == .exit, ctx.quit);
        try std.testing.expectEqual(selected, overview.state.cursor.selected);
        try std.testing.expect(overview.root.input.layer.settingsOpen());
        try std.testing.expectEqual(action != .exit and key != .escape, page.hasChoice());
    };
}

fn sui4ModelFilter() !void {
    for ([_]u16{ 140, 46 }) |width| for ([_][]const u8{ "codex", "openai" }) |provider| for ([_][]const u8{ "gpt-6-luna", "future-chat" }) |id| {
        errdefer std.debug.print("Model width={d} provider={s} id={s}\n", .{ width, provider, id });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const home = path[0..try tmp.dir.realPath(std.testing.io, &path)];
        try pin(home, provider, "gpt-5.5");
        _ = try preferences.update(home, .{ .reasoning_effort = .{ .set = .high }, .permission_mode = .{ .set = .ask } }, &.initFill(.configured));
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = home, .directory = "/requests", .provider = provider, .model = "gpt-5.5" }, fake_operations, &cancellation);
        defer rig.close();
        const overview = rig.overview;
        try std.testing.expect((try overview.event(.{ .clicked = .{ .target = .settings } })).? == .open_settings);
        const initial = modelsSnapshot(overview);
        try std.testing.expect(initial.menu == null);
        _ = modelsSnapshot(overview);
        try std.testing.expect((try overview.event(.{ .clicked = .{ .target = .settings } })).? == .open_settings);
        try std.testing.expectEqual(@as(usize, 1), overview.commands.queued().len);
        try std.testing.expect(try rig.settle() == null);
        try std.testing.expectEqual(@as(usize, 1), Seen.now.model_lists);
        _ = try overview.event(.{ .input = .{ .key = .{ .action = .first } } });
        try std.testing.expect(try overview.event(.{ .models = .{ .menu = try model_picker.testMenu(&.{
            .{ .provider = provider_route.nameOf(.codex), .list = .{ .live = .{ .bytes = "gpt-5.5\ngpt-6-luna\nfuture-chat\n" } } },
            .{ .provider = provider_route.nameOf(.openai), .list = .{ .live = .{ .bytes = "gpt-5.5\ngpt-6-luna\nfuture-chat\n" } } },
        }) } }) == null);
        try std.testing.expect(try rig.press("kept draft") == null);
        var ctx = rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        try overview.root.openSettings(&ctx);
        const page = &overview.root.settings_page;
        try page.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.enter } });
        try std.testing.expect(page.model_choice.state.active);
        try std.testing.expectEqual(view.models(&overview.state).menu.?, page.model_choice.menu);
        try app_events.send(&ctx, id, overview.root.widget(), page.widget());
        var filtered = try rig.shown(width, 24);
        defer filtered.deinit();
        try std.testing.expect(std.mem.indexOf(u8, try filtered.text(), id) != null);
        try app_events.send(&ctx, "\r", overview.root.widget(), page.widget());
        try std.testing.expect(!page.hasChoice());
        try std.testing.expectEqual(AppSettings.SaveState.pending, overview.defaultsSave());
        try std.testing.expect(try rig.settle() == null);
        try page.widget().handleEvent(&ctx, .tick);
        const saved = try preferences.load(home);
        try std.testing.expectEqualStrings(id, saved.model.slice());
        try std.testing.expectEqualStrings(provider, saved.provider.slice());
        try std.testing.expectEqual(@as(?model_capability.ReasoningEffort, .high), saved.reasoning_effort);
        try std.testing.expectEqual(@as(?protocol.PermissionMode, .ask), saved.permission_mode);
        try std.testing.expectEqualStrings(id, overview.state.default.?.model.slice());
        try app_events.send(&ctx, "\x1b", overview.root.widget(), page.widget());
        try std.testing.expect(!overview.root.input.layer.settingsOpen());
        try std.testing.expect(try rig.press("\r") == null);
        try std.testing.expect(try rig.settle() == null);
        try std.testing.expectEqualStrings(id, overview.app_session.?.frontend.?.draftCreation().?.route.model.slice());
        try std.testing.expect(overview.app_session.?.frontend.?.draftCreation().?.route.connection.eql(@import("connection.zig").Name.parse(provider).?));
    };
}

test "chat info archive status projects only the latest exact Session ledger request" {
    const rig = try openOverview();
    defer rig.close();
    const overview = rig.overview;
    overview.opened = "k7m2qx".*;
    try std.testing.expectEqual(@import("chat_info.zig").SaveState.idle, archiveState(overview));
    overview.state.requests[0] = .{ .kind = .archive, .session = overview.opened, .status = .done };
    overview.state.requests[1] = .{ .kind = .archive, .session = "b4n8wd".*, .status = .pending };
    overview.state.requests[2] = .{ .kind = .stop, .session = overview.opened, .status = .pending };
    overview.state.requests[3] = .{ .kind = .unarchive, .session = overview.opened, .status = .pending };
    overview.state.request_count = 4;
    try std.testing.expectEqual(@import("chat_info.zig").SaveState.saved, archiveState(overview));
    for ([_]@FieldType(view.Request, "status"){ .pending, .done, .failed, .unknown }) |status| {
        overview.state.requests[4] = .{ .kind = .archive, .session = overview.opened, .status = status };
        overview.state.request_count = 5;
        const expected: @import("chat_info.zig").SaveState = switch (status) {
            .pending => .pending,
            .done => .saved,
            .failed, .unknown => .failed,
        };
        try std.testing.expectEqual(expected, archiveState(overview));
    }
}

test "chat info Archive receives its worker answer after the ordinary ledger entry retires" {
    const Archive = struct {
        const Outcome = enum { completed, pending, failed, unknown };
        var outcome: Outcome = .completed;
        var dir: std.Io.Dir = undefined;
        var files: u8 = 0;
        fn scratch(init: std.process.Init) !std.Io.File {
            files += 1;
            return dir.createFile(init.io, &.{'a' + files}, .{ .read = true });
        }
        fn archive(_: *Self, _: client.Requests, _: client.SessionArchiveInput, reply: *Reply) !void {
            reply.* = switch (outcome) {
                .completed => .{ .outcome = .accepted },
                .pending => .{ .outcome = .accepted, .archive_pending = true },
                .failed => .refused("archive_refused"),
                .unknown => .unconfirmed("archive-handle"),
            };
        }
    };
    for (std.enums.values(Archive.Outcome)) |outcome| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const home = path[0..try tmp.dir.realPath(std.testing.io, &path)];
        Archive.dir = tmp.dir;
        Archive.files = 0;
        Archive.outcome = outcome;
        var ops = fake_operations;
        ops.open = openSession;
        ops.archive = Archive.archive;
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = home, .workspace = "/work", .home = home, .directory = home, .provider = "codex", .model = "gpt-5.5" }, ops, &cancellation);
        defer rig.close();
        const overview = rig.overview;
        overview.hooks.scratch = Archive.scratch;
        try std.testing.expect(try rig.next(.{ .open = .{ .reference = "k7m2qx".* } }) == null);
        defer {
            if (overview.app_session) |left| {
                left.frontend.?.stop();
                overview.disposeSession(left);
                overview.app_session = null;
            }
        }
        try std.testing.expect(try rig.settle() == null);
        const frontend = overview.app_session.?.frontend.?;
        frontend.reading.opening.on(.{ .landed = .opening });
        const backend = frontend.app_info.backend;
        _ = try backend.archive(backend.context);
        try std.testing.expectEqual(@import("chat_info.zig").SaveState.pending, frontend.infoProps(0).save);
        try std.testing.expect(try rig.settle() == null);
        const accepted = outcome == .completed or outcome == .pending;
        try std.testing.expectEqual(if (accepted) @import("chat_info.zig").SaveState.saved else .failed, frontend.infoProps(0).save);
        try std.testing.expectEqual(@as(usize, @intFromBool(outcome == .unknown)), overview.state.request_count);
    }
}

test "chat info Archive backend forwards exact core ledger admission through the real Overview lender" {
    const Files = struct {
        var dir: std.Io.Dir = undefined;
        var count: u8 = 0;
        fn scratch(init: std.process.Init) !std.Io.File {
            count += 1;
            return dir.createFile(init.io, &.{'a' + count}, .{ .read = true });
        }
    };
    const Held = enum { none, pending, unknown };
    for ([_]bool{ false, true }) |full| for (std.enums.values(Held)) |held| for ([_]view.ArchiveState{ .active, .archiving, .archived }) |archive| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const home = path[0..try tmp.dir.realPath(std.testing.io, &path)];
        Files.dir = tmp.dir;
        Files.count = 0;
        var ops = fake_operations;
        ops.open = openSession;
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = home, .workspace = "/work", .home = home, .directory = home, .provider = "codex", .model = "gpt-5.5" }, ops, &cancellation);
        defer rig.close();
        const overview = rig.overview;
        overview.hooks.scratch = Files.scratch;
        try std.testing.expect(try rig.next(.{ .open = .{ .reference = "k7m2qx".* } }) == null);
        defer {
            if (overview.app_session) |left| {
                left.frontend.?.stop();
                overview.disposeSession(left);
                overview.app_session = null;
            }
        }
        try std.testing.expect(try rig.settle() == null);
        const frontend = overview.app_session.?.frontend.?;
        frontend.reading.opening.on(.{ .landed = .opening });
        frontend.line.archive_state = archive;
        if (held != .none) {
            overview.state.requests[0] = .{ .kind = .archive, .session = overview.opened, .status = if (held == .pending) .pending else .unknown };
            overview.state.request_count = 1;
        }
        if (full) while (overview.state.request_count < view.max_requests) {
            overview.state.requests[overview.state.request_count] = .{ .kind = .stop, .session = "other0".*, .status = .unknown };
            overview.state.request_count += 1;
        };
        const before = overview.state.request_count;
        const retained = overview.state.requests;
        const backend = frontend.app_info.backend;
        if (full or held != .none or archive != .active) {
            try std.testing.expectEqual(view.IntentAdmission.refused, try backend.archive(backend.context));
            try std.testing.expectEqual(@import("chat_info.zig").SaveState.idle, frontend.infoProps(0).save);
            try std.testing.expectEqual(before, overview.state.request_count);
            try std.testing.expectEqualDeep(retained[0..before], overview.state.requests[0..before]);
            try std.testing.expectEqual(@as(usize, 0), Seen.now.archives);
            try std.testing.expectEqual(@as(usize, 0), overview.commands.queued().len);
        } else {
            try std.testing.expectEqual(view.IntentAdmission.admitted, try backend.archive(backend.context));
            try std.testing.expectEqual(@import("chat_info.zig").SaveState.pending, frontend.infoProps(0).save);
            try std.testing.expect(try rig.settle() == null);
            try std.testing.expectEqual(@as(usize, 1), Seen.now.archives);
            try std.testing.expectEqual(@import("chat_info.zig").SaveState.saved, frontend.infoProps(0).save);
        }
    };
}

fn sui4Hover() !void {
    const rig = try openListed();
    defer rig.close();
    var plain = try rig.shown(80, 24);
    defer plain.deinit();
    const row: u16 = for (0..24) |y| {
        if (std.mem.startsWith(u8, try plain.line(@intCast(y)), "╰──── Settings ")) break @intCast(y);
    } else return error.TestExpectedSettingsRow;
    const selection = rig.overview.state.cursor.selected;
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    try rig.overview.app_settings_line.widget().handleEvent(&ctx, .mouse_enter);
    try rig.overview.app_settings_line.widget().handleEvent(&ctx, .{ .mouse = .{ .col = 5, .row = 0, .button = .none, .type = .motion, .mods = .{} } });
    // Settings is the card's bottom edge: its own row 0, one column in from the screen.
    var hovered = try rig.shown(80, 24);
    defer hovered.deinit();
    try std.testing.expectEqual(@import("widget_style.zig").of(rig.overview.caps, .{ .background = .hover }).bg, hovered.screen.readCell(6, row).?.style.bg);
    try std.testing.expectEqual(@import("widget_style.zig").of(rig.overview.caps, .{ .background = .hover }).reverse, hovered.screen.readCell(6, row).?.style.reverse);
    try std.testing.expectEqual(selection, rig.overview.state.cursor.selected);
    for (ctx.cmds.items) |cmd| try std.testing.expect(cmd != .request_focus);
    try rig.overview.app_settings_line.widget().handleEvent(&ctx, .mouse_leave);
    var left = try rig.shown(80, 24);
    defer left.deinit();
    try std.testing.expectEqual(plain.screen.readCell(6, row).?.style, left.screen.readCell(6, row).?.style);
    try std.testing.expect(try rig.click(6, row, 80, 24) == null);
    try std.testing.expect(rig.overview.root.input.layer.settingsOpen());
}

test "Overview mouse Host start and retry hover preserve foreground selection and focus and click invokes the action" {
    for ([_]bool{ false, true }) |retry| for ([_]Caps.Depth{ .none, .direct }) |depth| {
        const ops = HostRecovery.operations();
        HostRecovery.availability = .stopped;
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
        defer rig.close();
        const overview = rig.overview;
        overview.caps.depth = depth;
        overview.queue(.{ .host = null });
        try std.testing.expect(try rig.settle() == null);
        if (retry) {
            HostRecovery.fail_start = true;
            try std.testing.expect(try rig.hostStart() == null);
            try std.testing.expect(try rig.settle() == null);
            HostRecovery.fail_start = false;
        }
        const starts = HostRecovery.starts;
        try std.testing.expectEqual(@as(?HostLaunch.Next, if (retry) .retry else .start), overview.hostNext());
        const host_widget = hostNotice(overview).?;
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const draw_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 60, .height = 1 }, .cell_size = .{} };
        const plain = try host_widget.draw(draw_ctx);
        const selected = overview.state.cursor.selected;
        var events = rig.context();
        defer events.cmds.deinit(std.testing.allocator);
        try host_widget.handleEvent(&events, .mouse_enter);
        // Inside the list card the line starts in the mark column; the cells before it are not its target.
        const inset: usize = if (overview.state.card) 3 else 0;
        try host_widget.handleEvent(&events, .{ .mouse = .{ .col = 5, .row = 0, .button = .none, .type = .motion, .mods = .{} } });
        const hovered = try host_widget.draw(draw_ctx);
        const hover = @import("widget_style.zig").of(overview.caps, .{ .background = .hover });
        for (hovered.buffer[inset..], plain.buffer[inset..]) |cell, before| {
            try std.testing.expectEqual(hover.bg, cell.style.bg);
            try std.testing.expectEqual(hover.ul_style, cell.style.ul_style);
            try std.testing.expectEqual(before.style.fg, cell.style.fg);
        }
        try std.testing.expect(overview.app_host_hover.pointing);
        try std.testing.expectEqual(selected, overview.state.cursor.selected);
        try std.testing.expectEqual(starts, HostRecovery.starts);
        for (events.cmds.items) |cmd| try std.testing.expect(cmd != .request_focus);
        try host_widget.handleEvent(&events, .mouse_leave);
        const left = try host_widget.draw(draw_ctx);
        try std.testing.expectEqual(plain.readCell(5, 0).style, left.readCell(5, 0).style);
        for ([_]vxfw.Size{ .{ .width = 0, .height = 1 }, .{ .width = 60, .height = 0 } }) |size| {
            _ = try host_widget.draw(draw_ctx.withConstraints(.{}, .{ .width = size.width, .height = size.height }));
            try std.testing.expectEqual(@as(usize, 0), overview.app_host_hover.targets.len);
            try host_widget.handleEvent(&events, .{ .mouse = .{ .col = 0, .row = 0, .button = .left, .type = .press, .mods = .{} } });
            try std.testing.expectEqual(starts, HostRecovery.starts);
        }
        var frame = try rig.shown(80, 24);
        defer frame.deinit();
        const row: u16 = for (0..24) |y| {
            if (std.mem.indexOf(u8, try frame.line(@intCast(y)), "Host stopped") != null) break @intCast(y);
        } else return error.TestExpectedHostLine;
        try std.testing.expect(try rig.click(6, row, 80, 24) == null);
        try std.testing.expect(try rig.settle() == null);
        try std.testing.expectEqual(starts + 1, HostRecovery.starts);
        try std.testing.expect(hostNotice(overview) == null);
        try std.testing.expectEqual(@as(usize, 0), overview.app_host_hover.targets.len);
    };
}

test "Overview Host line inside the card starts in the mark column or the left edge, never between" {
    const ops = HostRecovery.operations();
    HostRecovery.availability = .stopped;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    overview.queue(.{ .host = null });
    try std.testing.expect(try rig.settle() == null);
    const host_widget = hostNotice(overview).?;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const wide: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 200, .height = 1 }, .cell_size = .{} };
    overview.state.card = false;
    const plain = try host_widget.draw(wide);
    var words: u16 = 0;
    for (0..plain.size.width) |col| if (!std.mem.eql(u8, plain.readCell(@intCast(col), 0).char.grapheme, " ")) {
        words = @intCast(col + 1);
    };
    overview.state.card = true;
    // Room after the words of 0, 1, 2, 3 and more: the mark is in column 0 until three cells are free, then in column 3.
    for (0..6) |room| {
        const width: u16 = words + @as(u16, @intCast(room));
        const drawn = try host_widget.draw(wide.withConstraints(.{}, .{ .width = width, .height = 1 }));
        const mark: u16 = if (room >= 3) 3 else 0;
        for (0..mark) |col| try std.testing.expectEqualStrings(" ", drawn.readCell(@intCast(col), 0).char.grapheme);
        try std.testing.expectEqualStrings(plain.readCell(0, 0).char.grapheme, drawn.readCell(mark, 0).char.grapheme);
    }
}

test "Overview mouse Host line without a start or retry has no hover or click action" {
    const Case = enum { paused, stopping, upgrading, starting, incompatible, store_identity };
    for (std.enums.values(Case)) |case| {
        const ops = HostRecovery.operations();
        HostRecovery.availability = switch (case) {
            .paused => .paused,
            .stopping => .stopping,
            else => .stopped,
        };
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
        defer rig.close();
        const overview = rig.overview;
        overview.queue(.{ .host = null });
        try std.testing.expect(try rig.settle() == null);
        switch (case) {
            .upgrading => overview.state.upgrade.after = .blocked,
            .starting => overview.queue(.{ .start_host = .{} }),
            .incompatible => overview.host.launch = .{ .failed = .{ .kind = .incompatible, .err = error.IncompatibleHost } },
            .store_identity => overview.host.launch = .{ .failed = .{ .kind = .store_identity, .err = error.StoreIdentityMismatch } },
            else => {},
        }
        try std.testing.expectEqual(null, overview.hostNext());
        const host_widget = hostNotice(overview).?;
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const draw_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 60, .height = 1 }, .cell_size = .{} };
        const plain = try host_widget.draw(draw_ctx);
        var events = rig.context();
        defer events.cmds.deinit(std.testing.allocator);
        try host_widget.handleEvent(&events, .mouse_enter);
        try host_widget.handleEvent(&events, .{ .mouse = .{ .col = 2, .row = 0, .button = .none, .type = .motion, .mods = .{} } });
        const hovered = try host_widget.draw(draw_ctx);
        try std.testing.expectEqual(plain.readCell(2, 0).style, hovered.readCell(2, 0).style);
        try std.testing.expect(!overview.app_host_hover.pointing);
        try std.testing.expectEqual(@as(usize, 0), overview.app_host_hover.targets.len);
        try host_widget.handleEvent(&events, .mouse_leave);
        try host_widget.handleEvent(&events, .{ .mouse = .{ .col = 2, .row = 0, .button = .left, .type = .press, .mods = .{} } });
        try std.testing.expectEqual(@as(usize, 0), HostRecovery.starts);
        for (events.cmds.items) |cmd| try std.testing.expect(cmd != .request_focus);
    }
}

test "Overview pinned New Session hover survives unchanged frames without selecting or focusing" {
    for ([_]u16{ 46, 140 }) |width| {
        const rig = try openListed();
        defer rig.close();
        _ = try rig.press("\x1b[B");
        const selected = rig.overview.state.cursor.selected;
        try std.testing.expect(selected == .session);
        var plain = try rig.shown(width, 30);
        defer plain.deinit();
        var ctx = rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        const pinned = rig.overview.app_new_session.widget();
        const mark = try newChatMark(&plain, 30);
        const new_row = mark.row;
        // The tabs row sits inside the card, one column in from the screen.
        const motion: vxfw.Event = .{ .mouse = .{ .col = @intCast(mark.col - 1), .row = 0, .button = .none, .type = .motion, .mods = .{} } };
        try pinned.handleEvent(&ctx, .mouse_enter);
        try pinned.handleEvent(&ctx, motion);
        for (0..2) |_| {
            var hovered = try rig.shown(width, 30);
            defer hovered.deinit();
            const style = @import("widget_style.zig").of(rig.overview.caps, .{ .background = .hover });
            try std.testing.expectEqual(style.bg, hovered.screen.readCell(mark.col, new_row).?.style.bg);
            try std.testing.expectEqual(style.reverse, hovered.screen.readCell(mark.col, new_row).?.style.reverse);
            try std.testing.expect(rig.overview.app_new_session.row.inner.hover.pointing);
            try std.testing.expectEqual(selected, rig.overview.state.cursor.selected);
            for (ctx.cmds.items) |cmd| try std.testing.expect(cmd != .request_focus);
            ctx.cmds.clearRetainingCapacity();
            ctx.redraw = false;
            try pinned.handleEvent(&ctx, motion);
            try std.testing.expect(!ctx.redraw);
            try std.testing.expectEqual(@as(usize, 0), ctx.cmds.items.len);
        }
        try pinned.handleEvent(&ctx, .mouse_leave);
        var left = try rig.shown(width, 30);
        defer left.deinit();
        try std.testing.expectEqual(plain.screen.readCell(mark.col, new_row).?.style, left.screen.readCell(mark.col, new_row).?.style);
        try std.testing.expect(!rig.overview.app_new_session.row.inner.hover.pointing);
    }
}
test "App settings Sign-in Enter and click use the Overview owner and return to settings" {
    for ([_]u16{ 46, 140 }) |width| for ([_]bool{ false, true }) |click| for ([_]bool{ false, true }) |busy| {
        errdefer std.debug.print("settings sign-in width={d} click={} busy={}\n", .{ width, click, busy });
        const rig = try openOverview();
        defer rig.close();
        const overview = rig.overview;
        var ctx = rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        try overview.root.openSettings(&ctx);
        const page = &overview.root.settings_page;
        try std.testing.expect(page.backend.?.models != null);
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        _ = try overview.root.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 24 }, .cell_size = .{} });
        if (busy) try overview.saveDefaults(.{ .notifications = true });
        ctx.cmds.clearRetainingCapacity();
        if (click) {
            try page.widget().handleEvent(&ctx, .{ .mouse = .{ .col = 3, .row = @intCast(page.panel.body.top + @as(u16, @backingInt(AppSettings.Row.sign_in))), .button = .left, .type = .press, .mods = .{} } });
        } else {
            page.select(.sign_in);
            try app_events.send(&ctx, "\r", overview.root.widget(), page.widget());
        }
        try std.testing.expectEqual(!busy, overview.root.input.layer.signInOpen());
        try std.testing.expect(overview.root.input.layer.settingsOpen());
        try std.testing.expect(!page.hasChoice());
        if (busy) {
            try std.testing.expectEqualStrings(" · settings busy", page.failures.get(.sign_in).?);
            for (ctx.cmds.items) |command| try std.testing.expect(command != .request_focus);
            continue;
        }
        try std.testing.expect(overview.root.sign_in.?.eql(overview.sign_in.widget()));
        try std.testing.expect(ctx.cmds.items[ctx.cmds.items.len - 1].request_focus.eql(overview.sign_in.widget()));
        try std.testing.expect(!overview.signInIsFirstRun());
        try app_events.send(&ctx, "\x1b", overview.root.widget(), overview.sign_in.widget());
        try std.testing.expect(!overview.root.input.layer.signInOpen());
        try std.testing.expect(overview.root.input.layer.settingsOpen() and !ctx.quit);
        try std.testing.expect(ctx.cmds.items[ctx.cmds.items.len - 1].request_focus.eql(page.widget()));
    };
}

test "Sign-in completion applies the core default and restores only a visible focus target" {
    for ([_]bool{ false, true }) |session_open| for ([_]bool{ false, true }) |default_failed| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const home = path[0..try tmp.dir.realPath(std.testing.io, &path)];
        _ = try preferences.update(home, .{ .reasoning_effort = .{ .set = .low } }, &.initFill(.configured));
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = home, .directory = "/requests", .provider = "codex", .model = "gpt-6-luna" }, fake_operations, &cancellation);
        defer rig.close();
        const overview = rig.overview;
        const session: vxfw.Text = .{ .text = "Retained Session" };
        if (session_open) overview.root.session = session.widget();
        var ctx = rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        try overview.root.openSettings(&ctx);
        try overview.root.openSignIn(&ctx);
        ctx.cmds.clearRetainingCapacity();
        var activation: SignIn.Activation = .{ .binding = .{}, .store = .{} };
        try activation.binding.provider.set("openai");
        try activation.binding.model.set(@import("product_defaults.zig").recommended_model);
        try activation.store.set("/store");
        activation.default_failed = default_failed;
        try signedIn(overview, &ctx, activation);
        if (default_failed) {
            try std.testing.expectEqual(true, overview.state.notice != null);
            const text = overview.state.notice.?.text();
            try std.testing.expect(std.mem.indexOf(u8, text, "couldn't save default") != null);
            try std.testing.expect(std.mem.indexOfAny(u8, text, "\r\n\x1b") == null);
        }
        try std.testing.expectEqualStrings("openai", overview.state.default.?.provider.slice());
        try std.testing.expectEqualStrings(activation.binding.model.slice(), overview.state.default.?.model.slice());
        const next_creation = try preferences.load(overview.options.home);
        try std.testing.expectEqual(@as(?model_capability.ReasoningEffort, .low), next_creation.reasoning_effort);
        try std.testing.expect(overview.state.login_at != null);
        try std.testing.expect(!overview.root.input.layer.signInOpen() and !overview.root.input.layer.settingsOpen());
        const expected = if (session_open) session.widget() else (overview.root.session orelse overview.widget());
        try std.testing.expect(ctx.cmds.items[ctx.cmds.items.len - 1].request_focus.eql(expected));
        if (session_open) {
            for (ctx.cmds.items) |command| if (command == .request_focus) {
                try std.testing.expect(command.request_focus.eql(session.widget()));
            };
        }
    };
}

test "Sign-in admission waits for every pending default writer and Host upgrade" {
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "", .directory = "/requests", .provider = "codex", .model = "gpt-6-luna" }, fake_operations, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    const Busy = enum { defaults_pending, departed, upgrade_checking, upgrade_reobserving, upgrade_blocked };
    for (std.enums.values(Busy)) |busy| {
        switch (busy) {
            .defaults_pending => try overview.saveDefaults(.{ .notifications = true }),
            .departed => overview.state.left = true,
            .upgrade_checking => overview.state.upgrade = .{ .run = .checking },
            .upgrade_reobserving => overview.state.upgrade = .{ .after = .reobserving },
            .upgrade_blocked => overview.state.upgrade = .{ .after = .blocked },
        }
        try std.testing.expectError(error.DefaultsUnavailable, overview.openSignIn(&ctx));
        try std.testing.expect(!overview.root.input.layer.signInOpen());
        try std.testing.expectEqual(@as(usize, 0), ctx.cmds.items.len);
        if (overview.commands.nextSave()) |held| held.deinit(std.testing.allocator);
        overview.state.left = false;
        overview.state.upgrade = .{};
    }
    try overview.openSignIn(&ctx);
    try std.testing.expect(overview.root.input.layer.signInOpen());
}

test "Sign-in captures outside clicks above Settings and retains the current Session" {
    for ([_]bool{ false, true }) |retained| {
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "", .directory = "/requests", .provider = "codex", .model = "gpt-6-luna" }, fake_operations, &cancellation);
        defer rig.close();
        const overview = rig.overview;
        const session: vxfw.Text = .{ .text = "Retained Session" };
        if (retained) overview.root.session = session.widget();
        var ctx = rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        try overview.root.openSettings(&ctx);
        try overview.openSignIn(&ctx);
        const before = overview.root.session;
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const frame = try overview.root.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 140, .height = 40 }, .cell_size = .{} });
        for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| try app_events.mouse(&ctx, frame, .{ .col = 1, .row = 39, .button = .left, .type = kind, .mods = .{} });
        try std.testing.expect(overview.root.input.layer.signInOpen());
        try std.testing.expect(overview.root.input.layer.settingsOpen());
        try std.testing.expectEqual(before, overview.root.session);
        try closeSignIn(overview, &ctx);
        try std.testing.expect(!overview.root.input.layer.signInOpen());
        try std.testing.expect(overview.root.input.layer.settingsOpen());
    }
}

test "Sign-in Esc at the choice leaves unless the first-run screen has no default, and only that screen holds the overview's tick" {
    const Origin = enum { first_run, settings };
    const Nav = struct {
        var dir: std.Io.Dir = undefined;
        var files: u8 = 0;
        fn scratch(init: std.process.Init) !std.Io.File {
            files += 1;
            return dir.createFile(init.io, &.{'a' + files}, .{ .read = true });
        }
        fn focus(ctx: *vxfw.EventContext) ?vxfw.Widget {
            var i = ctx.cmds.items.len;
            while (i > 0) {
                i -= 1;
                if (ctx.cmds.items[i] == .request_focus) return ctx.cmds.items[i].request_focus;
            }
            return null;
        }
        fn titled(ctx: *vxfw.EventContext) bool {
            for (ctx.cmds.items) |command| if (command == .set_title) return true;
            return false;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    Nav.dir = tmp.dir;
    for (std.enums.values(Origin)) |from| for ([_]bool{ false, true }) |default| for ([_]bool{ false, true }) |retained| {
        errdefer std.debug.print("sign-in escape: from={s} default={} retained={}\n", .{ @tagName(from), default, retained });
        Nav.files = 0;
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests", .provider = if (default) "codex" else null, .model = if (default) "gpt-6-luna" else null, .sign_in = from == .first_run }, fake_operations, &cancellation);
        defer rig.close();
        const overview = rig.overview;
        try std.testing.expectEqual(default, overview.state.default != null);
        Seen.now.listed = 2;
        try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 }) == null);
        try std.testing.expect(try rig.settle() == null);
        defer {
            if (overview.app_session) |left| {
                if (left.frontend) |frontend| frontend.stop();
                overview.disposeSession(left);
                overview.app_session = null;
            }
            for (overview.retired.items) |retired_session| overview.disposeSession(retired_session.left);
            overview.retired.deinit(std.testing.allocator);
            overview.retired = .empty;
        }
        if (retained) {
            overview.hooks.scratch = Nav.scratch;
            overview.ops.open = openSession;
            try std.testing.expect(try rig.next(.{ .open = .{ .reference = "k7m2qx".* } }) == null);
            overview.app_session.?.frontend.?.reading.opening.on(.{ .landed = .opening });
        }
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        const page = &overview.sign_in;
        page.activate = null;
        page.ready = null;
        if (from == .settings) {
            try overview.root.openSettings(&ctx);
            try overview.openSignIn(&ctx);
        }
        try std.testing.expect(overview.root.input.layer.signInOpen());
        try std.testing.expect(page.state.page == .account);
        try std.testing.expectEqual(@import("sign_in.zig").Control.chatgpt, page.state.focus);
        const stays = from == .first_run and !default;
        ctx.cmds.clearRetainingCapacity();
        try appEvent(overview, &ctx, .tick);
        try std.testing.expectEqual(!stays, Nav.titled(&ctx));
        ctx.cmds.clearRetainingCapacity();
        try app_events.send(&ctx, "\x1b", overview.root.widget(), page.widget());
        try std.testing.expect(!ctx.quit);
        try std.testing.expectEqual(stays, overview.root.input.layer.signInOpen());
        try std.testing.expectEqual(from == .settings, overview.root.input.layer.settingsOpen());
        if (stays) {
            try std.testing.expect(Nav.focus(&ctx) == null);
            continue;
        }
        const back = if (from == .settings) overview.root.settings_page.widget() else overview.root.session orelse overview.widget();
        try std.testing.expect(Nav.focus(&ctx).?.eql(back));
        try std.testing.expectEqual(retained, overview.root.session != null);
    };
}

test "overview ignores printable ASCII Unicode unknown keys x r and bracketed paste at both widths" {
    for ([_]u16{ 46, 140 }) |width| {
        const rig = try openListed();
        defer rig.close();
        var before = try rig.shown(width, 24);
        defer before.deinit();
        const selected = rig.overview.state.cursor.selected;
        const count = rig.overview.state.order.items.len;
        const jobs = rig.overview.commands.queued().len;
        for ([_][]const u8{
            " !\"#$%&'()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\]^_`abcdefghijklmnopqrstuvwxyz{|}~",
            "α你好🙂",
            "x",
            "r",
            "\x1b[999~",
            "\x1b[57399u",
            "\x1b[200~hello\r\n/configure --model other\r\x18\x1b[A\x1b[201~",
        }) |bytes| {
            try std.testing.expect(try rig.press(bytes) == null);
            try std.testing.expectEqualDeep(selected, rig.overview.state.cursor.selected);
            try std.testing.expectEqual(count, rig.overview.state.order.items.len);
            try std.testing.expectEqual(jobs, rig.overview.commands.queued().len);
            try std.testing.expectEqual(@as(usize, 0), Seen.now.conversations);
            try std.testing.expectEqual(@as(usize, 0), Seen.now.stops);
            try std.testing.expectEqual(@as(usize, 0), Seen.now.archives);
        }
        var after = try rig.shown(width, 24);
        defer after.deinit();
        try std.testing.expectEqualStrings(try before.text(), try after.text());
        try std.testing.expect(after.cursor() == null);
        try std.testing.expect(std.mem.indexOf(u8, try after.text(), "What shall we work on?") == null);
    }
}

fn checkAcceptedEmptyCreation() !void {
    const Scratch = struct {
        var dir: std.Io.Dir = undefined;
        var files: u8 = 0;
        fn scratch(init: std.process.Init) !std.Io.File {
            files += 1;
            return dir.createFile(init.io, &.{'a' + files}, .{ .read = true });
        }
    };
    for ([_]u16{ 46, 140 }) |width| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const home = home_buffer[0..try tmp.dir.realPath(std.testing.io, &home_buffer)];
        try pin(home, "codex", "gpt-6-luna");
        _ = try preferences.update(home, .{ .permission_mode = .{ .set = .ask }, .reasoning_effort = .{ .set = .high } }, &.initFill(.configured));
        Scratch.dir = tmp.dir;
        Scratch.files = 0;
        var ops = fake_operations;
        ops.open = openSession;
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = home, .workspace = "/work", .home = home, .directory = home, .provider = "codex", .model = "gpt-6-luna" }, ops, &cancellation);
        defer rig.close();
        const overview = rig.overview;
        overview.hooks.scratch = Scratch.scratch;
        defer {
            if (overview.app_session) |left| {
                left.frontend.?.stop();
                overview.disposeSession(left);
                overview.app_session = null;
            }
            for (overview.retired.items) |retired| overview.disposeSession(retired.left);
            overview.retired.deinit(std.testing.allocator);
            overview.retired = .empty;
        }
        Seen.now.listed = listed_references.len;
        try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 }) == null);
        try std.testing.expect(try rig.settle() == null);
        _ = try rig.press("\x1b[F\x1b[A");
        try std.testing.expect(try rig.clickNewSession(width, 11) == null);
        try std.testing.expect(try rig.settle() == null);
        try std.testing.expect(overview.state.conversing == null);
        const frontend = overview.app_session.?.frontend.?;
        try std.testing.expect(overview.root.session.?.eql(frontend.widget()));
        try std.testing.expectEqualStrings("", frontend.input.composition().bytes);
        try std.testing.expect(frontend.submission.core.intent == null);
        try std.testing.expectEqualStrings("/work", frontend.draftCreation().?.workspace.slice());
        try std.testing.expectEqualStrings("codex", frontend.draftCreation().?.route.connection.slice());
        try std.testing.expectEqualStrings("gpt-6-luna", frontend.draftCreation().?.route.model.slice());
        try std.testing.expectEqual(@as(?protocol.PermissionMode, .ask), frontend.draftCreation().?.preferences.permission_mode);
        try std.testing.expectEqual(@as(?model_capability.ReasoningEffort, .high), frontend.draftCreation().?.preferences.reasoning_effort);
        try std.testing.expect(frontend.reader.thread == null);
        const focused = rig.last_focus orelse return error.ExpectedChatFocus;
        try std.testing.expect(focused.eql(frontend.app_input.composer.widget()));
        var shown = try rig.shown(width, 24);
        defer shown.deinit();
        const frame = try overview.root.widget().draw(.{ .arena = shown.arena.allocator(), .cell_arena = shown.arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 24 }, .cell_size = .{} });
        const window: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = width, .height = 24, .screen = &shown.screen };
        try frame.render(window, focused);
        try std.testing.expect(shown.cursor() != null);
    }
}

const key_encodings = std.enums.EnumArray(keymap.Key, []const []const u8).init(.{
    .escape = &.{ "\x1b", "\x1b[27u", "\x1b[27;3u", "\x1b[27;1;27~" },
    .ctrl_c = &.{ "\x03", "\x1b[99;5u", "\x1b[27;5;99~" },
    .ctrl_d = &.{ "\x04", "\x1b[100;5u", "\x1b[27;5;100~" },
    .ctrl_n = &.{ "\x0e", "\x1b[110;5u", "\x1b[27;5;110~" },
    .ctrl_o = &.{ "\x0f", "\x1b[111;5u", "\x1b[27;5;111~" },
    .ctrl_r = &.{ "\x12", "\x1b[114;5u", "\x1b[27;5;114~" },
    .ctrl_s = &.{ "\x13", "\x1b[115;5u", "\x1b[27;5;115~" },
    .ctrl_x = &.{ "\x18", "\x1b[120;5u", "\x1b[27;5;120~" },
    .alt_up = &.{ "\x1b[1;3A", "\x1b[1;3:1A" },
    .alt_down = &.{ "\x1b[1;3B", "\x1b[1;3:1B" },
    .up = &.{ "\x1b[A", "\x1bOA", "\x1b[1;1A" },
    .down = &.{ "\x1b[B", "\x1bOB", "\x1b[1;1B" },
    .left = &.{ "\x1b[D", "\x1bOD", "\x1b[1;1D" },
    .right = &.{ "\x1b[C", "\x1bOC", "\x1b[1;1C" },
    .tab = &.{ "\t", "\x1b[9u" },
    .shift_tab = &.{ "\x1b[Z", "\x1b[9;2u" },
    .shift_up = &.{ "\x1b[1;2A", "\x1b[1;2:1A" },
    .shift_down = &.{ "\x1b[1;2B", "\x1b[1;2:1B" },
    .alt_left = &.{ "\x1b[1;3D", "\x1b[1;3:1D" },
    .alt_right = &.{ "\x1b[1;3C", "\x1b[1;3:1C" },
    .page_up = &.{ "\x1b[5~", "\x1b[5;1~", "\x1b[5;2~" },
    .page_down = &.{ "\x1b[6~", "\x1b[6;1~", "\x1b[6;2~" },
    .home = &.{ "\x1b[H", "\x1bOH", "\x1b[1~", "\x1b[7~", "\x1b[1;1H" },
    .end = &.{ "\x1b[F", "\x1bOF", "\x1b[4~", "\x1b[8~", "\x1b[1;1F" },
    .ctrl_end = &.{ "\x1b[1;5F", "\x1b[4;5~" },
});
fn checkCreationSnapshotAtActivation() !void {
    for ([_]u16{ 46, 140 }) |width| for ([_]bool{ false, true }) |click| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const home = home_buffer[0..try tmp.dir.realPath(std.testing.io, &home_buffer)];
        try pin(home, "codex", "gpt-6-luna");
        _ = try preferences.update(home, .{ .reasoning_effort = .{ .set = .low }, .permission_mode = .{ .set = .ask } }, &.initFill(.configured));
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = home, .directory = "/requests", .provider = "codex", .model = "gpt-6-luna" }, fake_operations, &cancellation);
        defer rig.close();
        _ = try preferences.update(home, .{ .reasoning_effort = .{ .set = .high }, .permission_mode = .{ .set = .bypass } }, &.initFill(.configured));
        if (click) try std.testing.expect(try rig.clickNewSession(width, 24) == null) else try std.testing.expect(try rig.press("\r") == null);
        _ = try preferences.update(home, .{ .reasoning_effort = .{ .set = .xhigh }, .permission_mode = .{ .set = .ask } }, &.initFill(.configured));
        try std.testing.expect(try rig.press("\r") == null);
        if (width >= Root.split_at) try std.testing.expect(try rig.clickNewSession(width, 24) == null);
        try std.testing.expect(try rig.settle() == null);
        const frontend = rig.overview.app_session.?.frontend.?;
        try std.testing.expectEqualStrings("gpt-6-luna", frontend.draftCreation().?.route.model.slice());
        try std.testing.expectEqual(@as(?model_capability.ReasoningEffort, .high), frontend.draftCreation().?.preferences.reasoning_effort);
        try std.testing.expectEqual(@as(?protocol.PermissionMode, .bypass), frontend.draftCreation().?.preferences.permission_mode);
        try std.testing.expect(rig.overview.app_session.?.frontend.?.isDraft());
        const after = try preferences.load(home);
        try std.testing.expectEqual(@as(?model_capability.ReasoningEffort, .xhigh), after.reasoning_effort);
        try std.testing.expectEqual(@as(?protocol.PermissionMode, .ask), after.permission_mode);
    };
}

test "new and clear retire the old chat through the lender and open a prospective composer" {
    const Files = struct {
        var dir: std.Io.Dir = undefined;
        var count: u8 = 0;
        fn scratch(init: std.process.Init) !std.Io.File {
            count += 1;
            return dir.createFile(init.io, &.{'a' + count}, .{ .read = true });
        }
    };
    for ([_][]const u8{ "/new\r", "/clear\r" }) |keys| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const home = path[0..try tmp.dir.realPath(std.testing.io, &path)];
        Files.dir = tmp.dir;
        Files.count = 0;
        var ops = fake_operations;
        ops.open = openSession;
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = home, .workspace = "/work", .home = home, .directory = home, .provider = "codex", .model = "gpt-5.5" }, ops, &cancellation);
        defer rig.close();
        const overview = rig.overview;
        overview.hooks.scratch = Files.scratch;
        try std.testing.expect(try rig.next(.{ .open = .{ .reference = "k7m2qx".* } }) == null);
        defer {
            if (overview.app_session) |left| {
                left.frontend.?.stop();
                overview.disposeSession(left);
                overview.app_session = null;
            }
            for (overview.retired.items) |retired| overview.disposeSession(retired.left);
            overview.retired.deinit(std.testing.allocator);
            overview.retired = .empty;
        }
        try std.testing.expect(try rig.settle() == null);
        const frontend = overview.app_session.?.frontend.?;
        frontend.reading.opening.on(.{ .landed = .opening });
        frontend.pace.update(.hold);
        var ctx = rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        try app_events.send(&ctx, keys, overview.root.widget(), frontend.widget());
        try std.testing.expect(!ctx.quit);
        try std.testing.expect(try rig.settle() == null);
        try std.testing.expect(overview.app_session.?.frontend.?.isDraft());
        try std.testing.expectEqual(@as(usize, 0), overview.state.request_count);
        try std.testing.expect(overview.app_session.?.frontend.?.submission.core.intent == null);
    }
}

test "Ctrl-N starts a new chat from the list and from an open chat, as the New button does" {
    {
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests", .provider = "codex", .model = "gpt-5.5" }, fake_operations, &cancellation);
        defer rig.close();
        try std.testing.expect(try rig.overview.event(.{ .tick = test_now_s * 1000 }) == null);
        try std.testing.expect(try rig.settle() == null);
        try std.testing.expect(try rig.press("\x0e") == null);
        try std.testing.expectEqual(view.Selection.new_session, rig.overview.state.cursor.selected);
        try std.testing.expect(rig.overview.app_session.?.frontend.?.isDraft());
        try std.testing.expect(try rig.settle() == null);
        try std.testing.expect(rig.overview.app_session.?.frontend.?.isDraft());
        try std.testing.expectEqual(@as(usize, 0), rig.overview.state.request_count);
    }
    const Files = struct {
        var dir: std.Io.Dir = undefined;
        var count: u8 = 0;
        fn scratch(init: std.process.Init) !std.Io.File {
            count += 1;
            return dir.createFile(init.io, &.{'a' + count}, .{ .read = true });
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = path[0..try tmp.dir.realPath(std.testing.io, &path)];
    Files.dir = tmp.dir;
    Files.count = 0;
    var ops = fake_operations;
    ops.open = openSession;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = home, .workspace = "/work", .home = home, .directory = home, .provider = "codex", .model = "gpt-5.5" }, ops, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    overview.hooks.scratch = Files.scratch;
    try std.testing.expect(try rig.next(.{ .open = .{ .reference = "k7m2qx".* } }) == null);
    defer {
        if (overview.app_session) |left| {
            left.frontend.?.stop();
            overview.disposeSession(left);
            overview.app_session = null;
        }
        for (overview.retired.items) |retired| overview.disposeSession(retired.left);
        overview.retired.deinit(std.testing.allocator);
        overview.retired = .empty;
    }
    try std.testing.expect(try rig.settle() == null);
    const frontend = overview.app_session.?.frontend.?;
    frontend.reading.opening.on(.{ .landed = .opening });
    frontend.pace.update(.hold);
    try std.testing.expect(!frontend.isDraft());
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    try app_events.send(&ctx, "\x0e", overview.root.widget(), frontend.widget());
    try std.testing.expect(!ctx.quit);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expect(overview.app_session.?.frontend.?.isDraft());
    try std.testing.expectEqual(@as(usize, 0), overview.state.request_count);
    try std.testing.expect(overview.app_session.?.frontend.?.submission.facts().view == null);
}

const EmptySessionOwner = struct {
    rig: *Rig = undefined,
    tmp: std.testing.TmpDir,
    path: [std.Io.Dir.max_path_bytes]u8 = undefined,
    path_len: usize = 0,
    cancellation: client.Cancellation = .{},

    const references = [_]view.Reference{ "e2m4pt".*, "f3n5qw".* };
    const message = "Name the empty chat";
    var rows: [references.len]protocol.SessionRow = undefined;
    var efforts: [references.len]?model_capability.ReasoningEffort = @splat(.high);
    var count: usize = 0;
    var generation: u64 = 0;
    var configurations: usize = 0;
    var scratch_dir: std.Io.Dir = undefined;
    var scratch_count: usize = 0;

    fn create() !*EmptySessionOwner {
        const fixture = try std.testing.allocator.create(EmptySessionOwner);
        errdefer std.testing.allocator.destroy(fixture);
        const tmp = std.testing.tmpDir(.{ .iterate = true });
        fixture.* = .{ .tmp = tmp };
        errdefer fixture.tmp.cleanup();
        try fixture.tmp.dir.setPermissions(std.testing.io, .fromMode(0o700));
        fixture.path_len = try fixture.tmp.dir.realPath(std.testing.io, &fixture.path);
        try pin(fixture.home(), "codex", "gpt-6-luna");
        count = 0;
        efforts = @splat(.high);
        generation = 0;
        configurations = 0;
        scratch_count = 0;
        scratch_dir = fixture.tmp.dir;
        try fixture.mount(null);
        errdefer fixture.closeRig();
        _ = try fixture.rig.overview.event(.{ .tick = test_now_s * 1000 });
        try std.testing.expect(try fixture.rig.settle() == null);
        return fixture;
    }

    fn home(self: *EmptySessionOwner) []const u8 {
        return self.path[0..self.path_len];
    }

    fn mount(self: *EmptySessionOwner, restoration: ?*const handoff.Payload) !void {
        var ops = fake_operations;
        ops.list = list;
        ops.first_line = firstMessageLine;
        ops.open = openSession;
        self.rig = try Rig.open(.{ .store = self.home(), .workspace = "/work", .home = self.home(), .directory = self.home(), .provider = "codex", .model = "gpt-6-luna", .restoration = restoration }, ops, &self.cancellation);
        self.rig.overview.hooks.scratch = scratch;
        self.rig.overview.hooks.configure = configure;
        try self.rig.overview.restoreRelaunch();
    }

    fn closeRig(self: *EmptySessionOwner) void {
        const overview = self.rig.overview;
        if (overview.app_session) |left| {
            left.frontend.?.stop();
            _ = left.frontend.?.settleDeparture(.detached, {});
            overview.disposeSession(left);
            overview.app_session = null;
        }
        for (overview.retired.items) |retired| overview.disposeSession(retired.left);
        overview.retired.deinit(std.testing.allocator);
        overview.retired = .empty;
        self.rig.close();
    }

    fn destroy(self: *EmptySessionOwner) void {
        self.closeRig();
        self.tmp.cleanup();
        std.testing.allocator.destroy(self);
    }

    fn scratch(init: std.process.Init) !std.Io.File {
        scratch_count += 1;
        var buffer: [32]u8 = undefined;
        return scratch_dir.createFile(init.io, try std.fmt.bufPrint(&buffer, "chat-scratch-{d}", .{scratch_count}), .{ .read = true });
    }

    fn seedHistoricalEmpty() !view.Reference {
        try std.testing.expect(count < rows.len);
        const row = &rows[count];
        row.* = .{ .created_at = test_now_s, .revision = 1, .work = .{ .state = .{ .idle = .{ .since = test_now_s } } } };
        const reference = references[count];
        try row.reference.set(&reference);
        try row.workspace.set("/work");
        try row.model.set("gpt-6-luna");
        count += 1;
        return reference;
    }

    fn list(_: *Self, _: client.Requests, _: protocol_reply.SessionListCursor, _: protocol.SessionArchiveFilter, page: *protocol_reply.SessionListPage) !?protocol_reply.ReadFailure {
        generation += 1;
        page.* = .{ .count = count, .delta = .full, .since = .{ .instance = @splat(1), .generation = generation } };
        for (rows[0..count], page.rows[0..count]) |row, *listed| {
            listed.* = row;
            listed.read_version = page.since;
        }
        return null;
    }

    fn firstMessageLine(_: *Self, _: client.Requests, reference: []const u8, position: u64, value: content_value.Value, buffer: []u8) !protocol_reply.ActivityPrefixReply {
        const row = canonical(reference);
        try std.testing.expectEqual(row.first_message.?.position, position);
        try std.testing.expectEqualDeep(row.first_message.?.content.value, value);
        @memcpy(buffer[0..message.len], message);
        return .{ .line = buffer[0..message.len] };
    }

    fn canonical(reference: []const u8) *protocol.SessionRow {
        for (rows[0..count]) |*row| if (row.reference.eql(reference)) return row;
        unreachable;
    }

    fn configure(_: std.process.Init, _: client.ReadContext, _: []const u8, reference: []const u8, attempt: session_reads.ConfigureAttempt) !configure_outcome.Completion {
        const edit = attempt.edit;
        const row = canonical(reference);
        switch (edit) {
            .model => |model| try row.model.set(model),
            .effort => |effort| for (rows[0..count], 0..) |*candidate, at| {
                if (candidate == row) {
                    efforts[at] = effort;
                    break;
                }
            },
            else => return error.TestUnexpectedResult,
        }
        row.revision += 1;
        configurations += 1;
        return .{ .outcome = .{ .accepted = null } };
    }

    fn frontend(self: *EmptySessionOwner) *SessionFrontend {
        return self.rig.overview.app_session.?.frontend.?;
    }

    fn tick(self: *EmptySessionOwner) !void {
        var ctx = self.rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        try self.frontend().widget().handleEvent(&ctx, .tick);
    }

    fn completed(task: *ClientTask) bool {
        return task.completed();
    }

    fn wait(task: *ClientTask) !void {
        try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), task, completed);
    }

    fn answer(_: *anyopaque, _: *ClientTask) !void {}

    fn joinRead(self: *EmptySessionOwner) !void {
        try wait(&self.frontend().reader);
        const overview = self.rig.overview;
        const observation = overview.host.observation;
        overview.host.observation = .unavailable;
        defer overview.host.observation = observation;
        try self.tick();
        try std.testing.expect(self.frontend().reader.thread == null);
        self.frontend().pace.update(.hold);
    }

    fn readCurrent(self: *EmptySessionOwner) !void {
        const chat = self.frontend();
        const row = canonical(chat.session);
        try std.testing.expect(chat.reader.thread == null);
        const session = chat.panel.status.taking().page;
        @import("status_page.zig").sample(session);
        session.revision = row.revision;
        try session.session.set(row.reference.slice());
        try session.label.set("");
        try session.workspace.set(row.workspace.slice());
        try session.model.set(row.model.slice());
        var effort: ?model_capability.ReasoningEffort = null;
        for (rows[0..count], 0..) |*candidate, at| if (candidate == row) {
            effort = efforts[at];
        };
        session.effort = effort;
        session.instructions = false;
        session.archive_state = row.archive_state;
        const FeedPolicy = @import("feed_reads.zig").Policy(@import("feed_window.zig").Key);
        chat.job = .{
            .env = .{ .status_taken = session },
            .request = .{
                .phase = .activity,
                .feed_page = FeedPolicy.request(.scan, .{ .opening = false, .now_ns = 0, .scan_due_ns = std.math.maxInt(i96), .at_end = true }),
                .open_status = true,
            },
            .result = .{
                .status = true,
                .work = .{ .read_version = .{ .instance = @splat(1), .generation = generation }, .work = row.work.core() },
                .line = .{ .read = .{ .revision = row.revision, .end = row.end }, .model = row.model, .provider = view.pn(.codex), .folder = row.workspace, .effort = effort },
                .hint = .absent,
                .cursor = .{ .position = row.end },
                .at_start = true,
                .at_end = true,
            },
        };
        chat.job.request.phase = .activity;
        chat.job.request.feed_read = .scan;
        chat.reading.opening.on(.{ .landed = .opening });
        chat.screen.feed.at_start = true;
        chat.screen.feed.at_end = true;
        try chat.reader.start(std.testing.io, &chat.job, answer);
        try self.joinRead();
        chat.app_info.refresh();
    }

    fn refresh(self: *EmptySessionOwner) !void {
        // A freshly mounted Overview wants the roster from its first frame.
        const overview = self.rig.overview;
        if (overview.state.link.link == .idle) _ = try overview.event(.{ .tick = overview.state.now_ms });
        try walkSoon(overview);
        try std.testing.expect(try self.rig.settle() == null);
    }

    fn resumeHistoricalEmpty(self: *EmptySessionOwner) !view.Reference {
        const reference = try seedHistoricalEmpty();
        const next = try self.rig.overview.event(.{ .open = reference });
        try std.testing.expect(try self.rig.next(next) == null);
        try std.testing.expect(try self.rig.settle() == null);
        try std.testing.expect(canonical(&reference).first_message == null);
        try self.readCurrent();
        try self.refresh();
        try std.testing.expect(self.rig.overview.root.session.?.eql(self.frontend().widget()));
        try std.testing.expectEqualStrings("", self.frontend().input.composition().bytes);
        try std.testing.expect(self.frontend().submission.core.intent == null);
        try self.expectSelectedName(reference, "New chat");
        return reference;
    }

    fn chooseModel(self: *EmptySessionOwner) !void {
        try self.chooseModelFrom("\t\r");
    }

    fn chooseModelFrom(self: *EmptySessionOwner, gesture: []const u8) !void {
        try std.testing.expect(try self.rig.press(gesture) == null);
        try std.testing.expect(self.frontend().app_info.model_choice.state.active);
        try std.testing.expect(try self.rig.press("gpt-5.5") == null);
        const choice = &self.frontend().app_info.model_choice;
        try std.testing.expectEqualStrings("gpt-5.5", choice.editor.text());
        var shown = try self.rig.shown(140, 40);
        defer shown.deinit();
        try std.testing.expect(std.mem.indexOf(u8, try shown.text(), "gpt-5.5") != null);
        try std.testing.expect(try self.rig.press("\r") == null);
        try std.testing.expect(self.frontend().pending.edit() != null);
        try std.testing.expectEqualStrings("gpt-5.5", self.frontend().pending.edit().?.model);
        self.frontend().pace.update(.hold);
        try self.tick();
        try self.joinRead();
        try std.testing.expectEqualStrings("gpt-5.5", canonical(self.frontend().session).model.slice());
        try self.readCurrent();
        try std.testing.expectEqualStrings("gpt-5.5", self.frontend().line.model.slice());
        try self.expectSelectedName(self.rig.overview.app_session.?.session, "New chat");
    }

    fn chooseEffort(self: *EmptySessionOwner) !void {
        try std.testing.expect(try self.rig.press("\t\t\r") == null);
        try std.testing.expect(self.frontend().app_info.standaloneField() == .effort);
        try std.testing.expect(self.frontend().app_info.panel.cursor.choice != null);
        try std.testing.expect(try self.rig.press("\x1b[A\r") == null);
        try std.testing.expectEqual(@import("chat_info.zig").Edit{ .effort = .medium }, self.frontend().pending.edit().?);
        self.frontend().pace.update(.hold);
        try self.tick();
        try self.joinRead();
        try self.readCurrent();
        try std.testing.expectEqual(@as(?model_capability.ReasoningEffort, .medium), self.frontend().line.effort);
        try self.expectSelectedName(self.rig.overview.app_session.?.session, "New chat");
    }

    fn expectSelectedName(self: *EmptySessionOwner, reference: view.Reference, name: []const u8) !void {
        const overview = self.rig.overview;
        try self.expectVisible(&.{reference});
        try std.testing.expectEqual(reference, overview.state.conversing.?);
        try std.testing.expectEqual(@as(?usize, 0), view.Lines.named(&overview.state));
        for ([_]u16{ 46, 140 }) |width| {
            var shown = try self.rig.shown(width, 24);
            defer shown.deinit();
            const columns: u16 = if (width >= Root.split_at) Root.list_width else width;
            if (width < Root.split_at) {
                const frame = try overview.listWidget().draw(.{ .arena = shown.arena.allocator(), .cell_arena = shown.arena.allocator(), .min = .{}, .max = .{ .width = columns, .height = 24 }, .cell_size = .{} });
                const window: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = columns, .height = 24, .screen = &shown.screen };
                try frame.render(window, overview.widget());
            }
            var text: std.Io.Writer.Allocating = .init(shown.arena.allocator());
            for (0..24) |row| {
                for (0..columns) |col| try text.writer.writeAll(shown.screen.readCell(@intCast(col), @intCast(row)).?.char.grapheme);
                try text.writer.writeByte('\n');
            }
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text.written(), name));
            try std.testing.expect(std.mem.indexOf(u8, text.written(), &reference) == null);
            try std.testing.expectEqual(@as(?u32, 0), overview.app_sessions.props.selected);
            var named = false;
            for ((try view.Lines.at(shown.arena.allocator(), &overview.state, 0, columns, overview.caps, 0)).?.segments) |segment| {
                if (std.mem.indexOf(u8, segment.text, name) == null) continue;
                named = true;
                try std.testing.expect(!segment.style.bold);
            }
            try std.testing.expect(named);
        }
    }

    fn leave(self: *EmptySessionOwner) !void {
        var narrow = try self.rig.shown(46, 24);
        defer narrow.deinit();
        try std.testing.expect(try self.rig.press("\x1b") == null);
        try std.testing.expect(self.rig.overview.app_session == null);
        try std.testing.expect(self.rig.overview.root.session == null);
        try std.testing.expect(self.rig.overview.state.conversing == null);
    }

    fn expectVisible(self: *EmptySessionOwner, expected: []const view.Reference) !void {
        const state = &self.rig.overview.state;
        try std.testing.expectEqual(expected.len, state.order.items.len);
        for (expected) |reference| {
            var found: usize = 0;
            for (state.order.items) |at| if (std.mem.eql(u8, &reference, &state.rows.items[at].reference)) {
                found += 1;
            };
            try std.testing.expectEqual(@as(usize, 1), found);
        }
    }
};

test "accepted chat preference failures reach the terminal on completion and departure" {
    const wire = @import("testing/fake_host.zig");
    const replies = @import("command_reply.zig");
    const Case = struct {
        kind: enum { first_message, configure },
        departing: bool,
        read_failure: bool,

        pub fn answer(_: *@This(), fd: std.posix.fd_t) !void {
            var request_buffer: [8192]u8 = undefined;
            const request = try wire.readRequest(fd, &request_buffer) orelse return;
            if (!request.is("/v1/message")) return error.UnexpectedRequest;
            const message = EmptySessionOwner.message;
            const config: replies.CreationConfiguration = .{
                .connection = view.pn(.codex),
                .model = try .from("gpt-6-luna"),
                .workspace = try .from("/work"),
                .tools = .{},
                .loaded_tools = .{},
                .reasoning_effort = .low,
                .permission_mode = .ask,
                .compaction_trigger = null,
            };
            var body: protocol.ResponseBuffer = .{};
            try body.render(@import("host_reply.zig").renderMessageReply, .{ "", replies.MessageReply{ .accepted = .{
                .replayed = false,
                .admission_id = 37,
                .content = .{ .text = .{ .length = message.len, .digest = protocol.contentDigest(message) } },
                .session = try .from("k7m2qx"),
                .configuration = &config,
            } } });
            wire.respond(fd, "200 OK", "application/json", "", body.slice());
        }

        fn configured(init: std.process.Init, read: client.ReadContext, store: []const u8, reference: []const u8, attempt: session_reads.ConfigureAttempt) !configure_outcome.Completion {
            _ = try EmptySessionOwner.configure(init, read, store, reference, attempt);
            return .{ .outcome = .{ .accepted = .{ .store = try .from(store), .choice = .{
                .connection = view.pn(.codex),
                .model = try .from(attempt.edit.model),
                .effort = .low,
            } } } };
        }

        pub fn run(case: *@This(), _: *@This(), _: std.Io.Dir, store: []const u8) !void {
            const fixture = try EmptySessionOwner.create();
            defer fixture.destroy();
            const rig = fixture.rig;
            const overview = rig.overview;
            overview.options.store = store;
            try overview.state.host.?.served.insert(view.pn(.codex));
            overview.hooks.configure = configured;
            switch (case.kind) {
                .first_message => try std.testing.expect(try rig.press("\r") == null),
                .configure => {
                    _ = try fixture.resumeHistoricalEmpty();
                    try std.testing.expect(try rig.press("\t\r") == null);
                    try std.testing.expect(try rig.press("gpt-5.5") == null);
                },
            }
            const frontend = fixture.frontend();
            const fault = if (case.read_failure) ".config/rui/preferences" else ".config/rui/.preferences.lock";
            const file = try fixture.tmp.dir.openFile(std.testing.io, fault, .{});
            defer file.close(std.testing.io);
            try std.testing.expectEqual(@as(c_int, 0), std.c.fchmod(file.handle, 0o644));
            defer std.debug.assert(std.c.fchmod(file.handle, 0o600) == 0);
            switch (case.kind) {
                .first_message => {
                    try std.testing.expect(try rig.press(EmptySessionOwner.message ++ "\r") == null);
                    try std.testing.expect(frontend.submission.task.thread != null);
                    try EmptySessionOwner.wait(&frontend.submission.task);
                },
                .configure => {
                    try std.testing.expect(try rig.press("\r") == null);
                    frontend.pace.update(.hold);
                    try fixture.tick();
                    try EmptySessionOwner.wait(&frontend.reader);
                },
            }
            const expected = if (case.read_failure) "read New chat preferences" else "remember them for New chat";
            if (case.departing) {
                _ = try overview.event(.leave);
                const result = frontend.settleDeparture(.detached, {});
                try std.testing.expectEqual(SessionFrontend.Outcome.detached, try result.end);
                try std.testing.expect(!frontend.isDraft());
                var bytes: [1024]u8 = undefined;
                var departure = std.Io.Writer.fixed(&bytes);
                overview.departureText(&departure);
                try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, departure.buffered(), expected));
            } else {
                switch (case.kind) {
                    .first_message => try fixture.tick(),
                    .configure => {
                        try fixture.joinRead();
                        try std.testing.expect(std.mem.indexOf(u8, view.footerNotice(&overview.state).?.words, expected) != null);
                        try fixture.readCurrent();
                    },
                }
                var shown = try rig.shown(140, 40);
                defer shown.deinit();
                const frame = try shown.text();
                errdefer std.debug.print("{s}\n", .{frame});
                try std.testing.expect(std.mem.indexOf(u8, frame, expected) != null);
            }
            try std.testing.expect(!frontend.isDraft());
        }
    };
    for (std.enums.values(@FieldType(Case, "kind"))) |kind| for ([_]bool{ true, false }) |departing| for ([_]bool{ false, true }) |read_failure| {
        errdefer std.debug.print("confirmation {t}, departing={}, read_failure={}\n", .{ kind, departing, read_failure });
        var case: Case = .{ .kind = kind, .departing = departing, .read_failure = read_failure };
        try wire.withHost(&case, &case);
    };
}

test "Overview reader wake settles only the open Session and preserves sidebar focus" {
    const fixture = try EmptySessionOwner.create();
    defer fixture.destroy();
    _ = try fixture.resumeHistoricalEmpty();
    const overview = fixture.rig.overview;
    const old = fixture.frontend();
    try old.reader.start(std.testing.io, &old.job, EmptySessionOwner.answer);
    try EmptySessionOwner.wait(&old.reader);
    try fixture.leave();
    _ = try fixture.resumeHistoricalEmpty();

    const current = fixture.frontend();
    var ctx = fixture.rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    // The previous reader notified, but the replacement has no result to settle.
    current.pace.update(.poll_now);
    ctx.redraw = false;
    try appReaderWake(overview, &ctx);
    try std.testing.expect(current.reader.thread == null);
    try std.testing.expect(!ctx.redraw);
    try std.testing.expectEqual(@as(usize, 0), ctx.cmds.items.len);

    try std.testing.expect(try overview.root.focusList(&ctx));
    const first_command = ctx.cmds.items.len;
    ctx.redraw = false;
    _ = current.input.append("Retained draft");
    current.input.editor().setCursor(4);
    current.pace.update(.hold);
    current.job.request.phase = .permission;
    current.job.result.work.work.first_action = 17;
    current.job.result.action = 17;
    try current.files.action.writePositionalAll(std.testing.io, "$ echo safe\n", 0);
    try current.reader.start(std.testing.io, &current.job, EmptySessionOwner.answer);
    try EmptySessionOwner.wait(&current.reader);
    try appReaderWake(overview, &ctx);
    try std.testing.expectEqual(@as(?u64, 17), current.app_consent.request);
    try std.testing.expect(current.app_consent.drawn == null);
    try std.testing.expectEqualStrings("Retained draft", current.input.composition().bytes);
    try std.testing.expectEqual(@as(usize, 4), current.input.composition().cursor);
    try std.testing.expect(overview.root.input.listFocused());
    try std.testing.expectEqual(first_command, ctx.cmds.items.len);
    try std.testing.expect(ctx.redraw);
}

test "SUI-39 sidebar creation preserves or refuses a held chat" {
    const Held = enum { safe, unsafe_draft, submitting, not_started };
    for ([_]u16{ 100, 140 }) |width| for ([_]bool{ false, true }) |pointer| for (std.enums.values(Held)) |held| {
        const fixture = try EmptySessionOwner.create();
        defer fixture.destroy();
        const first = try fixture.resumeHistoricalEmpty();
        const overview = fixture.rig.overview;
        const frontend = fixture.frontend();
        _ = frontend.input.append("Retained draft");
        if (held == .unsafe_draft) frontend.app_hooks.drafts = null;
        if (held == .submitting or held == .not_started) {
            frontend.submission.core.intent = .{ .message = frontend.input.submitText("pending message") };
            frontend.submission.core.progress.state = if (held == .submitting) .submitting else .not_started;
        }
        {
            var shown = try fixture.rig.shown(width, 30);
            shown.deinit();
        }
        var ctx = fixture.rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        try std.testing.expect(try overview.root.focusList(&ctx));
        if (pointer) {
            try std.testing.expect(try fixture.rig.clickNewSession(width, 30) == null);
        } else {
            try std.testing.expect(try fixture.rig.press("\x1b[H\r") == null);
        }
        if (held == .safe) {
            try std.testing.expect(fixture.frontend().isDraft());
            try std.testing.expect(try fixture.rig.settle() == null);
            try std.testing.expect(!overview.root.input.listFocused());
            try std.testing.expect(fixture.frontend().isDraft());
            try std.testing.expectEqualStrings("", fixture.frontend().input.composition().bytes);
            const draft = overview.session_drafts.take(std.testing.allocator, &first).?;
            defer draft.deinit(std.testing.allocator);
            try std.testing.expectEqualStrings("Retained draft", draft.snapshot.bytes);
        } else {
            try std.testing.expect(!overview.root.input.listFocused());
            try std.testing.expectEqualStrings(&first, fixture.frontend().session);
            var shown = try fixture.rig.shown(width, 30);
            defer shown.deinit();
            try std.testing.expect(std.mem.indexOf(u8, try shown.text(), "Esc returns") != null);
            if (held == .unsafe_draft) {
                try std.testing.expect(try fixture.rig.press("X") == null);
                try std.testing.expectEqualStrings("Retained draftX", fixture.frontend().input.composition().bytes);
            } else {
                try std.testing.expect(frontend.submission.core.intent != null);
                try std.testing.expectEqualStrings("pending message", try frontend.input.message(frontend.submission.core.intent.?.message));
            }
        }
    };
}

test "historical empty Session opens blank then hides on leave without deleting its canonical row" {
    const fixture = try EmptySessionOwner.create();
    defer fixture.destroy();
    const reference = try fixture.resumeHistoricalEmpty();
    try fixture.expectVisible(&.{reference});
    const empty = EmptySessionOwner.canonical(&reference);
    empty.label = .{};
    try empty.label.?.set("Renamed but still empty");
    try fixture.refresh();
    try fixture.expectSelectedName(reference, "New chat");
    try fixture.leave();
    try fixture.expectVisible(&.{});
    try fixture.refresh();
    try fixture.expectVisible(&.{});
    try std.testing.expectEqual(@as(usize, 1), EmptySessionOwner.count);
    try std.testing.expect(EmptySessionOwner.canonical(&reference).first_message == null);
    try std.testing.expectEqual(@as(usize, 1), fixture.rig.overview.state.rows.items.len);
    for ([_]u16{ 46, 140 }) |width| {
        var shown = try fixture.rig.shown(width, 24);
        defer shown.deinit();
        try std.testing.expect(std.mem.indexOf(u8, try shown.text(), &reference) == null);
    }
}

test "historical empty Session saves a real model choice then still hides on leave" {
    const Host = struct {
        fn configure(init: std.process.Init, read: client.ReadContext, store: []const u8, reference: []const u8, attempt: session_reads.ConfigureAttempt) !configure_outcome.Completion {
            _ = try EmptySessionOwner.configure(init, read, store, reference, attempt);
            return .{ .outcome = .{ .accepted = .{
                .store = try .from(store),
                .choice = .{ .connection = view.pn(.codex), .model = EmptySessionOwner.canonical(reference).model, .effort = .high },
            } } };
        }
    };
    const fixture = try EmptySessionOwner.create();
    defer fixture.destroy();
    fixture.rig.overview.hooks.configure = Host.configure;
    const reference = try fixture.resumeHistoricalEmpty();
    try fixture.chooseModel();
    const saved = try preferences.load(fixture.home());
    const remembered = saved.lastChat(fixture.home()) orelse return error.ExpectedRememberedChoice;
    try std.testing.expectEqualStrings("gpt-5.5", remembered.model.slice());
    try std.testing.expectEqualStrings("codex", remembered.connection.slice());
    try std.testing.expectEqual(@as(usize, 1), EmptySessionOwner.configurations);
    try std.testing.expect(EmptySessionOwner.canonical(&reference).first_message == null);
    try fixture.leave();
    try fixture.refresh();
    try fixture.expectVisible(&.{});
    try std.testing.expectEqual(@as(usize, 1), EmptySessionOwner.count);
    try std.testing.expectEqualStrings("gpt-5.5", EmptySessionOwner.canonical(&reference).model.slice());
}

test "historical empty Session saves a real effort choice without renaming its selected sidebar entry" {
    const fixture = try EmptySessionOwner.create();
    defer fixture.destroy();
    const reference = try fixture.resumeHistoricalEmpty();
    try fixture.chooseEffort();
    try std.testing.expectEqual(@as(usize, 1), EmptySessionOwner.configurations);
    try std.testing.expect(EmptySessionOwner.canonical(&reference).first_message == null);
    try fixture.leave();
    try fixture.refresh();
    try fixture.expectVisible(&.{});
    try std.testing.expectEqual(@as(usize, 1), EmptySessionOwner.count);
}

test "historical empty Session promotes the same row only after a canonical first Message admission" {
    const fixture = try EmptySessionOwner.create();
    defer fixture.destroy();
    const reference = try fixture.resumeHistoricalEmpty();
    try std.testing.expect(try fixture.rig.press(EmptySessionOwner.message ++ "\r") == null);
    const chat = fixture.frontend();
    try std.testing.expect(chat.submission.core.intent != null);
    try std.testing.expectEqualStrings(EmptySessionOwner.message, try chat.input.message(chat.submission.core.intent.?.message));
    try std.testing.expect(EmptySessionOwner.canonical(&reference).first_message == null);
    try fixture.expectSelectedName(reference, "New chat");
    try EmptySessionOwner.wait(&chat.submission.task);
    try std.testing.expect(chat.submission.join() == .failed);
    try std.testing.expect(chat.submission.captured != null);
    chat.submission.reply = .{
        .status = 200,
        .context = .{ .kind = .message },
        .target = .{ .message = .{ .bytes = EmptySessionOwner.message.len, .digest = protocol.contentDigest(EmptySessionOwner.message) } },
        .answer = .{ .replayed = false, .result = .{ .accepted = .{ .message = .{ .admission = 37 } } } },
    };
    try chat.submission.task.start(std.testing.io, &chat.submission, EmptySessionOwner.answer);
    try EmptySessionOwner.wait(&chat.submission.task);
    const observation = fixture.rig.overview.host.observation;
    fixture.rig.overview.host.observation = .unavailable;
    try fixture.tick();
    fixture.rig.overview.host.observation = observation;
    chat.pace.update(.hold);
    try std.testing.expect(chat.submission.core.intent == null);
    try fixture.refresh();
    try std.testing.expect(fixture.rig.overview.state.rows.items[0].first == null);
    try fixture.expectSelectedName(reference, "New chat");
    const row = EmptySessionOwner.canonical(&reference);
    row.first_message = .{ .position = 2, .admission = 37, .admitted_at = test_now_s, .sender = null, .content = .{ .value = .{ .text = .{ .length = EmptySessionOwner.message.len, .digest = protocol.contentDigest(EmptySessionOwner.message) } } } };
    row.end = 2;
    row.revision += 1;
    row.peers.from_person_at = test_now_s;
    try fixture.refresh();
    try fixture.expectSelectedName(reference, EmptySessionOwner.message);
    try fixture.leave();
    try fixture.expectVisible(&.{reference});
    try std.testing.expectEqual(@as(usize, 1), EmptySessionOwner.count);
    try std.testing.expectEqual(@as(u64, 37), fixture.rig.overview.state.rows.items[0].first.?.admission);
    for ([_]u16{ 46, 140 }) |width| {
        var shown = try fixture.rig.shown(width, 24);
        defer shown.deinit();
        try std.testing.expect(std.mem.indexOf(u8, try shown.text(), EmptySessionOwner.message) != null);
    }
}

test "historical empty Session keeps two distinct configured rows but neither abandoned row in overview" {
    const fixture = try EmptySessionOwner.create();
    defer fixture.destroy();
    const first = try fixture.resumeHistoricalEmpty();
    try fixture.leave();
    try fixture.expectVisible(&.{});
    const second = try fixture.resumeHistoricalEmpty();
    try std.testing.expect(!std.mem.eql(u8, &first, &second));
    try fixture.expectVisible(&.{second});
    try fixture.leave();
    try fixture.refresh();
    try fixture.expectVisible(&.{});
    try std.testing.expectEqual(@as(usize, 2), EmptySessionOwner.count);
    try std.testing.expectEqual(@as(usize, 2), fixture.rig.overview.state.rows.items.len);
    try std.testing.expect(EmptySessionOwner.canonical(&first).first_message == null);
    try std.testing.expect(EmptySessionOwner.canonical(&second).first_message == null);
}

test "historical empty Session upgrade handoff preserves model draft and caret then hides on leave" {
    const fixture = try EmptySessionOwner.create();
    defer fixture.destroy();
    const reference = try fixture.resumeHistoricalEmpty();
    try fixture.chooseModel();
    try std.testing.expect(try fixture.rig.press("Unsent café\x1b[D\x1b[D") == null);
    const cursor = fixture.frontend().input.composition().cursor;
    fixture.rig.overview.relaunch_build = try std.testing.allocator.dupe(u8, "/published/build");
    const request = try fixture.rig.overview.makeRelaunch(fixture.rig.overview.app_session);
    defer request.deinit(std.testing.allocator);
    var parsed = try handoff.decode(std.testing.allocator, request.handoff, fixture.home());
    defer parsed.deinit();
    try std.testing.expectEqualStrings(&reference, parsed.value.open.?);
    try std.testing.expectEqual(@as(usize, 1), parsed.value.drafts.len);
    try std.testing.expectEqualStrings("Unsent café", parsed.value.drafts[0].snapshot.bytes);
    try std.testing.expectEqual(cursor, parsed.value.drafts[0].snapshot.cursor);
    fixture.closeRig();
    try fixture.mount(&parsed.value);
    try std.testing.expect(try fixture.rig.next(.{ .open = .{ .reference = fixture.rig.overview.options.open.? } }) == null);
    try fixture.readCurrent();
    try fixture.refresh();
    try fixture.expectVisible(&.{reference});
    try std.testing.expectEqualStrings("gpt-5.5", fixture.frontend().line.model.slice());
    try std.testing.expectEqualStrings("Unsent café", fixture.frontend().input.composition().bytes);
    try std.testing.expectEqual(cursor, fixture.frontend().input.composition().cursor);
    try std.testing.expect(fixture.frontend().submission.core.intent == null);
    try std.testing.expect(EmptySessionOwner.canonical(&reference).first_message == null);
    try std.testing.expect(try fixture.rig.press("\x05\x15") == null);
    try std.testing.expectEqualStrings("", fixture.frontend().input.composition().bytes);
    try fixture.leave();
    try fixture.refresh();
    try fixture.expectVisible(&.{});
    try std.testing.expectEqual(@as(usize, 1), EmptySessionOwner.count);
}

test "a prospective composer resumes after its Overview rereads the listing on upgrade completion" {
    const version: upgrade_status.Version = .{ .schema = 61, .patch = 1 };
    const runs = [_]upgrade_status.Run{
        .{ .ended = .{ .how = .cancelled, .outcome = .unchanged } },
        .{ .ended = .{ .how = .{ .up_to_date = version }, .outcome = .unchanged } },
        .{ .ended = .{ .how = .{ .upgraded = .{ .version = version, .restarted = true } }, .outcome = .compatible } },
    };
    for (runs) |ended| {
        var stage: []const u8 = "open and edit";
        errdefer std.debug.print("upgrade ended: {t}; stage {s}\n", .{ ended.ended.how, stage });
        const fixture = try EmptySessionOwner.create();
        defer fixture.destroy();
        const rig = fixture.rig;
        const overview = rig.overview;
        try overview.state.host.?.served.insert(view.pn(.codex));
        try std.testing.expect(try rig.press("\rUnsent café\x1b[D\x1b[D") == null);
        const chat = fixture.frontend();
        const backend = chat.app_info.backend;
        const choose = backend.choose_draft.?;
        try choose(backend.context, .{ .effort = .high });
        const cursor = chat.input.composition().cursor;
        const creation = chat.draftCreation().?;
        stage = "quiesce";
        try overview.startUpgrade();
        try fixture.tick();
        try std.testing.expect(chat.reader.thread == null);
        stage = "end and check hold";
        _ = try overview.event(.{ .upgrade = ended });
        try std.testing.expect(overview.state.holdsHost());
        try std.testing.expectError(error.Busy, choose(backend.context, .{ .effort = .medium }));
        try std.testing.expect(try rig.press("\r") == null);
        try std.testing.expect(chat.submission.core.intent == null);
        try fixture.tick();
        try std.testing.expect(chat.reader.thread == null);
        stage = "refresh listing";
        _ = try view.testWalk(&overview.state);
        const delta: view.Delta = if (overview.state.walk.phase.walking.since) .changed else .full;
        _ = try overview.event(.{ .list = .{ .page = .{ .rows = &.{}, .answer = .{
            .delta = delta,
            .since = .{ .instance = overview.state.read_instance.?, .generation = EmptySessionOwner.generation + 1 },
        } } } });
        try std.testing.expectEqual(session_upgrade.After.open, overview.state.upgrade.after);
        stage = "check retained draft";
        try std.testing.expectEqualStrings("Unsent café", chat.input.composition().bytes);
        try std.testing.expectEqual(cursor, chat.input.composition().cursor);
        const resumed = chat.draftCreation().?;
        try std.testing.expectEqualStrings(creation.route.connection.slice(), resumed.route.connection.slice());
        try std.testing.expectEqualStrings(creation.route.model.slice(), resumed.route.model.slice());
        try std.testing.expectEqual(creation.route.effort, resumed.route.effort);
        try std.testing.expectEqualStrings(creation.workspace.slice(), resumed.workspace.slice());
        try std.testing.expectEqual(creation.preferences, resumed.preferences);
        try std.testing.expectEqual(creation.defaults_revision, resumed.defaults_revision);
        try overview.state.host.?.served.insert(view.pn(.codex));
        stage = "edit again";
        try choose(backend.context, .{ .effort = .medium });
        try std.testing.expectEqual(@as(?model_capability.ReasoningEffort, .medium), chat.draftCreation().?.route.effort);
        try std.testing.expect(chat.reader.thread == null and chat.session.len == 0);
    }
}

test "a prospective composer survives upgrade handoff without a Session ID" {
    const fixture = try EmptySessionOwner.create();
    defer fixture.destroy();
    try std.testing.expect(try fixture.rig.press("\r") == null);
    try std.testing.expect(fixture.frontend().isDraft());
    try std.testing.expect(try fixture.rig.press("Unsent café\x1b[D\x1b[D") == null);
    const cursor = fixture.frontend().input.composition().cursor;
    const overview = fixture.rig.overview;
    overview.relaunch_build = try std.testing.allocator.dupe(u8, "/published/build");
    const request = try overview.makeRelaunch(overview.app_session);
    defer request.deinit(std.testing.allocator);
    var parsed = try handoff.decode(std.testing.allocator, request.handoff, fixture.home());
    defer parsed.deinit();
    try std.testing.expect(parsed.value.open == null and parsed.value.drafts.len == 0);
    try std.testing.expect(parsed.value.prospect.?.active);
    fixture.closeRig();
    try fixture.mount(&parsed.value);
    var ctx = fixture.rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    try fixture.rig.overview.root.widget().handleEvent(&ctx, .init);
    try std.testing.expect(fixture.frontend().isDraft());
    try std.testing.expectEqualStrings("gpt-6-luna", fixture.frontend().draftCreation().?.route.model.slice());
    try std.testing.expectEqualStrings("Unsent café", fixture.frontend().input.composition().bytes);
    try std.testing.expectEqual(cursor, fixture.frontend().input.composition().cursor);
    try std.testing.expectEqual(@as(usize, 0), EmptySessionOwner.count);
}

fn sui4CapturedPaste() !void {
    const rig = try openOverview();
    defer rig.close();
    const overview = rig.overview;
    overview.state.default = view.Default.of("codex", "gpt-6-luna");
    const text = "Keep this notice";
    overview.state.notice = .{ .colour = .normal, .len = text.len };
    @memcpy(overview.state.notice.?.bytes[0..text.len], text);
    const enter: vxfw.Event = .{ .key_press = .{ .codepoint = vaxis.Key.enter } };
    const exit: vxfw.Event = .{ .key_press = .{ .codepoint = 'c', .mods = .{ .ctrl = true } } };
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);

    overview.root.input.layer = .main;
    try appKey(overview, &ctx, enter, .{ .under = .settings, .pasted = false });
    try std.testing.expectEqual(@as(usize, 0), overview.commands.queued().len);
    try std.testing.expectEqual(@as(usize, 0), overview.state.request_count);
    try std.testing.expectEqualStrings(text, overview.state.notice.?.bytes[0..overview.state.notice.?.len]);

    overview.root.input.pasting = false;
    for ([_]vxfw.Event{ enter, exit }) |input| {
        try appKey(overview, &ctx, input, .{ .under = .main, .pasted = true });
        try std.testing.expect(!ctx.quit);
        try std.testing.expectEqual(@as(usize, 0), overview.commands.queued().len);
        try std.testing.expectEqualStrings(text, overview.state.notice.?.bytes[0..overview.state.notice.?.len]);
    }

    overview.root.input.layer = .settings;
    overview.root.input.pasting = true;
    try appKey(overview, &ctx, enter, .{ .under = .main, .pasted = false });
    try std.testing.expect(overview.app_session.?.frontend.?.isDraft());
    try std.testing.expectEqual(@as(usize, 1), overview.commands.queued().len);
    try std.testing.expect(!overview.root.input.layer.settingsOpen());

    try appKey(overview, &ctx, exit, .{ .under = .settings, .pasted = false });
    try std.testing.expect(ctx.quit);
    try std.testing.expect(overview.app_session.?.frontend.?.isDraft());
    try std.testing.expectEqual(@as(usize, 1), overview.commands.queued().len);
}

test "typed model and footer picker configure the same Session owner and show Current in the footer" {
    const Skills = struct {
        fn read(_: client.ReadContext, _: std.mem.Allocator, _: []const u8, _: []const u8, _: []const u8) !@import("skill_suggestions.zig").Page {
            return .{ .entries = &.{}, .total = 0 };
        }
    };
    for ([_][]const u8{ "/model\r", "\t\r" }) |gesture| {
        const fixture = try EmptySessionOwner.create();
        defer fixture.destroy();
        const reference = try fixture.resumeHistoricalEmpty();
        fixture.frontend().skill_read = Skills.read;
        try fixture.chooseModelFrom(gesture);
        try std.testing.expect(try fixture.rig.press("x\x7f") == null);
        try std.testing.expectEqual(@as(usize, 1), EmptySessionOwner.configurations);
        try std.testing.expectEqual(reference, fixture.rig.overview.app_session.?.session);
        try std.testing.expect(fixture.frontend().submission.core.intent == null);
        for ([_]u16{ 46, 140 }) |width| {
            var shown = try fixture.rig.shown(width, 30);
            defer shown.deinit();
            const text = try shown.text();
            const footer = text[std.mem.lastIndexOfScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n').? + 1 ..];
            try std.testing.expect(std.mem.indexOf(u8, footer, "gpt-5.5") != null);
        }
    }
}

// Upstream #1396 drops unknown terminal sequences rather than synthesizing an
// invalid-key event. Overview has no draft to recover: those bytes authorize
// nothing, and the next ordinary New Session still opens the real blank chat.
test "unknown terminal sequences leave Overview available to open a prospective draft" {
    for ([_][]const u8{ "\x1b[1114112u", "\x1b[27;3;1114112~" }) |sequence| {
        const fixture = try EmptySessionOwner.create();
        defer fixture.destroy();
        var bytes: [64]u8 = undefined;
        try std.testing.expect(try fixture.rig.press(try std.fmt.bufPrint(&bytes, "one{s}two", .{sequence})) == null);
        try std.testing.expectEqual(@as(usize, 0), fixture.rig.overview.state.request_count);
        try std.testing.expect(fixture.rig.overview.state.notice == null);
        try std.testing.expect(try fixture.rig.press("\r") == null);
        try std.testing.expect(fixture.frontend().isDraft());
        try std.testing.expectEqualStrings("", fixture.frontend().input.composition().bytes);
        try std.testing.expect(fixture.frontend().submission.core.intent == null);
        try std.testing.expectEqual(@as(usize, 0), EmptySessionOwner.count);
        try fixture.leave();
        try fixture.expectVisible(&.{});
    }
}

test "App list selection consumes the core projection through arrivals covered Settings peer switches and departure" {
    const Check = struct {
        fn draw(rig: *Rig) !void {
            const overview = rig.overview;
            for ([_]u16{ 46, 140 }) |width| {
                var shown = try rig.shown(width, 24);
                defer shown.deinit();
                if (!overview.root.listVisible()) _ = try overview.listWidget().draw(.{ .arena = shown.arena.allocator(), .cell_arena = shown.arena.allocator(), .min = .{}, .max = .{ .width = Root.list_width, .height = 24 }, .cell_size = .{} });
                const expected: ?u32 = if (view.Lines.highlighted(&overview.state, overview.root.input.listFocused() or overview.root.session == null)) |line| @intCast(line) else null;
                try std.testing.expectEqual(expected, overview.app_sessions.props.selected);
            }
        }
    };
    const fixture = try EmptySessionOwner.create();
    defer fixture.destroy();
    const rig = fixture.rig;
    const overview = rig.overview;
    try Check.draw(rig);

    const first = try fixture.resumeHistoricalEmpty();
    try std.testing.expect(view.Lines.named(&overview.state) != null);
    try Check.draw(rig);
    try fixture.readCurrent();
    try Check.draw(rig);
    try fixture.refresh();
    try Check.draw(rig);
    try fixture.leave();
    try Check.draw(rig);

    const second = try fixture.resumeHistoricalEmpty();
    for (EmptySessionOwner.rows[0..EmptySessionOwner.count]) |*row| {
        row.first_message = .{ .position = 1, .admission = 37, .admitted_at = test_now_s, .sender = null, .content = .{ .value = .{ .text = .{ .length = EmptySessionOwner.message.len, .digest = protocol.contentDigest(EmptySessionOwner.message) } } } };
        row.end = 1;
        row.revision += 1;
        row.peers.from_person_at = test_now_s;
    }
    try fixture.refresh();
    try Check.draw(rig);
    try std.testing.expect(try rig.next(.{ .open = .{ .reference = first } }) == null);
    try std.testing.expectEqual(first, overview.state.conversing.?);
    try fixture.readCurrent();
    try Check.draw(rig);

    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    try overview.root.openSettings(&ctx);
    try std.testing.expect(overview.root.input.layer.settingsOpen());
    try Check.draw(rig);
    try std.testing.expect(try rig.next(.{ .open = .{ .reference = second } }) == null);
    try std.testing.expectEqual(second, overview.state.conversing.?);
    try std.testing.expect(!overview.root.input.layer.settingsOpen());
    try fixture.readCurrent();
    try Check.draw(rig);

    var narrow = try rig.shown(46, 24);
    defer narrow.deinit();
    try std.testing.expect(try rig.press("\x1b") == null);
    try std.testing.expectEqual(first, overview.state.conversing.?);
    try fixture.readCurrent();
    try Check.draw(rig);
    try fixture.leave();
    try std.testing.expect(overview.state.conversing == null);
    try Check.draw(rig);
}

fn sui4Pointer() !void {
    for ([_]u16{ 46, 140 }) |width| {
        const rig = try openListed();
        defer rig.close();
        _ = try view.step(&rig.overview.state, .{ .launch_size = .{ .size = .{ .width = 46, .height = 30 }, .wide = false } });
        var shown = try rig.shown(width, 30);
        defer shown.deinit();
        // Settings is the list card's bottom edge: the word spans columns 6 to 13, one in from the card's side.
        const row = view.layout(&rig.overview.state).settings.start;
        const selection = rig.overview.state.cursor.selected;
        for ([_]u16{ 0, 4, 5, 14, 20, width - 1 }) |col| {
            try std.testing.expect(try rig.click(col, row, width, 30) == null);
            try std.testing.expect(rig.overview.root.input.listFocused());
            try std.testing.expectEqual(selection, rig.overview.state.cursor.selected);
            try std.testing.expect(!rig.overview.root.input.layer.settingsOpen());
        }
        try std.testing.expect(try rig.click(6, row, width, 30) == null);
        try std.testing.expect(rig.overview.root.input.layer.settingsOpen());
        try std.testing.expectEqual(selection, rig.overview.state.cursor.selected);
    }
}

fn sui4Tab() !void {
    for ([_]u16{ 46, 140 }) |width| {
        const rig = try openListed();
        defer rig.close();
        _ = try view.step(&rig.overview.state, .{ .launch_size = .{ .size = .{ .width = 46, .height = 30 }, .wide = false } });
        var shown = try rig.shown(width, 30);
        defer shown.deinit();
        try std.testing.expectEqualSlices(@import("app_input.zig").Target, &.{ .list, .settings_row }, rig.overview.root.focus_frame.slice());
        try std.testing.expect(try rig.press("\t") == null);
        try std.testing.expectEqual(@import("app_input.zig").Target.settings_row, @import("app_input.zig").currentFocus(rig.overview.root.input));
        try std.testing.expect(try rig.press("\x1b[Z") == null);
        try std.testing.expect(rig.overview.root.input.listFocused());
        try std.testing.expect(try rig.press("\t\r") == null);
        try std.testing.expect(rig.overview.root.input.layer.settingsOpen());
        _ = try rig.overview.root.widget().draw(.{ .arena = shown.arena.allocator(), .cell_arena = shown.arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 30 }, .cell_size = .{} });
        const selected = rig.overview.root.settings_page.panel.cursor.selected;
        try std.testing.expect(try rig.press("\t") == null);
        var events = rig.context();
        defer events.cmds.deinit(std.testing.allocator);
        try rig.overview.root.settings_page.widget().handleEvent(&events, .{ .key_press = .{ .codepoint = vaxis.Key.tab } });
        try std.testing.expect(selected != rig.overview.root.settings_page.panel.cursor.selected);
    }
}

test "App overview browse coalesces a rapid batch to one feed-open boundary and keeps wide list focus" {
    const Read = struct {
        const chat: vxfw.Text = .{ .text = "Selected chat feed" };
        fn open(overview: *Self, ctx: *vxfw.EventContext) !void {
            Seen.now.conversations += 1;
            Seen.now.conversed = overview.opened;
            try overview.root.openSession(ctx, chat.widget(), null);
        }
    };
    for ([_]u16{ 46, 140 }) |width| {
        const rig = try openListed();
        defer rig.close();
        const overview = rig.overview;
        overview.ops.open = Read.open;
        overview.state.cursor.selected = .{ .session = overview.state.rows.items[overview.state.order.items[0]].reference };
        var shown = try rig.shown(width, 30);
        defer shown.deinit();
        Seen.now.conversations = 0;
        try std.testing.expect(try rig.press("\x1b[B\x1b[B\x1b[B") == null);
        const last = overview.state.cursor.selected.session;
        try std.testing.expectEqual(@as(usize, 0), Seen.now.conversations);
        var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = shown.arena.allocator(), .cmds = .empty };
        try overview.root.widget().handleEvent(&events, .tick);
        try std.testing.expectEqual(@as(usize, @intFromBool(width == 140)), Seen.now.conversations);
        if (width == 140) {
            try std.testing.expectEqualStrings(&last, &Seen.now.conversed);
            try std.testing.expect(overview.root.input.listFocused());
            try std.testing.expect(overview.root.session.?.eql(Read.chat.widget()));
        } else try std.testing.expect(overview.root.session == null);
        try overview.root.widget().handleEvent(&events, .tick);
        try std.testing.expectEqual(@as(usize, @intFromBool(width == 140)), Seen.now.conversations);
    }
}

test "App overview paste shapes after chat close cannot create or retain an editor paste" {
    for ([_]u16{ 46, 140 }) |width| for ([_]bool{ false, true }) |list_focused| for ([_][]const u8{ "", "\n", "text" }) |paste| {
        const rig = try openOverview();
        defer rig.close();
        rig.overview.state.default = view.Default.of("codex", "gpt-6-luna");
        var events = rig.context();
        defer events.cmds.deinit(std.testing.allocator);
        try rig.overview.root.closeSession(&events);
        try std.testing.expect(rig.overview.root.input.listFocused());
        rig.overview.root.input.area = if (list_focused) .list else .main;
        var shown = try rig.shown(width, 30);
        defer shown.deinit();
        const opens = Seen.now.conversations;
        try std.testing.expect(try rig.press("\x1b[200~") == null);
        try std.testing.expect(try rig.press(paste) == null);
        try std.testing.expect(try rig.press("\x1b[201~") == null);
        try std.testing.expect(!rig.overview.root.input.pasting);
        try std.testing.expect(try rig.press("\x1b[DX") == null);
        try std.testing.expectEqual(opens, Seen.now.conversations);
        try std.testing.expect(rig.overview.root.session == null);
        try std.testing.expect(try rig.press("\r") == null);
        try std.testing.expect(try rig.settle() == null);
        try std.testing.expect(rig.overview.app_session.?.frontend.?.isDraft());
    };
}

test "App overview list activation resumes the open chat without closing its presentation" {
    const Presentation = struct {
        var closes: usize = 0;
        fn close(_: *anyopaque) void {
            closes += 1;
        }
    };
    for ([_][]const u8{"\r"}) |key| {
        const rig = try openListed();
        defer rig.close();
        const reference = shownRow(rig, 2);
        const chat: vxfw.Text = .{ .text = "Chat" };
        rig.overview.root.session = chat.widget();
        defer rig.overview.root.session = null;
        rig.overview.root.size = .{ .width = 140, .height = 40 };
        _ = try rig.overview.event(.{ .conversation = reference });
        rig.overview.root.main_presentation = .{ .context = rig, .close = Presentation.close };
        Presentation.closes = 0;
        var ctx = rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        try std.testing.expect(try rig.overview.root.focusList(&ctx));
        const opens = Seen.now.conversations;
        try std.testing.expect(try rig.press(key) == null);
        try std.testing.expect(!rig.overview.root.input.listFocused());
        try std.testing.expectEqual(@as(usize, 0), Presentation.closes);
        try std.testing.expectEqual(opens, Seen.now.conversations);
    }
}

test "Overview Settings live memory frame uses quiet role in day and night" {
    const rig = try openListed();
    defer rig.close();
    for ([_]Caps{ .{}, .{ .background = .{ 255, 255, 255 } } }) |caps| {
        rig.overview.caps = caps;
        var before = try rig.shown(80, 24);
        defer before.deinit();
        if (rig.overview.state.memory == null) try std.testing.expect(std.mem.indexOf(u8, try before.text(), "38 MB") == null);
        _ = try rig.overview.event(.{ .memory = .{ .rui = 38 * view.mib, .tools = 120 * view.mib } });
        var shown = try rig.shown(80, 24);
        defer shown.deinit();
        const row: u16 = for (0..24) |y| {
            if (std.mem.startsWith(u8, try shown.line(@intCast(y)), "╰──── Settings ")) break @intCast(y);
        } else return error.TestExpectedSettingsRow;
        const text = try shown.line(row);
        const memory = try std.unicode.utf8CountCodepoints(text[0 .. std.mem.indexOf(u8, text, "38 MB") orelse return error.TestExpectedMemory]);
        const expected = @import("widget_style.zig").of(caps, .{ .colour = .quiet });
        for (memory..memory + "38 MB".len) |column| try std.testing.expectEqual(expected, shown.screen.readCell(@intCast(column), row).?.style);
        try std.testing.expectEqual(rig.overview.state.memory, memoryValue(rig.overview));
    }
}

test "App settings live memory follows Overview readings while chat info stays chat-only" {
    const rig = try openListed();
    defer rig.close();
    const overview = rig.overview;
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    try appClick(overview, &ctx, .settings);
    try std.testing.expect(overview.root.input.layer.settingsOpen());
    const backend = overview.root.settings_page.backend.?;
    const read_memory = backend.memory orelse return error.TestExpectedMemoryReader;
    try std.testing.expectEqual(@as(?view.Memory, null), read_memory(backend.context));
    var before = try rig.shown(140, 24);
    defer before.deinit();
    try std.testing.expect(std.mem.indexOf(u8, try before.text(), "Memory") == null);
    const Case = struct { memory: view.Memory, text: []const u8 };
    for ([_]Case{
        .{ .memory = .{ .rui = 38 * view.mib, .tools = 120 * view.mib }, .text = "Memory          rui 38 MB · tools 120 MB" },
        .{ .memory = .{ .rui = 1024 * view.mib, .tools = null }, .text = "Memory          rui 1.0 GB" },
    }) |case| {
        _ = try overview.event(.{ .memory = case.memory });
        try std.testing.expectEqual(@as(?view.Memory, case.memory), read_memory(backend.context));
        var shown = try rig.shown(140, 24);
        defer shown.deinit();
        try std.testing.expect(std.mem.indexOf(u8, try shown.text(), case.text) != null);
    }
    try std.testing.expect(!@hasField(@import("chat_info.zig").Backend, "memory"));
    try std.testing.expect(!@hasField(SessionFrontend.Lender, "memory"));
}

test "Option session navigation switches immediately and restores each sessions draft and input focus" {
    const Files = struct {
        var dir: std.Io.Dir = undefined;
        var count: u8 = 0;
        fn scratch(init: std.process.Init) !std.Io.File {
            count += 1;
            return dir.createFile(init.io, &.{'a' + count}, .{ .read = true });
        }
    };
    for ([_]u16{ 46, 140 }) |width| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        Files.dir = tmp.dir;
        Files.count = 0;
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests" }, fake_operations, &cancellation);
        defer rig.close();
        const overview = rig.overview;
        Seen.now.listed = 2;
        _ = try overview.event(.{ .tick = test_now_s * 1000 });
        _ = try rig.settle();
        overview.ops.open = openSession;
        overview.hooks.scratch = Files.scratch;
        const first = overview.state.rows.items[overview.state.order.items[0]].reference;
        const second = overview.state.rows.items[overview.state.order.items[1]].reference;
        _ = try rig.next(.{ .open = .{ .reference = first } });
        defer {
            if (overview.app_session) |left| {
                left.frontend.?.stop();
                overview.disposeSession(left);
                overview.app_session = null;
            }
            for (overview.retired.items) |retired| overview.disposeSession(retired.left);
            overview.retired.deinit(std.testing.allocator);
            overview.retired = .empty;
        }
        overview.root.size = .{ .width = width, .height = 30 };
        var ctx = rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        for ([_]struct { text: []const u8, chord: []const u8, destination: view.Reference, restored: []const u8, cursor: usize }{
            .{ .text = "first α\x1b[D", .chord = "\x1b[1;3B", .destination = second, .restored = "", .cursor = 0 },
            .{ .text = "second\x1b[D", .chord = "\x1b[1;3A", .destination = first, .restored = "first α", .cursor = 6 },
            .{ .text = "", .chord = "\x1b[1;3B", .destination = second, .restored = "second", .cursor = 5 },
        }) |case| {
            const frontend = overview.app_session.?.frontend.?;
            frontend.reading.opening.on(.{ .landed = .opening });
            frontend.pace.update(.hold);
            try app_events.send(&ctx, case.text, overview.root.widget(), frontend.widget());
            ctx.cmds.clearRetainingCapacity();
            try app_events.send(&ctx, case.chord, overview.root.widget(), frontend.widget());
            const destination = overview.app_session.?.frontend.?;
            try std.testing.expectEqualStrings(&case.destination, destination.session);
            try std.testing.expectEqualStrings(case.restored, destination.input.composition().bytes);
            try std.testing.expectEqual(case.cursor, destination.input.composition().cursor);
            try std.testing.expect(!overview.root.input.listFocused());
            var focused = false;
            for (ctx.cmds.items) |command| if (command == .request_focus and command.request_focus.eql(destination.widget())) {
                focused = true;
            };
            try std.testing.expect(focused);
            try std.testing.expect(!ctx.quit);
        }
    }
}

test "Session pin worker retains captured target and settles organization without opening it" {
    const rig = try openListed();
    defer rig.close();
    const overview = rig.overview;
    const selected = overview.state.cursor.selected;
    const opens = Seen.now.conversations;
    for ([_]bool{ true, false }) |pinned| {
        const request: view.PinRequest = .{ .reference = "b4n8wd".*, .pinned = pinned };
        const result = try overview.eventResult(.{ .clicked = .{ .target = .{ .pin = request } } });
        try std.testing.expectEqual(view.IntentAdmission.admitted, result.intent_admission);
        try std.testing.expectEqual(@as(?Next, null), result.next);
        try std.testing.expect(try rig.settle() == null);
        try std.testing.expectEqualStrings(&request.reference, &Seen.now.pin_session);
        try std.testing.expectEqual(pinned, Seen.now.pin_requested);
        try std.testing.expectEqual(selected, overview.state.cursor.selected);
        try std.testing.expectEqual(opens, Seen.now.conversations);
        try std.testing.expect(overview.state.find(request.reference).?.pin_order == null);
    }
    try std.testing.expectEqual(@as(usize, 2), Seen.now.pins);
    try std.testing.expectEqual(@as(usize, 0), Seen.now.archives);
}

test "Session pin drawn Root gestures preserve composer focus draft and caret across session and controls" {
    const Find = struct {
        fn origin(surface: vxfw.Surface, target: vxfw.Widget, at: vxfw.RelativePoint) ?vxfw.RelativePoint {
            if (surface.widget.eql(target)) return at;
            for (surface.children) |child| {
                if (origin(child.surface, target, .{ .row = at.row + child.origin.row, .col = at.col + child.origin.col })) |found| return found;
            }
            return null;
        }
    };
    for ([_]bool{ false, true }) |alt| {
        const fixture = try EmptySessionOwner.create();
        defer fixture.destroy();
        const reference = try fixture.resumeHistoricalEmpty();
        try fixture.chooseModel();
        const rig = fixture.rig;
        const overview = rig.overview;
        const frontend = fixture.frontend();
        if (rig.last_focus.?.eql(frontend.widget())) {
            // The terminal delivers focus_in to the chat, which focuses its composer.
            var ctx = rig.context();
            defer ctx.cmds.deinit(ctx.alloc);
            try frontend.widget().handleEvent(&ctx, .focus_in);
            rig.noteFocus(&ctx);
        }
        try std.testing.expect(try rig.press("Unsent café\x1b[D\x1b[D") == null);
        const cursor = frontend.input.composition().cursor;
        const composer = frontend.app_input.composer.widget();
        try std.testing.expect(rig.last_focus.?.eql(composer));
        const selection = overview.state.cursor.selected;
        const conversations = Seen.now.conversations;
        const Target = enum { settings, session };
        for ([_]Target{ .settings, .session }) |target| {
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const frame = try overview.root.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 140, .height = 40 }, .cell_size = .{} });
            var point = Find.origin(frame, switch (target) {
                .settings => overview.app_settings_line.widget(),
                .session => overview.app_sessions.widget(),
            }, .{ .row = 0, .col = 0 }) orelse return error.TestExpectedDrawnTarget;
            point.col += 4;
            switch (target) {
                .settings => point.row += 1,
                .session => {
                    point.row += for (overview.app_sessions.shown_at) |span| {
                        if (span.target) |meaning| {
                            if (meaning == .open and std.mem.eql(u8, &meaning.open, &reference)) break span.row;
                        }
                    } else return error.TestExpectedDrawnSession;
                },
            }
            var ctx = rig.context();
            defer ctx.cmds.deinit(ctx.alloc);
            const pins = Seen.now.pins;
            var mouse: vaxis.Mouse = .{ .col = @intCast(point.col), .row = @intCast(point.row), .button = if (alt) .left else .right, .type = .press, .mods = .{ .alt = alt } };
            try app_events.mouse(&ctx, frame, mouse);
            mouse.type = .release;
            try app_events.mouse(&ctx, frame, mouse);
            for (ctx.cmds.items) |cmd| switch (cmd) {
                .set_mouse_shape => {},
                else => return error.TestUnexpectedCommand,
            };
            try std.testing.expect(!ctx.quit);
            try std.testing.expect(!overview.root.input.listFocused());
            try std.testing.expect(!overview.root.input.layer.settingsOpen());
            try std.testing.expect(overview.root.session.?.eql(frontend.widget()));
            try std.testing.expectEqual(selection, overview.state.cursor.selected);
            try std.testing.expectEqualStrings("Unsent café", frontend.input.composition().bytes);
            try std.testing.expectEqual(cursor, frontend.input.composition().cursor);
            try std.testing.expect(frontend.submission.core.intent == null);
            try std.testing.expect(try rig.settle() == null);
            try std.testing.expect(rig.last_focus.?.eql(composer));
            try std.testing.expectEqual(conversations, Seen.now.conversations);
            try std.testing.expectEqual(pins + @as(usize, @intFromBool(target == .session)), Seen.now.pins);
            if (target == .session) {
                try std.testing.expectEqualStrings(&reference, &Seen.now.pin_session);
                try std.testing.expect(Seen.now.pin_requested);
            }
            try std.testing.expectEqualStrings("Unsent café", frontend.input.composition().bytes);
            try std.testing.expectEqual(cursor, frontend.input.composition().cursor);
            try std.testing.expect(!overview.root.input.listFocused());
            try std.testing.expectEqual(reference, overview.state.conversing.?);
        }
    }

    for ([_]bool{ false, true }) |alt| {
        const rig = try openListed();
        defer rig.close();
        const overview = rig.overview;
        const selection = overview.state.cursor.selected;
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const frame = try overview.root.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 140, .height = 40 }, .cell_size = .{} });
        const point = Find.origin(frame, overview.app_new_session.widget(), .{ .row = 0, .col = 0 }) orelse return error.TestExpectedDrawnNewSession;
        var ctx = rig.context();
        defer ctx.cmds.deinit(ctx.alloc);
        var mouse: vaxis.Mouse = .{ .col = @intCast(point.col + 4), .row = @intCast(point.row), .button = if (alt) .left else .right, .type = .press, .mods = .{ .alt = alt } };
        try app_events.mouse(&ctx, frame, mouse);
        mouse.type = .release;
        try app_events.mouse(&ctx, frame, mouse);
        for (ctx.cmds.items) |cmd| switch (cmd) {
            .set_mouse_shape => {},
            else => return error.TestUnexpectedCommand,
        };
        try std.testing.expect(try rig.settle() == null);
        try std.testing.expectEqual(selection, overview.state.cursor.selected);
        try std.testing.expect(overview.root.session == null);
        try std.testing.expect(!overview.root.input.layer.settingsOpen());
        try std.testing.expectEqual(@as(usize, 0), Seen.now.pins);
        try std.testing.expectEqual(@as(usize, 0), Seen.now.conversations);
        try std.testing.expect(!ctx.quit);
    }
}

test "overview redraw deadline includes quota header with failed row off screen" {
    const Listing = struct {
        fn list(self: *Self, requests: client.Requests, cursor: protocol_reply.SessionListCursor, archive: protocol.SessionArchiveFilter, page: *protocol_reply.SessionListPage) !?protocol_reply.ReadFailure {
            const failure = try fake_operations.list(self, requests, cursor, archive, page);
            const row = &page.rows[page.count - 1];
            row.work.state = .{ .failed = .{ .since = test_now_s, .code = .{}, .resets_at = test_now_s + 200 } };
            try row.work.state.failed.code.set("provider_quota");
            row.work = fixtureSessionWork(row.work.core());
            row.provider = view.pn(.codex);
            return failure;
        }
    };
    var ops = fake_operations;
    ops.list = Listing.list;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    Seen.now.listed = listed_references.len;
    Seen.now.working = Seen.now.listed;
    _ = try overview.event(.{ .tick = test_now_s * 1000 });
    try std.testing.expect(try rig.settle() == null);
    const reference = listed_references[listed_references.len - 1][0..6].*;
    overview.caps.unicode = false;
    overview.state.cursor.selected = .{ .session = listed_references[0][0..6].* };
    const before = overview.animationMs();
    var shown = try rig.shown(140, 8);
    defer shown.deinit();
    const after = overview.animationMs();
    try std.testing.expect(overview.app_header.drawn);
    try std.testing.expect(std.mem.indexOf(u8, try shown.text(), "Quota used up. Resets in 3m.") != null);
    for (overview.app_sessions.shown.first..overview.app_sessions.shown.end) |at| {
        const row = &overview.state.rows.items[overview.state.order.items[at]];
        try std.testing.expect(!std.mem.eql(u8, &reference, &row.reference));
        try std.testing.expectEqual(view.Kind.working, std.meta.activeTag(row.state));
    }
    const deadline = overview.app_redraw_at.?;
    try std.testing.expect(deadline >= before + 21_000 and deadline <= after + 21_000);
    try std.testing.expect(!overview.wantsFrameAt(deadline - 1));
    try std.testing.expect(overview.wantsFrameAt(deadline));
    overview.state.now_ms += 21_000;
    var changed = try rig.shown(140, 8);
    defer changed.deinit();
    try std.testing.expect(std.mem.indexOf(u8, try changed.text(), "Quota used up. Resets in 2m.") != null);
}

test "upgrade attempt presentation domain ends synthetic pause and publishing without lifting recovery holds" {
    const found: upgrade_status.Found = .{ .host = .none };
    const target: upgrade_status.Version = .{ .schema = 61, .patch = 2 };
    const runs = [_]upgrade_status.Run{
        .checking,
        .{ .installing = .{ .found = found } },
        .{ .installing = .{ .found = found, .step = .publishing } },
        .{ .installing = .{ .found = found, .step = .restarting } },
        .cancelling,
        .{ .ended = .{ .how = .{ .up_to_date = target }, .outcome = .unchanged } },
        .{ .ended = .{ .how = .{ .superseded = target }, .outcome = .compatible } },
        .{ .ended = .{ .how = .{ .refused = .source_build }, .outcome = .unchanged } },
        .{ .ended = .{ .how = .cancelled, .outcome = .unchanged } },
        .{ .ended = .{ .how = .{ .failed = .download }, .outcome = .unchanged } },
        .{ .ended = .{ .how = .{ .failed = .release }, .outcome = .unchanged } },
        .{ .ended = .{ .how = .{ .failed = .other }, .outcome = .unchanged } },
        .{ .ended = .{ .how = .{ .upgraded = .{ .version = target, .restarted = true } }, .outcome = .compatible } },
        .{ .ended = .{ .how = .{ .incompatible = target }, .outcome = .incompatible } },
    };
    const rig = try openOverview();
    defer rig.close();
    const overview = rig.overview;
    for (runs) |attempt| for (std.enums.values(session_upgrade.After)) |after| for ([_]bool{ false, true }) |observed_paused| {
        overview.state.upgrade = .{ .run = attempt, .after = after };
        overview.host.observation = .{ .ready = .{ .facts = .{ .started_at = 1, .slots = 4, .slots_in_use = 0 }, .paused = observed_paused } };
        const paused = attempt.going() or observed_paused;
        try std.testing.expectEqual(paused, overview.hostState() == .paused);
        try std.testing.expectEqual(attempt.going() or after != .open, overview.state.holdsHost());
        try std.testing.expectEqual(paused, hostNotice(overview) != null);
        for ([_]u16{ 140, 46 }) |width| {
            var shown = try rig.shown(width, 30);
            defer shown.deinit();
            const text = try shown.text();
            try std.testing.expectEqual(paused, std.mem.indexOf(u8, text, "▪ Host paused") != null);
            // A notice may wrap inside the narrow card, so read the card's rows as one run of words.
            var words: std.Io.Writer.Allocating = .init(shown.arena.allocator());
            for (0..30) |row| try words.writer.print("{s} ", .{std.mem.trim(u8, cardInside(try shown.line(@intCast(row))), " ")});
            try std.testing.expectEqual(attempt == .installing and attempt.installing.step == .publishing, std.mem.indexOf(u8, words.written(), "Publishing; cancelling no longer rolls back") != null);
            if (attempt == .ended and attempt.ended.how == .incompatible) {
                try std.testing.expect(std.mem.indexOf(u8, text, "restart rui") != null);
            }
        }
    };
}

test "wide launch draws late listing after presentation deadline without flashing a fast listing" {
    const Scratch = struct {
        var dir: std.Io.Dir = undefined;
        var files: u8 = 0;
        fn scratch(init: std.process.Init) !std.Io.File {
            files += 1;
            return dir.createFile(init.io, &.{'a' + files}, .{ .read = true });
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = home_buffer[0..try tmp.dir.realPath(std.testing.io, &home_buffer)];
    Scratch.dir = tmp.dir;
    Scratch.files = 0;
    for ([_]bool{ false, true }) |fast| {
        var ops = fake_operations;
        ops.open = openSession;
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = home, .workspace = "/work", .home = home, .directory = home, .provider = "codex", .model = "gpt-6-luna" }, ops, &cancellation);
        defer rig.close();
        const overview = rig.overview;
        overview.hooks.scratch = Scratch.scratch;
        defer {
            if (overview.app_session) |left| {
                left.frontend.?.stop();
                overview.disposeSession(left);
                overview.app_session = null;
            }
            for (overview.retired.items) |retired| overview.disposeSession(retired.left);
            overview.retired.deinit(std.testing.allocator);
            overview.retired = .empty;
        }
        _ = try overview.event(.{ .launch_start = .defaults });
        _ = try overview.event(.{ .presentation_start = 1000 });
        {
            var frame = try rig.shown(140, 40);
            defer frame.deinit();
            try std.testing.expect(std.mem.indexOf(u8, try frame.text(), "Chats  Archived") == null);
        }
        if (fast) {
            Seen.now.listed = 1;
            _ = try overview.event(.{ .tick = test_now_s * 1000 });
            try std.testing.expect(try rig.settle() == null);
            var frame = try rig.shown(140, 40);
            defer frame.deinit();
            try std.testing.expect(std.mem.indexOf(u8, try frame.text(), "Chats  Archived") == null);
        } else {
            _ = try overview.event(.{ .presentation_tick = .{ .now_ms = 1149, .list_visible = true, .host_unavailable = false } });
            {
                var frame = try rig.shown(140, 40);
                defer frame.deinit();
                try std.testing.expect(std.mem.indexOf(u8, try frame.text(), "Chats  Archived") == null);
            }
            _ = try overview.event(.{ .presentation_tick = .{ .now_ms = 1150, .list_visible = true, .host_unavailable = false } });
            {
                var frame = try rig.shown(140, 40);
                defer frame.deinit();
                try std.testing.expect(std.mem.indexOf(u8, try frame.text(), "Chats  Archived") != null);
            }
            _ = try overview.event(.presentation_presented);
            Seen.now.listed = 1;
            _ = try overview.event(.{ .tick = test_now_s * 1000 });
            try std.testing.expect(try rig.settle() == null);
            var frame = try rig.shown(140, 40);
            defer frame.deinit();
            try std.testing.expect(std.mem.indexOf(u8, try frame.text(), "Chats  Archived") != null);
        }
        try std.testing.expect(try rig.next(try overview.event(.launch_poll)) == null);
        try std.testing.expect(overview.state.launchPhase() == .done);
        {
            var pending = try rig.shown(140, 40);
            defer pending.deinit();
            try std.testing.expect(std.mem.indexOf(u8, try pending.text(), "Chats  Archived") != null);
        }
        try std.testing.expect(try rig.settle() == null);
        const frontend = overview.app_session.?.frontend.?;
        try std.testing.expect(overview.root.session.?.eql(frontend.widget()));
        try std.testing.expect(overview.root.listVisible());
        var split = try rig.shown(140, 40);
        defer split.deinit();
        // The sidebar is a card: its corner opens the top row and page ground, not a rule, separates it from the chat.
        const corner = split.screen.readCell(0, 0).?.char.grapheme;
        try std.testing.expect(std.mem.eql(u8, corner, "╭") or std.mem.eql(u8, corner, "+"));
        try std.testing.expectEqualStrings(" ", split.screen.readCell(Root.list_width, 0).?.char.grapheme);
        try std.testing.expect(std.mem.indexOf(u8, try split.text(), "Chats  Archived") != null);
        try std.testing.expect(std.mem.indexOf(u8, try split.text(), "enter open") == null);
    }
}

test "wide launch waits for listing and opens the newest empty Session without creation" {
    const Listing = struct {
        fn list(_: *Self, _: client.Requests, _: protocol_reply.SessionListCursor, _: protocol.SessionArchiveFilter, page: *protocol_reply.SessionListPage) !?protocol_reply.ReadFailure {
            page.* = .{ .count = 5, .delta = .full, .since = .{ .instance = @splat(1), .generation = 1 }, .next = null };
            for (page.rows[0..5], 0..) |*row, i| {
                row.* = .{ .created_at = @intCast(10 + i), .read_version = page.since, .work = .{ .state = .{ .idle = .{ .since = test_now_s } } } };
                row.reference.set(listed_references[i]) catch unreachable;
                row.workspace.set("/work") catch unreachable;
                row.model.set("gpt-5.5") catch unreachable;
            }
            page.rows[2].archive_state = .archived;
            for (page.rows[3..5]) |*row| row.first_message = .{ .position = 1, .admission = 4, .admitted_at = test_now_s, .sender = null, .content = .{ .value = .{ .text = .{ .length = 1, .digest = @splat(0) } } } };
            return null;
        }
    };
    var ops = fake_operations;
    ops.list = Listing.list;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
    defer rig.close();
    _ = try view.step(&rig.overview.state, .{ .launch_start = .defaults });
    var shown = try rig.shown(140, 40);
    defer shown.deinit();
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, try shown.text(), "Chats  Archived"));
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, try shown.text(), "enter open"));
    var ctx = rig.context();
    defer {
        for (ctx.cmds.items) |command| if (command == .set_title) std.testing.allocator.free(command.set_title);
        ctx.cmds.deinit(std.testing.allocator);
    }
    try rig.overview.appNext(&ctx, try rig.overview.event(.launch_poll));
    try std.testing.expectEqual(@as(usize, 0), Seen.now.conversations);
    _ = try rig.overview.event(.{ .tick = test_now_s * 1000 });
    _ = try rig.settle();
    try appEvent(rig.overview, &ctx, .tick);
    try std.testing.expectEqualStrings("b4n8wd", &Seen.now.conversed);
    try std.testing.expectEqual(@as(usize, 1), Seen.now.conversations);
    try rig.overview.appNext(&ctx, try rig.overview.event(.launch_poll));
    try std.testing.expectEqual(@as(usize, 1), Seen.now.conversations);
}

test "named launch waits for sign-in before choosing its binding" {
    const Listing = struct {
        fn list(_: *Self, _: client.Requests, _: protocol_reply.SessionListCursor, _: protocol.SessionArchiveFilter, page: *protocol_reply.SessionListPage) !?protocol_reply.ReadFailure {
            page.* = .{ .count = 1, .delta = .full, .since = .{ .instance = @splat(1), .generation = 1 }, .next = null };
            const row = &page.rows[0];
            row.* = .{ .created_at = 10, .read_version = page.since, .work = .{ .state = .{ .idle = .{ .since = test_now_s } } } };
            row.reference.set(listed_references[0]) catch unreachable;
            row.workspace.set("/work") catch unreachable;
            row.provider = view.pn(.codex);
            row.model.set("gpt-6-luna") catch unreachable;
            return null;
        }
    };
    var ops = fake_operations;
    ops.list = Listing.list;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests", .selectors = .{ .provider = "openai" }, .sign_in = true }, ops, &cancellation);
    defer rig.close();
    try std.testing.expectEqual(view.LaunchIntent.named, launchIntent(rig.overview.options));
    try std.testing.expectEqual(@as(?view.Default, null), rig.overview.state.default);
    try std.testing.expect(rig.overview.root.input.layer.signInOpen());
    _ = try view.step(&rig.overview.state, .{ .launch_start = launchIntent(rig.overview.options) });
    var shown = try rig.shown(140, 40);
    defer shown.deinit();
    var ctx = rig.context();
    defer {
        for (ctx.cmds.items) |command| if (command == .set_title) std.testing.allocator.free(command.set_title);
        ctx.cmds.deinit(std.testing.allocator);
    }
    _ = try rig.overview.event(.{ .tick = test_now_s * 1000 });
    _ = try rig.settle();
    try rig.overview.appNext(&ctx, try rig.overview.event(.launch_poll));
    try std.testing.expectEqual(.waiting, rig.overview.state.launchPhase());
    try std.testing.expect(rig.overview.state.hidesOverview());
    try std.testing.expectEqual(@as(?view.Default, null), rig.overview.state.default);
    var activation: SignIn.Activation = .{ .binding = .{}, .store = .{} };
    try activation.binding.provider.set("openai");
    try activation.binding.model.set("gpt-6-sol");
    try activation.store.set("/store");
    try signedIn(rig.overview, &ctx, activation);
    try rig.overview.appNext(&ctx, try rig.overview.event(.launch_poll));
    _ = try rig.settle();
    const frontend = rig.overview.app_session.?.frontend.?;
    try std.testing.expectEqualStrings("openai", frontend.draftCreation().?.route.connection.slice());
    try std.testing.expectEqualStrings("gpt-6-sol", frontend.draftCreation().?.route.model.slice());
}

test "narrow launch and later widening do not open a chat" {
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests" }, fake_operations, &cancellation);
    defer rig.close();
    _ = try view.step(&rig.overview.state, .{ .launch_start = .defaults });
    var narrow = try rig.shown(46, 30);
    defer narrow.deinit();
    _ = try rig.overview.event(.{ .tick = test_now_s * 1000 });
    _ = try rig.settle();
    var wide = try rig.shown(140, 40);
    defer wide.deinit();
    var ctx = rig.context();
    defer {
        for (ctx.cmds.items) |command| if (command == .set_title) std.testing.allocator.free(command.set_title);
        ctx.cmds.deinit(std.testing.allocator);
    }
    try appEvent(rig.overview, &ctx, .tick);
    try std.testing.expectEqual(@as(usize, 0), Seen.now.conversations);
    try std.testing.expectEqual(true, rig.overview.root.session == null);
}

test "wide launch opens a focused prospective composer and Escape returns to overview" {
    const Scratch = struct {
        var dir: std.Io.Dir = undefined;
        var files: u8 = 0;
        fn scratch(init: std.process.Init) !std.Io.File {
            files += 1;
            return dir.createFile(init.io, &.{'a' + files}, .{ .read = true });
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = home_buffer[0..try tmp.dir.realPath(std.testing.io, &home_buffer)];
    Scratch.dir = tmp.dir;
    Scratch.files = 0;
    var ops = fake_operations;
    ops.open = openSession;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = home, .workspace = "/work", .home = home, .directory = home, .provider = "codex", .model = "gpt-6-luna" }, ops, &cancellation);
    defer rig.close();
    _ = try view.step(&rig.overview.state, .{ .launch_start = .defaults });
    const overview = rig.overview;
    overview.hooks.scratch = Scratch.scratch;
    defer {
        if (overview.app_session) |left| {
            left.frontend.?.stop();
            overview.disposeSession(left);
            overview.app_session = null;
        }
        for (overview.retired.items) |retired| overview.disposeSession(retired.left);
        overview.retired.deinit(std.testing.allocator);
        overview.retired = .empty;
    }
    var shown = try rig.shown(140, 40);
    defer shown.deinit();
    _ = try overview.event(.{ .tick = test_now_s * 1000 });
    _ = try rig.settle();
    var ctx = rig.context();
    defer {
        for (ctx.cmds.items) |command| if (command == .set_title) std.testing.allocator.free(command.set_title);
        ctx.cmds.deinit(std.testing.allocator);
    }
    try appEvent(overview, &ctx, .tick);
    rig.noteFocus(&ctx);
    try std.testing.expect(overview.state.launchPhase() == .done);
    var pending = try rig.shown(140, 40);
    defer pending.deinit();
    try std.testing.expect(std.mem.indexOf(u8, try pending.text(), "Chats  Archived") != null);
    _ = try rig.settle();
    const frontend = overview.app_session.?.frontend.?;
    try std.testing.expect(overview.root.session.?.eql(frontend.widget()));
    try std.testing.expectEqual(true, rig.last_focus.?.eql(frontend.app_input.composer.widget()));
    try std.testing.expectEqualStrings("", frontend.input.composition().bytes);
    try std.testing.expect(overview.root.listVisible());
    var split = try rig.shown(140, 40);
    defer split.deinit();
    // The sidebar is a card: its corner opens the top row and page ground, not a rule, separates it from the chat.
    const corner = split.screen.readCell(0, 0).?.char.grapheme;
    try std.testing.expect(std.mem.eql(u8, corner, "╭") or std.mem.eql(u8, corner, "+"));
    try std.testing.expectEqualStrings(" ", split.screen.readCell(Root.list_width, 0).?.char.grapheme);
    try std.testing.expect(std.mem.indexOf(u8, try split.text(), "enter open") == null);
    try std.testing.expect(try rig.press("\x1b[D") == null);
    try std.testing.expect(overview.root.input.listFocused());
    try overview.root.focusChat(&ctx);
    try std.testing.expectEqual(true, try rig.press("\x1b") == null);
    try std.testing.expectEqual(true, overview.root.session == null);
    try std.testing.expect(overview.root.listVisible());
    try overview.appNext(&ctx, try overview.event(.launch_poll));
    try std.testing.expectEqual(true, overview.root.session == null);
}

test "launch threshold follows split width and explicit resume never starts a new chat" {
    for ([_]u16{ 46, Root.split_at - 1, Root.split_at, 140 }) |width| for ([_]bool{ false, true }) |is_resume| {
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests", .open = if (is_resume) "k7m2qx".* else null }, fake_operations, &cancellation);
        defer rig.close();
        _ = try view.step(&rig.overview.state, .{ .launch_start = if (is_resume) .explicit_session else .defaults });
        var shown = try rig.shown(width, 30);
        defer shown.deinit();
        try std.testing.expectEqual(!is_resume and width >= Root.split_at, rig.overview.state.launchPhase() == .waiting);
    };
}

test "wide launch shows stopped Host recovery and failed listing" {
    const Listing = struct {
        fn read(_: *Self, _: client.Requests, _: protocol_reply.SessionListCursor, _: protocol.SessionArchiveFilter, _: *protocol_reply.SessionListPage) !?protocol_reply.ReadFailure {
            return error.ConnectionRefused;
        }
    };
    for ([_]HostRecovery.Availability{ .stopped, .unreadable }) |availability| {
        var ops = HostRecovery.operations();
        ops.list = Listing.read;
        HostRecovery.availability = availability;
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
        defer rig.close();
        _ = try view.step(&rig.overview.state, .{ .launch_start = .defaults });
        var shown = try rig.shown(140, 40);
        defer shown.deinit();
        try std.testing.expect(rig.overview.state.hidesOverview());
        _ = try rig.overview.event(.{ .tick = test_now_s * 1000 });
        _ = try rig.settle();
        var recovered = try rig.shown(140, 40);
        defer recovered.deinit();
        const text = try recovered.text();
        try std.testing.expect(std.mem.indexOf(u8, text, "Chats  Archived") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, if (availability == .stopped) "Host stopped" else "Host unreachable") != null);
        if (availability == .stopped) try std.testing.expect(std.mem.indexOf(u8, text, "start") != null);
        try std.testing.expectEqual(.done, rig.overview.state.launchPhase());
    }
}

test "SUI-43 overview rows survive chat exit animation and resize" {
    var stage: []const u8 = "setup";
    errdefer std.debug.print("repaint stage: {s}\n", .{stage});
    const Frames = struct {
        var dir: std.Io.Dir = undefined;
        var files: u8 = 0;
        const labels = [_][]const u8{ "Working row", "Finished row", "Waiting on you row", "Failed row" };
        fn scratch(init: std.process.Init) !std.Io.File {
            files += 1;
            return dir.createFile(init.io, &.{'a' + files}, .{ .read = true });
        }
        fn list(self: *Self, requests: client.Requests, cursor: protocol_reply.SessionListCursor, archive: protocol.SessionArchiveFilter, page: *protocol_reply.SessionListPage) !?protocol_reply.ReadFailure {
            const failure = try fake_operations.list(self, requests, cursor, archive, page);
            for (page.rows[0..4], labels, 0..) |*row, label, at| {
                row.label = try protocol.Bounded(100).from(label);
                const since = test_now_s - 10;
                row.work.state = switch (at) {
                    0 => .{ .working = .{ .since = since } },
                    1 => .{ .finished = .{ .since = since } },
                    2 => .{ .approval = .{ .since = since } },
                    else => .{ .failed = .{ .since = since, .code = .{}, .resets_at = null } },
                };
                row.work = fixtureSessionWork(row.work.core());
            }
            return failure;
        }
        fn paint(rig: *Rig, vx: *vaxis.Vaxis, output: *std.Io.Writer, size: vxfw.Size) !void {
            if (vx.screen.width != size.width or vx.screen.height != size.height) try vx.resize(std.testing.allocator, output, .{ .cols = size.width, .rows = size.height, .x_pixel = 0, .y_pixel = 0 });
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const surface = try rig.overview.root.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = size.width, .height = size.height }, .cell_size = .{} });
            vx.window().clear();
            try surface.render(vx.window(), rig.overview.root.overview);
            try vx.render(output);
            var text: std.Io.Writer.Allocating = .init(std.testing.allocator);
            defer text.deinit();
            for (0..size.height) |row| {
                for (0..size.width) |col| {
                    const last = vx.screen_last.readCell(@intCast(col), @intCast(row)).?;
                    const cell = vx.screen.readCell(@intCast(col), @intCast(row)).?;
                    try std.testing.expectEqualStrings(cell.char.grapheme, last.char.grapheme);
                    try text.writer.writeAll(last.char.grapheme);
                }
                try text.writer.writeByte('\n');
            }
            errdefer std.debug.print("paint cells: {s}\n", .{text.written()});
            for (labels) |label| try std.testing.expect(std.mem.indexOf(u8, text.written(), label) != null);
            try std.testing.expect(std.mem.indexOf(u8, text.written(), "Chats  Archived") != null);
            try std.testing.expect(std.mem.indexOf(u8, text.written(), "Settings") != null);
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = home_buffer[0..try tmp.dir.realPath(std.testing.io, &home_buffer)];
    Frames.dir = tmp.dir;
    Frames.files = 0;
    var ops = fake_operations;
    ops.list = Frames.list;
    ops.open = openSession;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = home, .workspace = "/work", .home = home, .directory = home, .provider = "codex", .model = "gpt-6-luna" }, ops, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    var animation_time_ms: u64 = 0;
    overview.animation_time_ms = &animation_time_ms;
    overview.hooks.scratch = Frames.scratch;
    defer {
        if (overview.app_session) |left| {
            left.frontend.?.stop();
            overview.disposeSession(left);
            overview.app_session = null;
        }
        for (overview.retired.items) |retired| overview.disposeSession(retired.left);
        overview.retired.deinit(std.testing.allocator);
        overview.retired = .empty;
    }
    Seen.now.listed = 4;
    _ = try overview.event(.{ .tick = test_now_s * 1000 });
    try std.testing.expect(try rig.settle() == null);
    overview.caps = .{};
    stage = "open";
    try std.testing.expect(try rig.press("\x1b[H\r") == null);
    try std.testing.expect(try rig.settle() == null);
    const frontend = overview.app_session.?.frontend.?;
    frontend.reading.opening.on(.{ .landed = .opening });
    frontend.pace.update(.hold);
    frontend.line.read = .{ .revision = 1, .end = 0 };
    frontend.line.folder = .{};
    try frontend.line.folder.?.set("/work");
    stage = "chat";
    var chat = try rig.shown(46, 30);
    defer chat.deinit();
    try std.testing.expect(std.mem.indexOf(u8, try chat.text(), "What shall we work on?") != null);
    stage = "escape";
    try std.testing.expect(try rig.press("\x1b") == null);
    try std.testing.expect(overview.root.session == null);
    try std.testing.expect(overview.app_session == null);
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var vx = try vaxis.init(std.testing.io, std.testing.allocator, &rig.environ, .{});
    defer vx.deinit(std.testing.allocator, &output.writer);
    vx.state.alt_screen = true;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    defer ctx.cmds.deinit(arena.allocator());
    for ([_]vxfw.Size{ .{ .width = 46, .height = 30 }, .{ .width = 140, .height = 40 }, .{ .width = 46, .height = 30 } }) |size| {
        stage = "paint";
        try Frames.paint(rig, &vx, &output.writer, size);
        var shown = try rig.shown(size.width, size.height);
        defer shown.deinit();
        const working_row: u16 = for (0..size.height) |row| {
            if (std.mem.indexOf(u8, try shown.line(@intCast(row)), "Working row") != null) break @intCast(row);
        } else return error.WorkingRowNotDrawn;
        var previous: protocol.Bounded(8) = .{};
        var changed = false;
        for (0..10) |_| {
            animation_time_ms += view.spin_interval_ms;
            try std.testing.expect(overview.wantsFrameAt(animation_time_ms));
            ctx.redraw = false;
            try overview.root.widget().handleEvent(&ctx, .tick);
            stage = "tick";
            try std.testing.expect(ctx.redraw);
            stage = "spinner paint";
            try Frames.paint(rig, &vx, &output.writer, size);
            // The mark column is column 3 inside the list card, column 4 on screen.
            const glyph = vx.screen_last.readCell(4, working_row).?.char.grapheme;
            if (previous.len != 0 and !std.mem.eql(u8, previous.slice(), glyph)) changed = true;
            try previous.set(glyph);
        }
        try std.testing.expect(changed);
    }
}

test "SUI-2 new_session_capture snapshots the selected model, workspace, permission and effort" {
    try checkAcceptedEmptyCreation();
    try checkCreationSnapshotAtActivation();
}

test "SUI-4 Settings focus navigation and retained draft" {
    const cases = [_]*const fn () anyerror!void{
        sui4SettingsEntry,
        sui4NestedKeys,
        sui4ModelKeys,
        sui4ModelFilter,
        sui4Hover,
        sui4CapturedPaste,
        sui4Pointer,
        sui4Tab,
        OverviewLines.sui4WordBounds,
        OverviewLines.sui4BottomControls,
        @import("Composer.zig").sui4InactivePrompt,
        @import("app_input.zig").sui4ChoiceFocus,
        @import("app_input.zig").sui4PasteOwnership,
        @import("app_input.zig").sui4RootRouting,
    };
    for (cases) |case| try case();
}

test "SUI-108 App overview keyboard and pointer precedence" {
    try std.testing.expectEqual(36, @import("widgets/RowInset.zig").contentWidth(40));
    try keyboardSelectionCase();
    try keyboardOriginCase();
}

/// Polls with the first roster page answered and the archived view opened while it was read;
/// the Host facts read runs, leaving the archived window and the rest of the walk queued.
fn pollIntoArchived(rig: *Rig) !void {
    const overview = rig.overview;
    // The poll reads the roster, then the Host's facts.
    try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 + view.list_interval_ms }) == null);
    try overview.dispatch(.all);
    try std.testing.expect(overview.job == .list);
    try rig.answered();
    try std.testing.expect(try overview.event(.{ .clicked = .{ .target = .archived } }) == null);
    try std.testing.expectEqual(@as(usize, 2), overview.commands.queued().len);
    try std.testing.expect(overview.commands.queued()[0] == .host);
    try std.testing.expect(overview.commands.queued()[1] == .archived);
    try std.testing.expect(try overview.complete() == null);
    try std.testing.expectEqual(@as(usize, 8), overview.state.walk.pending.items.len);
    try std.testing.expect(overview.commands.queued()[2] == .list);

    try overview.dispatch(.all);
    try std.testing.expect(overview.job == .host);
    try rig.answered();
    try std.testing.expect(try overview.complete() == null);
}

fn archivedLaterWindowCase() !void {
    const Script = struct {
        const host: [16]u8 = @splat(1);
        const old: protocol.SinceToken = .{ .instance = host, .generation = 1 };
        const through: protocol.SinceToken = .{ .instance = host, .generation = 10 };
        const archived: protocol.SinceToken = .{ .instance = host, .generation = 11 };
        const target = "b4n8wd".*;

        fn row(page: *protocol_reply.SessionListPage, index: usize, reference: []const u8) !void {
            const r = &page.rows[index];
            const target_row = std.mem.eql(u8, reference, &target);
            const staged_work: view.WorkState = if (target_row) .{ .approval = .{ .since = test_now_s - 1800 } } else .{ .idle = .{ .since = test_now_s } };
            r.* = .{ .read_version = if (std.mem.eql(u8, reference, "z00000")) archived else through, .work = fixtureSessionWork(.{ .state = staged_work, .turn = if (target_row) 7 else null, .first_action = if (target_row) 42 else null }) };
            try r.reference.set(reference);
            try r.workspace.set("/work");
            try r.model.set("gpt-5.5");
            r.end = 1;
            const admission: u64 = if (target_row) 4 else @as(u64, reference[0]) + 100;
            r.first_message = .{ .position = 1, .admission = admission, .admitted_at = test_now_s, .sender = null, .content = .{ .value = .{ .text = .{ .length = 7, .digest = @splat(0) } } } };
            r.peers.from_person_at = test_now_s;
        }

        fn bootstrap(self: *Self, requests: client.Requests, cursor: protocol_reply.SessionListCursor, filter: protocol.SessionArchiveFilter, page: *protocol_reply.SessionListPage) !?protocol_reply.ReadFailure {
            const failure = try fake_operations.list(self, requests, cursor, filter, page);
            if (page.count != 0) {
                if (page.rows[0].first_message) |*first| first.admission = 1000;
            }
            return failure;
        }

        fn list(_: *Self, _: client.Requests, cursor: protocol_reply.SessionListCursor, filter: protocol.SessionArchiveFilter, page: *protocol_reply.SessionListPage) !?protocol_reply.ReadFailure {
            try std.testing.expectEqual(protocol.SessionArchiveFilter.active, filter);
            try std.testing.expectEqualDeep(old, cursor.since.?);
            if (cursor.changed == null) {
                page.* = .{ .count = 8, .delta = .changed, .since = through, .next = .{ .since = old, .changed = .{ .through = 10, .after_reference = "h00000".* } } };
                for ([_][]const u8{ "a00000", "b4n8wd", "c00000", "d00000", "e00000", "f00000", "g00000", "h00000" }, 0..) |ref, i| try row(page, i, ref);
            } else {
                try std.testing.expectEqual(@as(u64, 10), cursor.changed.?.through);
                try std.testing.expectEqualStrings("h00000", &cursor.changed.?.after_reference);
                page.* = .{ .count = 1, .delta = .changed, .since = through, .next = null };
                try row(page, 0, "z00000");
            }
            return null;
        }

        fn window(_: *Self, _: client.Requests, asked: session_list.ArchivedWindow, page: *protocol_reply.ArchivedWindowPage) !?protocol_reply.ReadFailure {
            try std.testing.expect(asked.cursor == .head);
            const wire: protocol.ArchivedRow.Fields = .{ .reference = &target, .archive_seq = 42, .stopped_at = test_now_s, .label = "Archive target", .first = .{ .position = 1, .admission = 4, .admitted_at = 1, .sender = null, .content = .{ .value = .{ .text = .{ .length = 7, .digest = @splat(0) } } } }, .first_prefix = "A" };
            var json: [protocol.ArchivedRow.Fields.max_json_bytes]u8 = undefined;
            var out = std.Io.Writer.fixed(&json);
            try wire.writeJson(&out);
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            page.* = .{ .count = 1, .since = archived, .first = 42, .last = 42, .more_above = false, .more_below = false };
            page.rows[0] = try std.json.parseFromSliceLeaky(protocol_reply.ArchivedRowRead, arena.allocator(), out.buffered(), .{});
            return null;
        }
    };

    var cancellation: client.Cancellation = .{};
    var ops = fake_operations;
    ops.list = Script.bootstrap;
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
    defer rig.close();
    const overview = rig.overview;

    Seen.now.listed = 2;
    Seen.now.working = 2;
    try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 }) == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expectEqualDeep(Script.old, overview.state.walk.token.?);
    try std.testing.expectEqualDeep(Script.host, overview.state.read_instance.?);
    overview.ops.list = Script.list;
    overview.ops.window = Script.window;

    try pollIntoArchived(rig);

    try overview.dispatch(.all);
    try std.testing.expect(overview.job == .archived);
    try rig.answered();
    try std.testing.expectEqualDeep(Script.archived, overview.answer.archived.since);
    try std.testing.expect(try overview.complete() == null);
    try std.testing.expectEqual(view.ArchiveState.archived, overview.state.find(Script.target).?.archive_state);
    try std.testing.expectEqual(@as(?u64, 42), overview.state.find(Script.target).?.archive_seq);
    try std.testing.expectEqual(@as(usize, 1), overview.state.order.items.len);

    try overview.dispatch(.all);
    try std.testing.expect(overview.job == .list);
    try rig.answered();
    try std.testing.expectEqualDeep(Script.archived, overview.answer.page.rows[0].read_version);
    try std.testing.expect(try overview.complete() == null);
    try std.testing.expectEqualDeep(Script.through, overview.state.walk.token.?);
    try std.testing.expectEqual(view.ArchiveState.archived, overview.state.find(Script.target).?.archive_state);
    try std.testing.expectEqual(@as(?u64, 42), overview.state.find(Script.target).?.archive_seq);
    try std.testing.expectEqualDeep(Script.through, overview.state.find(Script.target).?.read_version.?);
    try std.testing.expectEqual(view.Kind.approval, std.meta.activeTag(overview.state.find(Script.target).?.state));
    try std.testing.expectEqual(@as(usize, 1), overview.state.order.items.len);
    try std.testing.expect(!overview.state.archived.reanchor);
    try std.testing.expectEqual(@as(usize, 0), view.edgeAttention(&overview.state, .below, 0, 0));
    overview.state.cursor.selected = .{ .session = Script.target };
    const stopped = try view.step(&overview.state, .{ .input = .{ .key = .{ .action = .stop } } });
    for (stopped.slice()) |effect| try std.testing.expect(effect != .stop);
    const question = try view.step(&overview.state, .{ .input = .{ .key = .{ .action = .next_question } } });
    for (question.slice()) |effect| try std.testing.expect(effect != .open);
    var frame = try rig.shown(80, 24);
    defer frame.deinit();
    const text = try frame.text();
    const name = std.mem.indexOf(u8, text, "Archive target") orelse return error.TestExpectedEqual;
    const start = if (std.mem.lastIndexOfScalar(u8, text[0..name], '\n')) |at| at + 1 else 0;
    const end = name + (std.mem.indexOfScalar(u8, text[name..], '\n') orelse text.len - name);
    try std.testing.expect(std.mem.indexOf(u8, text[start..end], "now") != null);
    try std.testing.expect(std.mem.indexOf(u8, text[start..end], "30m") == null);
}

fn archivedLaterRestoreCase() !void {
    const Script = struct {
        const host: [16]u8 = @splat(1);
        const old: protocol.SinceToken = .{ .instance = host, .generation = 1 };
        const through: protocol.SinceToken = .{ .instance = host, .generation = 10 };
        const newer: protocol.SinceToken = .{ .instance = host, .generation = 11 };
        const target = "z00000".*;
        const other = "x00000".*;

        fn row(page: *protocol_reply.SessionListPage, index: usize, reference: []const u8, version: protocol.SinceToken) !void {
            const r = &page.rows[index];
            r.* = .{ .read_version = version, .work = fixtureSessionWork(.{ .state = .{ .idle = .{ .since = test_now_s } } }) };
            try r.reference.set(reference);
            try r.workspace.set("/work");
            try r.model.set("gpt-5.5");
            r.end = 1;
            const admission: u64 = if (std.mem.eql(u8, reference, &target)) 200 else @as(u64, @intCast(index)) + 100;
            r.first_message = .{ .position = 1, .admission = admission, .admitted_at = test_now_s, .sender = null, .content = .{ .value = .{ .text = .{ .length = 7, .digest = @splat(0) } } } };
            r.peers.from_person_at = test_now_s;
        }

        fn list(_: *Self, _: client.Requests, cursor: protocol_reply.SessionListCursor, filter: protocol.SessionArchiveFilter, page: *protocol_reply.SessionListPage) !?protocol_reply.ReadFailure {
            try std.testing.expectEqual(protocol.SessionArchiveFilter.active, filter);
            try std.testing.expectEqualDeep(old, cursor.since.?);
            if (cursor.changed == null) {
                page.* = .{ .count = 8, .delta = .changed, .since = through, .next = .{ .since = old, .changed = .{ .through = 10, .after_reference = "h00000".* } } };
                for ([_][]const u8{ "a00000", "b00000", "c00000", "d00000", "e00000", "f00000", "g00000", "h00000" }, 0..) |ref, i| try row(page, i, ref, through);
            } else {
                try std.testing.expectEqual(@as(u64, 10), cursor.changed.?.through);
                try std.testing.expectEqualStrings("h00000", &cursor.changed.?.after_reference);
                page.* = .{ .count = 1, .delta = .changed, .since = through, .next = null };
                try row(page, 0, &target, newer);
            }
            return null;
        }

        fn window(_: *Self, _: client.Requests, asked: session_list.ArchivedWindow, page: *protocol_reply.ArchivedWindowPage) !?protocol_reply.ReadFailure {
            try std.testing.expect(asked.cursor == .head);
            page.* = .{ .count = 2, .since = through, .first = 42, .last = 41, .more_above = false, .more_below = false };
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            for ([_][]const u8{ &target, &other }, [_]u64{ 42, 41 }, 0..) |ref, seq, i| {
                const wire: protocol.ArchivedRow.Fields = .{ .reference = ref, .archive_seq = seq, .stopped_at = test_now_s, .label = null, .first = .{ .position = 1, .admission = if (i == 0) 200 else 500, .admitted_at = 1, .sender = null, .content = .{ .value = .{ .text = .{ .length = 7, .digest = @splat(0) } } } }, .first_prefix = "A" };
                var json: [protocol.ArchivedRow.Fields.max_json_bytes]u8 = undefined;
                var out = std.Io.Writer.fixed(&json);
                try wire.writeJson(&out);
                page.rows[i] = try std.json.parseFromSliceLeaky(protocol_reply.ArchivedRowRead, arena.allocator(), out.buffered(), .{});
            }
            return null;
        }
    };

    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests" }, fake_operations, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    Seen.now.listed = 0;
    try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 }) == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expectEqualDeep(Script.old, overview.state.walk.token.?);
    try std.testing.expectEqualDeep(Script.host, overview.state.read_instance.?);
    overview.ops.list = Script.list;
    overview.ops.window = Script.window;

    try pollIntoArchived(rig);

    try overview.dispatch(.all);
    try std.testing.expect(overview.job == .archived);
    try rig.answered();
    try std.testing.expectEqualDeep(Script.through, overview.answer.archived.since);
    try std.testing.expect(try overview.complete() == null);
    try std.testing.expectEqual(view.ArchiveState.archived, overview.state.find(Script.target).?.archive_state);
    try std.testing.expectEqual(view.ArchiveState.archived, overview.state.find(Script.other).?.archive_state);
    try std.testing.expectEqual(@as(usize, 2), overview.state.order.items.len);

    try overview.dispatch(.all);
    try std.testing.expect(overview.job == .list);
    try rig.answered();
    try std.testing.expectEqualDeep(Script.through, overview.answer.page.since);
    try std.testing.expectEqualDeep(Script.newer, overview.answer.page.rows[0].read_version);
    try std.testing.expectEqualStrings(&Script.target, overview.answer.page.rows[0].reference.slice());
    try std.testing.expect(try overview.complete() == null);
    try std.testing.expectEqualDeep(Script.through, overview.state.walk.token.?);
    try std.testing.expectEqual(view.ArchiveState.active, overview.state.find(Script.target).?.archive_state);
    try std.testing.expectEqual(@as(?u64, null), overview.state.find(Script.target).?.archive_seq);
    try std.testing.expectEqual(view.ArchiveState.archived, overview.state.find(Script.other).?.archive_state);
    try std.testing.expectEqual(@as(?u64, 41), overview.state.find(Script.other).?.archive_seq);
    try std.testing.expectEqual(@as(usize, 1), overview.state.order.items.len);
    try std.testing.expect(!overview.state.archived.reanchor);
}

test "SUI-138 Archived membership respects observed Host order" {
    try archivedLaterWindowCase();
    try archivedLaterRestoreCase();
}

test "overview search routes input, targets and invalidates closed requests" {
    const rig = try openListed();
    defer rig.close();
    const overview = rig.overview;
    const chat: vxfw.Text = .{ .text = "Chat" };
    overview.root.session = chat.widget();
    overview.root.input.area = .main;
    {
        var frame = try rig.shown(140, 24);
        defer frame.deinit();
    }
    try std.testing.expect(try rig.press("\x13needle") == null);
    try std.testing.expect(overview.search.presentation() != null);
    try std.testing.expect(overview.root.input.listFocused());
    try std.testing.expectEqualStrings("needle", overview.search.presentation().?.query);
    try std.testing.expect(try rig.press("\x1b[DX") == null);
    try std.testing.expectEqualStrings("needlXe", overview.search.presentation().?.query);
    try std.testing.expect(try rig.press("\x7f") == null);
    try std.testing.expectEqualStrings("needle", overview.search.presentation().?.query);
    const pending = overview.takeSearchWork().?;
    try std.testing.expectEqualStrings("needle", pending.request.start.slice());
    const first: overview_search.Row = .{ .target = .{ .session = "aaaaaa".*, .position = 3, .ordinal = 1 }, .label = null, .snippet = try overview_search.Snippet.from("needle"), .archived = false };
    const second: overview_search.Row = .{ .target = .{ .session = "bbbbbb".*, .position = 9, .ordinal = 0 }, .label = null, .snippet = try overview_search.Snippet.from("needle"), .archived = true };
    try std.testing.expect(overview.acceptSearchPage(pending.generation, .{ .rows = &.{}, .next = try overview_search.Cursor.from("empty"), .catching_up = false }));
    try std.testing.expectEqualStrings("empty", overview.takeSearchWork().?.request.next.slice());
    try std.testing.expect(overview.acceptSearchPage(pending.generation, .{ .rows = &.{ first, second }, .next = try overview_search.Cursor.from("more"), .catching_up = false }));
    try std.testing.expect(overview.takeSearchWork() == null);
    try std.testing.expect(try rig.press("\x1b[B") == null);
    try std.testing.expectEqualDeep(second.target, overview.takeSearchTarget().?);
    try std.testing.expectEqualStrings("more", overview.takeSearchWork().?.request.next.slice());
    try std.testing.expect(try rig.press("\r") == null);
    try std.testing.expectEqualDeep(second.target, overview.takeSearchTarget().?);
    try std.testing.expect(try rig.press("\x1b") == null);
    try std.testing.expect(overview.search.presentation() == null);
    try std.testing.expect(overview.root.input.mainFocused());
    try std.testing.expect(overview.root.session != null);
    try std.testing.expect(try rig.press("\x13n") == null);
    const newer = overview.takeSearchWork().?;
    try std.testing.expect(newer.generation != pending.generation);
    try std.testing.expect(!overview.acceptSearchPage(pending.generation, .{ .rows = &.{first}, .next = null, .catching_up = false }));
    overview.root.input.area = .main;
    {
        var frame = try rig.shown(46, 24);
        defer frame.deinit();
    }
    try std.testing.expect(try rig.press("\x1b") == null);
    try std.testing.expect(overview.search.presentation() == null);
    try std.testing.expect(overview.root.session != null);
}

test "overview search box shows the terminal cursor at the caret and its hint once" {
    for ([_]u16{ 46, 140 }) |width| {
        const rig = try openListed();
        defer rig.close();
        {
            var frame = try rig.shown(width, 24);
            defer frame.deinit();
        }
        try std.testing.expect(try rig.press("\x13") == null);
        {
            var frame = try rig.shownTo(width, 24, rig.last_focus.?);
            defer frame.deinit();
            const all = try frame.text();
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, all, overview_search.placeholder));
            const caret = frame.cursor().?;
            try std.testing.expect(std.mem.indexOf(u8, try frame.line(caret.row), overview_search.placeholder) != null);
        }
        try std.testing.expect(try rig.press("one two\x1b[1;3D") == null);
        var frame = try rig.shownTo(width, 24, rig.last_focus.?);
        defer frame.deinit();
        const caret = frame.cursor().?;
        const line = try frame.line(caret.row);
        const at = std.mem.indexOf(u8, line, "one two").?;
        try std.testing.expectEqual(@as(u16, @intCast(try std.unicode.utf8CountCodepoints(line[0..at]) + "one ".len)), caret.col);
        try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, try frame.text(), overview_search.placeholder));
    }
}

test "overview search lists a chat found by its name first, its matched word bold and \"Chat name\" under it" {
    for ([_]u16{ 46, 140 }) |width| {
        const rig = try openListed();
        defer rig.close();
        const overview = rig.overview;
        {
            var frame = try rig.shown(width, 24);
            defer frame.deinit();
        }
        try std.testing.expect(try rig.press("\x13schema") == null);
        const pending = overview.takeSearchWork().?;
        const name: overview_search.Row = .{ .target = .{ .session = "aaaaaa".*, .position = 7, .ordinal = 0 }, .label = try overview_search.Label.from("Schema cleanup"), .snippet = try overview_search.Snippet.from("Schema cleanup"), .highlight = .{ .offset = 0, .length = 6 }, .kind = .label, .archived = false };
        const said: overview_search.Row = .{ .target = .{ .session = "bbbbbb".*, .position = 3, .ordinal = 0 }, .label = try overview_search.Label.from("Fix login"), .snippet = try overview_search.Snippet.from("check the schema"), .highlight = .{ .offset = 10, .length = 6 }, .archived = false };
        try std.testing.expect(overview.acceptSearchPage(pending.generation, .{ .rows = &.{ name, said }, .next = null, .catching_up = false }));
        var frame = try rig.shown(width, 24);
        defer frame.deinit();
        const all = try frame.text();
        const named = std.mem.indexOf(u8, all, "Schema cleanup").?;
        const under = std.mem.indexOf(u8, all, "Chat name").?;
        const other = std.mem.indexOf(u8, all, "Fix login").?;
        try std.testing.expect(named < under and under < other);
        try std.testing.expect(std.mem.indexOf(u8, all, "User · check the schema") != null);
        var row: u16 = 0;
        while (std.mem.indexOf(u8, try frame.line(row), "Schema cleanup") == null) row += 1;
        const line = try frame.line(row);
        const col: u16 = @intCast(try std.unicode.utf8CountCodepoints(line[0..std.mem.indexOf(u8, line, "Schema").?]));
        try std.testing.expect(frame.screen.readCell(col, row).?.style.bold);
        try std.testing.expect(!frame.screen.readCell(col + @as(u16, "Schema ".len), row).?.style.bold);
    }
}

test "overview search edits its query with the chat box's keys" {
    const cases = [_]struct { typed: []const u8, query: []const u8, cursor: usize }{
        .{ .typed = "first second\x1b\x7fZ", .query = "first Z", .cursor = 7 },
        .{ .typed = "one two\x1b[1;3DX", .query = "one Xtwo", .cursor = 5 },
        .{ .typed = "one two\x1bbY\x1bfZ", .query = "one YtwoZ", .cursor = 9 },
        .{ .typed = "one two\x17", .query = "one ", .cursor = 4 },
        .{ .typed = "one two\x01\x0b", .query = "", .cursor = 0 },
        .{ .typed = "one two\x15", .query = "", .cursor = 0 },
        .{ .typed = "ab\x1b[D\x1b[3~", .query = "a", .cursor = 1 },
        .{ .typed = "\x1b[200~pasted\nline\x1b[201~", .query = "pasted line", .cursor = 11 },
    };
    for (cases) |case| {
        errdefer std.debug.print("typed {s}\n", .{case.typed});
        const rig = try openListed();
        defer rig.close();
        {
            var frame = try rig.shown(140, 24);
            defer frame.deinit();
        }
        try std.testing.expect(try rig.press("\x13") == null);
        try std.testing.expect(try rig.press(case.typed) == null);
        const shown = rig.overview.search.presentation().?;
        try std.testing.expectEqualStrings(case.query, shown.query);
        try std.testing.expectEqual(case.cursor, shown.cursor);
        if (case.query.len != 0) try std.testing.expectEqualStrings(case.query, rig.overview.takeSearchWork().?.request.start.slice());
    }
}

fn cellOf(frame: *Shown, grapheme: []const u8) ?struct { col: u16, row: u16 } {
    for (0..frame.screen.height) |row| for (0..frame.screen.width) |col| {
        const cell = frame.screen.readCell(@intCast(col), @intCast(row)) orelse continue;
        if (std.mem.eql(u8, cell.char.grapheme, grapheme)) return .{ .col = @intCast(col), .row = @intCast(row) };
    };
    return null;
}

test "search opens and closes by its button, Ctrl-S and Esc, from the list and from a chat" {
    const Leave = enum { button, escape };
    const Enter = enum { button, ctrl_s };
    for ([_]u16{ 46, 140 }) |width| for ([_]bool{ false, true }) |chat_open| for ([_]Leave{ .button, .escape }) |leave| for ([_]Enter{ .button, .ctrl_s }) |enter| {
        errdefer std.debug.print("width={d} chat={} enter={s} leave={s}\n", .{ width, chat_open, @tagName(enter), @tagName(leave) });
        const rig = try openListed();
        defer rig.close();
        const chat: vxfw.Text = .{ .text = "Chat" };
        if (chat_open) {
            rig.overview.root.session = chat.widget();
            rig.overview.root.input.area = .main;
        }
        var start = try rig.shown(width, 24);
        // A narrow screen shows only the open chat, so its button is not on screen; Ctrl-S still opens search.
        const hidden = chat_open and width < Root.split_at;
        const button = cellOf(&start, "⌕");
        start.deinit();
        try std.testing.expectEqual(hidden, button == null);
        if (hidden and enter == .button) continue;
        switch (enter) {
            .button => try std.testing.expect(try rig.click(button.?.col, button.?.row, width, 24) == null),
            .ctrl_s => try std.testing.expect(try rig.press("\x13") == null),
        }
        try std.testing.expect(rig.overview.search.presentation() != null);
        try std.testing.expect(rig.overview.root.input.listFocused());
        var open = try rig.shown(width, 24);
        const close = cellOf(&open, "✕") orelse return error.NoCloseButton;
        open.deinit();
        if (button) |at| try std.testing.expectEqual(at, close);
        switch (leave) {
            .button => try std.testing.expect(try rig.click(close.col, close.row, width, 24) == null),
            .escape => try std.testing.expect(try rig.press("\x1b") == null),
        }
        try std.testing.expect(rig.overview.search.presentation() == null);
        var closed = try rig.shown(width, 24);
        defer closed.deinit();
        // Leaving search returns a narrow screen to the chat it came from.
        try std.testing.expectEqual(hidden, cellOf(&closed, "⌕") == null);
    };
}

test "Option-S no longer opens search: only the listed Ctrl-S does" {
    const rig = try openListed();
    defer rig.close();
    {
        var frame = try rig.shown(140, 24);
        defer frame.deinit();
    }
    _ = try rig.press("\x1bs");
    try std.testing.expect(rig.overview.search.presentation() == null);
    for (keymap.list) |row| if (std.mem.eql(u8, row.key, "ctrl+s")) return try std.testing.expectEqualStrings("search chats", row.meaning);
    return error.SearchKeyNotListed;
}

test "overview search never acts on the hidden roster selection" {
    for ([_]u16{ 46, 140 }) |width| for ([_]bool{ false, true }) |archived| for ([_]enum { idle, loading, empty, populated }{ .idle, .loading, .empty, .populated }) |phase| for ([_][]const u8{ "\x18", "\x0e", "\x0f", "\x1bb" }) |chord| {
        const rig = try openListed();
        defer rig.close();
        const overview = rig.overview;
        const selected = overview.state.cursor.selected.session;
        for (overview.state.rows.items) |*row| if (std.mem.eql(u8, &row.reference, &selected)) {
            row.archive_state = if (archived) .archived else .active;
            break;
        };
        {
            var frame = try rig.shown(width, 30);
            defer frame.deinit();
        }
        try std.testing.expect(try rig.press("\x13") == null);
        if (phase != .idle) try std.testing.expect(try rig.press("needle") == null);
        if (phase == .empty or phase == .populated) {
            const request = overview.takeSearchWork().?;
            const row: overview_search.Row = .{ .target = .{ .session = "aaaaaa".*, .position = 3, .ordinal = 0 }, .label = null, .snippet = try overview_search.Snippet.from("needle"), .archived = false };
            const rows: []const overview_search.Row = if (phase == .empty) &.{} else &.{row};
            try std.testing.expect(overview.acceptSearchPage(request.generation, .{ .rows = rows, .next = null, .catching_up = false }));
        }
        const before = overview.state.cursor.selected;
        const notice = overview.state.notice;
        const requests = overview.state.request_count;
        try std.testing.expect(try rig.press(chord) == null);
        try std.testing.expect(try rig.settle() == null);
        try std.testing.expectEqual(@as(usize, 0), Seen.now.archives);
        try std.testing.expectEqual(@as(usize, 0), Seen.now.stops);
        try std.testing.expectEqual(requests, overview.state.request_count);
        try std.testing.expectEqualDeep(before, overview.state.cursor.selected);
        try std.testing.expectEqualDeep(notice, overview.state.notice);
        try std.testing.expectEqualStrings(if (phase == .idle) "" else "needle", overview.search.presentation().?.query);
    };
}

test "overview search leaves focus traversal and Ctrl-C to the app" {
    for ([_]u16{ 46, 140 }) |width| {
        const rig = try openListed();
        defer rig.close();
        {
            var frame = try rig.shown(width, 30);
            defer frame.deinit();
        }
        try std.testing.expect(try rig.press("\x13needle") == null);
        {
            var frame = try rig.shown(width, 30);
            defer frame.deinit();
        }
        try std.testing.expect(rig.overview.root.input.listFocused());
        try std.testing.expect(try rig.press("\t") == null);
        try std.testing.expect(!rig.overview.root.input.listFocused());
        try std.testing.expectEqualStrings("needle", rig.overview.search.presentation().?.query);
        try std.testing.expect(try rig.press("\x13") == null);
        try std.testing.expect(rig.overview.root.input.listFocused());
        try std.testing.expectEqual(@as(?Ending, .overview), try rig.press("\x03"));
    }
}

test "search opens exact Activity and preserves a prospective composer" {
    for ([_]u16{ 46, 140 }) |width| {
        const fixture = try EmptySessionOwner.create();
        defer fixture.destroy();
        const reference = try fixture.resumeHistoricalEmpty();
        try fixture.leave();
        const rig = fixture.rig;
        const overview = rig.overview;
        try std.testing.expect(try rig.clickNewSession(width, 30) == null);
        try std.testing.expect(try rig.settle() == null);
        const draft = fixture.frontend();
        try std.testing.expect(draft.isDraft());
        _ = draft.input.append("unsent draft");
        draft.input.editor().setCursor(4);
        {
            var shown = try rig.shown(width, 30);
            defer shown.deinit();
        }
        try std.testing.expect(try rig.press("\x13needle") == null);
        const pending = overview.takeSearchWork().?;
        const target: overview_search.Target = .{ .session = reference, .position = 17, .ordinal = 2 };
        const row: overview_search.Row = .{ .target = target, .label = null, .snippet = try overview_search.Snippet.from("needle"), .archived = false };
        try std.testing.expect(overview.acceptSearchPage(pending.generation, .{ .rows = &.{row}, .next = null, .catching_up = false }));
        try std.testing.expect(try rig.press("\r") == null);
        {
            var ctx = rig.context();
            defer ctx.cmds.deinit(std.testing.allocator);
            try overview.pumpSearch(&ctx);
            try std.testing.expect(!ctx.quit);
        }
        const opened = fixture.frontend();
        try std.testing.expect(!opened.isDraft());
        try std.testing.expectEqualStrings(&reference, opened.session);
        try std.testing.expectEqualDeep(@as(?@import("feed_window.zig").Key, .{ .position = target.position, .ordinal = target.ordinal }), opened.asks.reveal.queued);
        try std.testing.expectEqualStrings("unsent draft", overview.prospect.?.input.snapshot.bytes);
        try std.testing.expectEqual(@as(usize, 4), overview.prospect.?.input.snapshot.cursor);
        try std.testing.expect(try rig.press("\x1b") == null);
        try fixture.leave();
        try std.testing.expect(try rig.clickNewSession(width, 30) == null);
        try std.testing.expect(try rig.settle() == null);
        try std.testing.expect(fixture.frontend().isDraft());
        try std.testing.expectEqualStrings("unsent draft", fixture.frontend().input.composition().bytes);
        try std.testing.expectEqual(@as(usize, 4), fixture.frontend().input.composition().cursor);
    }
}

test "Left from a chat archived while open lands on a list row" {
    const Files = struct {
        var dir: std.Io.Dir = undefined;
        var count: u8 = 0;
        var archived = false;
        fn scratch(init: std.process.Init) !std.Io.File {
            count += 1;
            return dir.createFile(init.io, &.{'a' + count}, .{ .read = true });
        }
        fn list(self: *Self, requests: client.Requests, cursor: protocol_reply.SessionListCursor, archive: protocol.SessionArchiveFilter, page: *protocol_reply.SessionListPage) !?protocol_reply.ReadFailure {
            const failure = try fake_operations.list(self, requests, cursor, archive, page);
            if (archived) {
                page.rows[0].archive_state = .archived;
                page.rows[0].archive_seq = 5;
            }
            return failure;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = path[0..try tmp.dir.realPath(std.testing.io, &path)];
    Files.dir = tmp.dir;
    Files.count = 0;
    Files.archived = false;
    var ops = fake_operations;
    ops.open = openSession;
    ops.list = Files.list;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = home, .workspace = "/work", .home = home, .directory = home, .provider = "codex", .model = "gpt-5.5" }, ops, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    overview.hooks.scratch = Files.scratch;
    Seen.now.listed = listed_references.len;
    try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 }) == null);
    try std.testing.expect(try rig.settle() == null);
    const open = listed_references[0][0..6].*;
    try std.testing.expect(try rig.next(.{ .open = .{ .reference = open } }) == null);
    defer {
        if (overview.app_session) |left| {
            left.frontend.?.stop();
            overview.disposeSession(left);
            overview.app_session = null;
        }
    }
    try std.testing.expect(try rig.settle() == null);
    overview.app_session.?.frontend.?.reading.opening.on(.{ .landed = .opening });
    overview.state.cursor.selected = .{ .session = open };
    var shown = try rig.shown(140, 30);
    shown.deinit();

    try archiveChat(rig, open);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expectEqualStrings(&open, &Seen.now.archive_session);
    Files.archived = true;
    try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 + view.list_interval_ms }) == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expectEqualStrings(&open, &overview.opened);
    try std.testing.expect(overview.state.cursor.selected == .none);

    try std.testing.expect(!overview.root.input.listFocused());
    try std.testing.expect(try rig.press("\x1b[D") == null);
    try std.testing.expect(overview.root.input.listFocused());
    try std.testing.expectEqual(view.Selection{ .session = shownRow(rig, 0) }, overview.state.cursor.selected);
    try std.testing.expect(view.Lines.highlighted(&overview.state, true) != null);
}
