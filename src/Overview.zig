const timing = @import("profile.zig");
const std = @import("std");
const glyphs = @import("widgets/glyphs.zig");
const terminal = @import("terminal.zig");
const disclosure = @import("widgets/disclosure.zig");
const Caps = terminal.Caps;
const provider_route = @import("provider_route.zig");
const tui_settle = @import("tui_settle.zig");
const session_list = @import("session_list.zig");
const model_catalog = @import("model_catalog.zig");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const TerminalApp = @import("TerminalApp.zig");
const Root = @import("Root.zig");
const app_input = @import("app_input.zig");
const AppSettings = @import("app_settings.zig");
const connection_editor = @import("connection_edit_job.zig");
const chatgpt_plan_login = @import("chatgpt_plan_login.zig");
const Receipts = @import("connection_receipts.zig");
const SavedConnections = @import("host_start.zig").SavedConnections;
const ConnectionChange = @import("host_start.zig").ConnectionChange;
const ConnectionName = @import("connection_name.zig").Name;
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
const SessionRows = @import("overview_rows.zig");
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
const ListWalk = @import("list_walk.zig");
const overview_search = @import("overview_search.zig");
const tui_keys = @import("tui_keys.zig");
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
const DiagramRuntime = @import("DiagramRuntime.zig");
const Diagrams = @import("diagram_feed.zig").Diagrams;
const SessionFrontend = @import("SessionFrontend.zig");
const session_reads = @import("session_reads.zig");
const SessionInput = @import("SessionInput.zig");
const SessionScreen = @import("SessionScreen.zig");
const session_id = @import("session_id.zig");
const Follow = @import("session_follow.zig").Follow;
const TerminalText = @import("TerminalText.zig");
const resume_notice = @import("resume_notice.zig");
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

pub const Options = @import("overview_options.zig");

pub const Relaunch = struct {
    executable: []const u8,
    handoff: []const u8,
    fallback: ?Fallback,

    pub const Fallback = struct {
        receipt: []const u8,
        open: ?view.Reference,
    };

    pub fn deinit(self: Relaunch, gpa: std.mem.Allocator) void {
        gpa.free(self.executable);
        gpa.free(self.handoff);
        if (self.fallback) |fallback| gpa.free(fallback.receipt);
    }

    pub fn writeFallback(self: Relaunch, store: []const u8) void {
        const fallback = self.fallback orelse return;
        _ = stderr.writeReceipt(fallback.receipt);
        TerminalApp.detached(store, if (fallback.open) |*id| id else null, null);
    }
};

pub const Hooks = struct {
    scratch: *const fn (std.process.Init) anyerror!std.Io.File,
    command: SessionFrontend.Command,
    configure: ?session_reads.Configure = null,
    requests: SessionFrontend.Requests,
    status: SessionFrontend.Status,
    confirm: *const fn (std.process.Init, client.ReadContext, []const u8, []const u8) anyerror!void,
    transport_failure: *const fn (std.Io, []const u8, anyerror) anyerror,
    activate: ?SignIn.Activate = null,
    ready: SignIn.Ready,
    start_host: *const fn (std.process.Init, []const u8) HostLaunch,
};

pub const HostLaunch = host_facts.Launch;

pub const HostRead = struct {
    observation: host_facts.Observation = .unavailable,
    memory: ?view.Memory = null,
    connections: ?AppSettings.ConnectionsSnapshot = null,
};

const Refresh = @import("model_refresh_state.zig");
const ModelWork = union(enum) { list: model_list.Read, resolve: model_picker.Lookup, refresh: Refresh.Work };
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
    open: *const fn (*Self, *vxfw.EventContext) anyerror!void,
    dial: *const fn (*Self, client.Requests, ?*const [16]u8) anyerror!Dialed = refuseLine,
    restart: *const fn (*Self, client.Requests) anyerror!Restarted = unavailableRestart,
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

pub const client_operations: Operations = .{ .host = hostFacts, .start_host = startHost, .list = listPage, .window = windowPage, .first_line = firstLine, .stop = stopSession, .stop_action = stopAction, .archive = archiveSession, .pin = pinSession, .models = listModels, .open = openSession, .dial = dialLine, .restart = restartStore, .restore_settings = restoreSettings };

pub const Left = struct {
    diagrams: ?*Diagrams = null,
    session: view.Reference,
    frontend: ?*SessionFrontend,
    files: ?SessionFrontend.Files,
    ended: anyerror!SessionFrontend.Outcome,
};

pub const Reply = @import("mutation_reply.zig");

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

const Prospect = struct {
    creation: SessionFrontend.FirstCreation,
    input: @import("session_drafts.zig").Draft,

    fn empty(self: *const Prospect) bool {
        return self.input.snapshot.bytes.len == 0 and self.input.images.slice().len == 0 and self.input.snapshot.rejected == null;
    }
};

const Job = union(enum) {
    host: ?host_link.Ticket,
    start_host: struct { restore: bool = false },
    dial: host_link.Dial,
    list,
    archived: view.ArchivedRead,
    lines: view.Reads,
    stop: view.Reference,
    stop_action: view.ActionStop,
    archive: view.ArchiveRequest,
    pin: view.PinRequest,
    models: ModelWork,
    defaults: DefaultsEdit,
    mcp: []const u8,
    saved_connections,
    connection_detail: AppSettings.DetailRequest,
    connection_check: struct { ticket: u64, request: *connection_editor.Request },
    connection_edit: struct { request: *connection_editor.Request, kind: std.meta.Tag(ConnectionChange), receipt: Receipts.Reservation },
    sign_out: AppSettings.SignOutTarget,
    restart,

    pub fn coalesce(queued: *Job, later: Job) void {
        switch (later) {
            .host => |ticket| if (ticket) |value| {
                queued.host = value;
            },
            .restart => {},
            else => unreachable,
        }
    }

    fn deinit(self: Job, gpa: std.mem.Allocator) void {
        switch (self) {
            .mcp => |command| gpa.free(command),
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
    list: struct { walk: ListWalk, batch: ListWalk.Batch, fetched: protocol_reply.SessionListPage },
    archived: protocol_reply.ArchivedWindowPage,
    lines: [view.max_first_line_reads]Line,
    reply: Reply,
    menu: struct { value: model_picker.Menu },
    model_refresh: client.ModelRefreshReply,
    defaults: preferences.Values,
    mcp: []const u8,
    saved_connections: ?SavedConnections,
    connection_detail: AppSettings.DetailRead,
    connection_check: AppSettings.DraftCheckOutcome,
    connection_edit: struct { result: connection_editor.Result, saved: ?SavedConnections },
    signed_out: chatgpt_plan_login.Ended,
    restarted: Restarted,

    fn deinit(self: *Answer, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .list => |*list| list.batch.deinit(),
            .mcp => |reply| gpa.free(reply),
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

const Commands = @import("command_queue.zig").Queue(Job, 11 + view.max_requests, .{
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
    .restart = .{ .class = .mutation, .saves = true, .coalesces = true },
    .mcp = .{ .class = .mutation, .saves = true },
    .saved_connections = .{ .class = .read },
    .connection_detail = .{ .class = .read },
    .connection_check = .{ .class = .read },
    .connection_edit = .{ .class = .mutation, .saves = true },
    .sign_out = .{ .class = .mutation, .saves = true },
});

const Line = @import("first_line_answer.zig");

const Confirmation = struct {
    const Input = struct {
        init: std.process.Init,
        store: []const u8,
        reference: view.Reference,
        confirm: @FieldType(Hooks, "confirm"),

        fn run(raw: *anyopaque, task: *ClientTask) !void {
            const input: *const Input = @ptrCast(@alignCast(raw));
            try input.confirm(input.init, task.readContext(), input.store, &input.reference);
        }
    };

    task: ClientTask = .{},
    input: Input = undefined,

    fn start(self: *Confirmation, init: std.process.Init, store: []const u8, confirm: @FieldType(Hooks, "confirm"), reference: view.Reference) !void {
        self.input = .{ .init = init, .store = try init.gpa.dupe(u8, store), .confirm = confirm, .reference = reference };
        errdefer init.gpa.free(self.input.store);
        try self.task.start(init.io, &self.input, Input.run);
    }

    fn join(self: *Confirmation) view.Opening.Result {
        const joined = self.task.joinRead();
        self.input.init.gpa.free(self.input.store);
        return .from(joined.outcome, self.task.result.failure_origin == .host_transport);
    }
};

const Signals = struct {
    var cancellation: client.Cancellation = .{};
};

init: std.process.Init,
options: Options,
signed_in_store: protocol.Bounded(protocol.max_store_bytes) = .{},
connection_failures: Receipts = .{},
hooks: Hooks,
ops: Operations,
state: view.State,
storage: *view.Storage,
models_menu: model_picker.Menu = .{},
search: overview_search.Search = .{},
search_editor: @import("DraftEditor.zig") = .init(&.{}),
search_bytes: [@typeInfo(@FieldType(overview_search.Query, "bytes")).array.len]u8 = undefined,
search_worker: ?SearchWorker = null,
restarted: ?@import("host_activation.zig").Category = null,
restart_words: protocol.Bounded(64) = .{},
caps: Caps,
attention: *TerminalApp.Attention = undefined,
clipboard: @import("Clipboard.zig") = .{},
thumbnails: @import("composer_thumbnails.zig") = .{},
diagram_runtime: ?*DiagramRuntime = null,
images: @import("overview_images.zig") = .{},
root: Root = undefined,
sign_in: SignIn = .{},
app_screen: AppScreen.Overview = undefined,
app_sessions: GroupedList = .{},
app_selection: GroupedList = .{},
app_new_session: OverviewLines.SessionControls = undefined,
session_drafts: @import("session_drafts.zig").Drafts = .{},
prospect: ?Prospect = null,
app_settings_line: OverviewLines.Settings = undefined,
app_header: OverviewLines.Header = undefined,
frames: @import("overview_frames.zig") = .{},
app_host_hover: Hover = .{},
session_screen: *SessionScreen = undefined,
app_session: ?Left = null,
reader_wake: vxfw.App.Wake = .{},
confirmation: Confirmation = .{},
follow: Follow = .{},
visits: @import("chat_open.zig").Visits = .{},
retired: std.ArrayList(struct { left: Left, frame: u64 }) = .empty,
interrupted: *client.Cancellation,
worker: ClientTask = .{},
upgrade_job: UpgradeJob = .{},
release_watch: ReleaseWatch = .{},
host_process: @import("host_pid.zig") = .{},
memory_override: ?view.Memory,
host: host_facts.HostFacts = .{},
connections_seen: ?AppSettings.ConnectionsSnapshot = null,
line: ?line_client.Line = null,
line_ticket: ?host_link.Ticket = null,
line_lost: ?host_link.Ticket = null,
kept: @import("upgrade_kept.zig") = .{},
title: session_chrome.Title = .{},
commands: Commands = .{},
job: Job = .list,
answer: Answer = .none,
walk: ListWalk = .{},
scratch: ?std.Io.File = null,

opened: view.Reference = @splat(0),
opening_notice: ?@import("marks.zig").Say = null,
started: ?view.Reference = null,
initial_next: ?Next = null,
initial_chat: ?WindowView.Chat = null,
prepared_relaunch: ?Relaunch = null,

const WindowView = @import("relaunch_window.zig");

test "upgrade window restores preferred width and independent list intent without replacing a parked draft" {
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests" }, fake_operations, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    overview.root.restoreWidth(57);
    overview.root.input = .{ .area = .list, .field = .feed };
    const window = overview.saveWindow(std.testing.allocator, .{ .session = "aaaaaa".*, .frontend = null, .files = null, .ended = .detached });
    defer std.testing.allocator.free(window.bytes);
    overview.root.restoreWidth(Root.list_width);
    const payload: handoff.Payload = .{
        .v = 1,
        .store = "/store",
        .open = "aaaaaa",
        .overview = .{ .bytes = "", .cursor = 0 },
        .drafts = &.{.{ .id = "bbbbbb", .snapshot = .{ .bytes = "aβ", .cursor = 1 } }},
        .line = "",
        .window = window,
    };
    overview.options.restoration = &payload;
    try overview.restoreRelaunch();
    try std.testing.expectEqual(57, overview.root.preferredWidth());
    try std.testing.expectEqualDeep(app_input.WindowFocus{ .list = true, .feed = true }, overview.initial_chat.?.focus);
    overview.root.restoreWidth(48);
    for ([_][]const u8{ "{", "{\"version\":2,\"overview\":{},\"width\":59,\"chat\":null}" }) |bad| {
        overview.restoreWindow(.{ .bytes = bad });
        try std.testing.expectEqual(48, overview.root.preferredWidth());
    }
    var drafts = overview.session_drafts.iterator();
    const entry = drafts.next().?;
    try std.testing.expectEqualStrings("aβ", entry.snapshot.bytes);
    try std.testing.expectEqual(1, entry.snapshot.cursor);
}

test "a relaunch that had the new-chat composer open reopens it" {
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests" }, fake_operations, &cancellation);
    defer rig.close();
    const payload: handoff.Payload = .{ .v = 3, .store = "/store", .overview = .{ .bytes = "", .cursor = 0 }, .drafts = &.{}, .line = "", .prospect = .{
        .active = true,
        .connection = "codex",
        .model = "gpt-6-luna",
        .effort = null,
        .workspace = "/work",
        .preferred_effort = null,
        .permission = null,
        .snapshot = .{ .bytes = "hi", .cursor = 2 },
    } };
    rig.overview.options.restoration = &payload;
    try rig.overview.restoreRelaunch();
    try rig.overview.prepareLaunch(.restoring);
    try std.testing.expect(rig.overview.prospect != null);
    const next = rig.overview.initial_next;
    try std.testing.expect(next != null and next.? == .compose and next.?.compose == .kept);
}

pub fn run(init: std.process.Init, options: Options, hooks: Hooks) !?Relaunch {
    const self = try create(init, options, hooks, client_operations, &Signals.cancellation);
    defer self.destroy();
    self.openImageStore();
    try self.restoreRelaunch();
    const screen = try @import("heap_unfilled.zig").createUnfilled(init.gpa, SessionScreen);
    defer init.gpa.destroy(screen);
    const prepared: anyerror!void = prepare: {
        self.scratch = hooks.scratch(init) catch |err| break :prepare err;
        self.initScreen(screen) catch |err| break :prepare err;
        self.caps.measuredAt(screen.vx.caps.unicode);
    };
    prepared catch |err| return self.failed(err, options.open);
    defer screen.deinit();
    self.session_screen = screen;
    Signals.cancellation.stopped.store(false, .release);
    var app: TerminalApp = undefined;
    self.attention = app.init(init.io, init.environ_map) catch |err| return self.failed(err, self.options.open);
    self.clipboard.out = self.attention.out;
    self.diagram_runtime = DiagramRuntime.create(init, self.attention.images(), &self.thumbnails, hooks.scratch, .{ .context = &self.reader_wake, .notify = notifyReader });
    const ended = startup: {
        self.prepareLaunch(options.launchIntent()) catch |err| break :startup @as(anyerror!void, err);
        _ = self.takeHostRead(self.ops.host(self), null) catch |err| break :startup @as(anyerror!void, err);
        break :startup app.run(self.root.widget(), .{
            .wake = .{ .signal = &self.reader_wake, .userdata = self, .callback = appReaderWake },
            .clipboard = SessionFrontend.clipboard_options,
        }, .{ .context = self, .release = releaseForEditor, .edit = editSettings, .restore = restoreAfterEditor });
    };
    self.stopApp();
    DiagramRuntime.destroy(self.diagram_runtime, init.gpa);
    self.diagram_runtime = null;
    if (app.app != null) self.clearTerminal();
    return self.finishApp(app.deinit(ended));
}

fn prepareLaunch(self: *Self, intent: view.LaunchIntent) !void {
    if (try self.event(.{ .launch_start = intent })) |next| self.initial_next = next;
}

fn notifyReader(raw: *anyopaque, io: std.Io) void {
    const wake: *vxfw.App.Wake = @ptrCast(@alignCast(raw));
    wake.notify(io);
}

fn reportSettled(raw: *anyopaque, fence: u16) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    try self.attention.settled(fence);
}

fn explainSettle(raw: *anyopaque, explanation: tui_settle.Explanation) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    try self.attention.held(explanation);
}

fn appReaderWake(raw: *anyopaque, ctx: *vxfw.EventContext) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    self.refreshCapabilities(ctx);
    const current = self.app_session;
    if (self.diagram_runtime) |runtime| if (runtime.wake()) {
        ctx.redraw = true;
    };
    if (self.confirmation.task.thread != null and self.confirmation.task.completed()) {
        try self.applyOpen(ctx, .{ .completed = self.confirmation.join() });
    }
    const frontend = (current orelse return).frontend orelse return;
    const checkpoint = ctx.commandCheckpoint();
    try frontend.readerWake(ctx);
    self.root.keepBackgroundFocus(ctx, checkpoint);
    try self.root.restoreSwitchFocus(ctx);
}

fn releaseForEditor(raw: *anyopaque) bool {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (!self.root.openingFile()) return false;
    if (self.diagram_runtime) |runtime| runtime.detach();
    self.clearTerminal();
    return true;
}

fn editSettings(raw: *anyopaque) void {
    const self: *Self = @ptrCast(@alignCast(raw));
    self.root.editFile();
}

fn restoreAfterEditor(raw: *anyopaque) void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (self.app_session) |left| if (left.diagrams) |d| self.diagram_runtime.?.attach(d);
}

fn clearTerminal(self: *Self) void {
    _ = self.thumbnails.reconcile(self.init.gpa, &.{}, self.attention.images(), StoredImages{ .overview = self });
    if (self.state.statusesShown()) self.attention.clear() catch |err| std.log.err("clearing Rui terminal status: {}", .{err});
}

fn stopApp(self: *Self) void {
    self.cancelOpen();
    self.root.closePresentations();
    self.sign_in.cancel();
    if (self.app_session) |left| if (left.frontend) |frontend| frontend.stop();
    self.worker.cancel();
    if (self.search_worker) |*search_worker| search_worker.cancel();
}

fn initScreen(self: *Self, screen: *SessionScreen) !void {
    try screen.init(self.init.io, self.init.environ_map, !self.caps.colourless());
}

fn prepareFrame(raw: *anyopaque, _: u16) bool {
    const self: *Self = @ptrCast(@alignCast(raw));
    self.attention.readCaps(&self.caps);
    timing.publishRoster(self.state.rosterUsage());
    return self.state.initialPresentation(self.root.listVisible()) == .held;
}

fn widget(self: *Self) vxfw.Widget {
    return .{ .userdata = self, .eventHandler = appEvent, .drawFn = appDraw };
}

fn listWidget(self: *Self) vxfw.Widget {
    return .{ .userdata = self, .drawFn = appListDraw };
}

fn paintCursor(self: *Self) !void {
    if (self.caps.colourless()) return;
    const theme = @import("theme.zig");
    const mode: theme.Mode = if (self.caps.skin() == .day) .light else .dark;
    const colour = theme.text(mode, .direct, .strong, .ground).direct;
    try self.attention.paint(.cursor, colour);
}

fn paintGround(self: *Self) !void {
    const colour = @import("widget_style.zig").terminalGround(self.caps) orelse return;
    try self.attention.paint(.ground, colour);
}

fn refreshCapabilities(self: *Self, ctx: *vxfw.EventContext) void {
    const before = self.caps.placesImages();
    self.attention.readCaps(&self.caps);
    if (before != self.caps.placesImages() and self.root.session != null) ctx.redraw = true;
}

fn appEvent(raw: *anyopaque, ctx: *vxfw.EventContext, input: vxfw.Event) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    switch (input) {
        .init => {
            defer self.initial_chat = null;
            self.attention.readCaps(&self.caps);
            try self.attention.queryGround(false);
            try self.paintCursor();
            try ctx.requestFocus(self.widget());
            if (self.initial_next) |next| {
                self.initial_next = null;
                return self.appNext(ctx, next);
            }
            if (!self.signInIsFirstRun()) _ = try self.event(.{ .presentation_start = self.animationMs() });
            if (self.options.open) |reference| {
                const initial = (try self.event(.{ .open = reference })).?.open;
                try self.root.showMain(ctx);
                try self.applyOpen(ctx, .{ .initial = initial.reference });
            }
        },
        .focus_in => try ctx.requestFocus(self.widget()),
        .color_report => |report| if (report.kind == .bg) {
            self.caps.backgroundReported(report.value);
            try self.paintCursor();
            try self.paintGround();
            ctx.redraw = true;
        },
        .color_scheme => {
            try self.attention.queryGround(true);
        },
        .tick => {
            self.refreshCapabilities(ctx);
            try self.pumpLine(ctx);
            try self.pumpSearch(ctx);
            if (self.state.pointerLeft(self.root.listVisible(), self.root.input.onMain())) {
                self.app_sessions.forgetPosition();
                try self.appNext(ctx, try self.event(.{ .list_presence = .{ .at_ms = self.realMs(), .pointer_over = false } }));
                ctx.redraw = true;
            }
            if (self.signInIsFirstRun()) return;
            while (self.retired.items.len != 0 and self.retired.items[0].frame < self.frames.count()) {
                self.disposeSession(self.retired.orderedRemove(0).left);
            }
            const before = self.tickSeen();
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
            if (self.state.takeWheel()) |wheel| {
                switch (wheel) {
                    .chats => |scroll| try self.appNext(ctx, try self.event(.{ .viewport = scroll })),
                    .search => |results| _ = self.searchStep(.{ .viewport = results }),
                }
                ctx.redraw = true;
            }
            _ = try self.eventResult(.{ .presentation_tick = .{
                .now_ms = self.animationMs(),
                .list_visible = if (self.root.size.width == 0) null else self.root.listVisible(),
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
            if (host_facts.Changed.of(before, self.tickSeen()) or self.wantsFrame()) ctx.redraw = true;
            if (self.nextTitle()) |text| try ctx.setTitle(text);
        },
        .key_press, .paste_start, .paste_end => try appKey(self, ctx, input, .{
            .under = if (self.root.input.settingsOpen()) .settings else .main,
            .pasted = self.root.input.inPaste(),
        }),
        else => {},
    }
}

fn nextTitle(self: *Self) ?[]const u8 {
    if (self.root.switching != null) return null;
    const open = if (self.app_session) |shown| if (shown.frontend) |frontend| frontend.titleName() else null else null;
    return self.title.next(open, self.state.needsYou(), .of(self.caps.drawsUnicode()));
}

fn appKey(raw: *anyopaque, ctx: *vxfw.EventContext, input: vxfw.Event, delivery: app_input.Effects.Delivery) anyerror!void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (self.root.switching != null and !delivery.pasted and input == .key_press) if (keypress.named(input.key_press)) |key| switch (key) {
        .escape => {
            try self.cancelDestination(ctx);
            self.root.visit(.{ .restoring = self.search.presentation() != null });
            return;
        },
        .ctrl_r => if (!delivery.list_origin) return self.retryDestination(ctx),
        else => {},
    };
    switch (overview_search.route(.{
        .open = delivery.under == .main and self.search.presentation() != null,
        .owns = delivery.list_origin or self.root.session == null,
        .press = searchPress(input),
        .pasted = delivery.pasted,
    })) {
        .app => {},
        .search => |declined| {
            if (try self.searchKey(ctx, input, delivery.pasted)) {
                ctx.consumeAndRedraw();
                return;
            }
            if (declined == .swallow) {
                ctx.consumeEvent();
                return;
            }
        },
    }
    const selection_key = if (delivery.list_origin and !delivery.pasted and delivery.under == .main and input == .key_press) tui_keys.selectionKey(&self.state, keypress.classify(input.key_press)) else null;
    const semantic: view.Input = if (selection_key) |action| .{ .action = action } else listKey(input, delivery);
    if (!delivery.pasted and semantic == .action and semantic.action == .clear) try self.cancelDestination(ctx);
    const before = self.state.selection();
    try self.appNext(ctx, try self.event(.{ .input = .{
        .key = semantic,
        .under = delivery.under == .settings,
        .pasted = delivery.pasted,
        .list_origin = delivery.list_origin,
        .at_ms = self.realMs(),
    } }));
    if (delivery.list_origin and !delivery.pasted and delivery.under == .main and !std.meta.eql(before, self.state.selection())) {
        self.app_sessions.followSelection();
    }
    ctx.consumeAndRedraw();
}

fn searchStep(self: *Self, change: overview_search.Event) overview_search.Effect {
    const effect = self.search.stepWithAllocator(self.init.gpa, change);
    if (change == .close or effect.follow) self.state.cancelPendingPosition();
    return effect;
}

pub fn takeSearchWork(self: *Self) ?overview_search.Work {
    return self.searchStep(.take_work).work;
}

fn selectDestination(self: *Self, ctx: *vxfw.EventContext, opening: view.Opening.Destination) !void {
    self.state.cancelPendingPosition();
    if (self.app_session) |current| if (current.frontend) |frontend| {
        if (std.mem.eql(u8, &current.session, &opening.reference)) {
            if (opening.landing) |goal| self.visits.request(goal);
            if (opening.landing != null and opening.landing.? == .match) try self.root.beginSwitch(self.init.gpa, self.attention.vx, current.session);
            const visit = self.visits.accept(current.session);
            self.root.visit(.{ .select = visit });
            return self.bindVisit(ctx, frontend, visit);
        }
    };
    try self.applyOpen(ctx, .{ .request = opening });
}

fn bindVisit(self: *Self, ctx: *vxfw.EventContext, frontend: *SessionFrontend, visit: @import("chat_open.zig").Visit) !void {
    const binding = self.visits.bind(visit, frontend.session) orelse return;
    frontend.cancelReveal();
    self.root.visit(.{ .bound = binding });
    frontend.retryOpening();
    if (visit.activity()) |activity| frontend.revealActivity(.{ .position = activity.position, .ordinal = activity.ordinal });
    switch (visit.requestedFocus()) {
        .chat => if (self.root.switching == null) {
            try self.root.focusInput(ctx);
            view.publishChat(&self.state, visit.destination());
        },
        .search => try self.root.focusSearch(ctx),
        .list => _ = try self.root.focusList(ctx),
    }
}

fn retryDestination(self: *Self, ctx: *vxfw.EventContext) !void {
    const previous = self.root.switching.?.handoff.view().visit orelse return;
    const frontend = self.app_session.?.frontend.?;
    const visit = self.visits.retry(previous);
    self.root.visit(.{ .select = visit });
    try self.bindVisit(ctx, frontend, visit);
}

pub fn takeSearchTarget(self: *Self) ?overview_search.Destination {
    if (!self.root.input.onMain() or self.root.input.inPaste() or self.state.upgrading()) return null;
    if (self.root.committed == .none and self.root.switching == null) return null;
    return self.searchStep(.take_target).target;
}

pub fn acceptSearchPage(self: *Self, asked: overview_search.Work, page: overview_search.Page) bool {
    return self.searchStep(.{ .answered = .{ .work = asked, .answer = .{ .ready = page } } }).accepted;
}

pub fn failSearch(self: *Self, asked: overview_search.Work) bool {
    return self.searchStep(.{ .answered = .{ .work = asked, .answer = .failed, .at_ms = self.realMs() } }).accepted;
}

fn closeSearch(self: *Self, ctx: *vxfw.EventContext) !void {
    try self.cancelDestination(ctx);
    self.root.visit(.{ .restoring = false });
    const effect = self.searchStep(.close);
    self.search_editor = .init(&.{});
    if (effect.focus_chat and self.root.session != null) try self.root.focusChat(ctx);
}

fn openSearch(self: *Self, ctx: *vxfw.EventContext) !void {
    self.state.cancelPendingPosition();
    const in_front = if (self.root.switching != null) !self.holdingList() else view.Scene.chatInFront(self.root.session != null, self.root.input.listFocused());
    try self.cancelDestination(ctx);
    self.root.visit(.{ .restoring = true });
    if (self.search.presentation() != null) return;
    self.search_editor = .initLocked(&self.search_bytes, .line_refusals_release);
    _ = self.searchStep(.{ .open = in_front });
}

fn searchPress(input: vxfw.Event) overview_search.Press {
    return switch (input) {
        .paste_start, .paste_end => .paste_edge,
        .key_press => |key| tui_keys.searchPress(keypress.classify(key)),
        else => .other,
    };
}

fn searchKey(self: *Self, ctx: *vxfw.EventContext, input: vxfw.Event, pasted: bool) !bool {
    const taken = overview_search.take(searchPress(input), pasted);
    switch (taken) {
        .close => {
            try self.closeSearch(ctx);
            return true;
        },
        .decline => return false,
        .edit, .edit_key => {},
    }
    const outcome = self.search_editor.appEvent(tui_keys.search, input, pasted);
    var flat: @TypeOf(self.search_bytes) = undefined;
    const text = flat[0..self.search_editor.text().len];
    @memcpy(text, self.search_editor.text());
    if (overview_search.oneLine(text)) self.search_editor.revert(text, self.search_editor.cursor());
    var follow = self.searchStep(.{ .typed = .{ .text = self.search_editor.text(), .cursor = self.search_editor.cursor() } }).follow;
    switch (outcome) {
        .action => |action| follow = self.searchStep(.{ .key = action }).follow or follow,
        .submit => follow = self.searchStep(.{ .key = .enter }).follow or follow,
        .none => if (taken == .edit_key) return false,
        .append, .redraw, .refused => {},
    }
    if (follow) self.app_sessions.followSelection();
    return true;
}

fn pumpSearch(self: *Self, ctx: *vxfw.EventContext) !void {
    const upgrading = self.state.upgrading();
    const busy = if (self.search_worker) |*worker| worker.task.thread != null else false;
    const decision = self.searchStep(.{ .poll = .{ .busy = busy, .upgrading = upgrading, .at_ms = self.realMs() } });
    if (decision.cancel) if (self.search_worker) |*worker| worker.cancel();
    if (self.search_worker) |*worker| if (worker.take()) |finished| {
        if (self.searchStep(.{ .answered = .{ .work = finished.work, .answer = try finished.answer(), .at_ms = self.realMs(), .upgrading = upgrading } }).accepted) ctx.redraw = true;
    };
    if (upgrading) return;
    const ready = if (decision.work) |request| request else self.searchStep(.{ .poll = .{
        .busy = if (self.search_worker) |*worker| worker.task.thread != null else false,
        .upgrading = false,
        .at_ms = self.realMs(),
    } }).work;
    if (ready) |pending| {
        if (self.search_worker == null) {
            const file = self.hooks.scratch(self.init) catch {
                _ = self.failSearch(pending);
                ctx.redraw = true;
                return;
            };
            self.search_worker = .{ .io = self.init.io, .store = self.options.store, .file = file };
        }
        self.search_worker.?.start(pending) catch {
            _ = self.failSearch(pending);
            ctx.redraw = true;
        };
    }
    if (self.takeSearchTarget()) |target| {
        var next = (try self.event(.{ .open = target.chat() })).?;
        next.open.landing = target;
        try self.appNext(ctx, next);
    }
}

fn takesListText(raw: *anyopaque, key: vaxis.Key) bool {
    const self: *Self = @ptrCast(@alignCast(raw));
    return tui_keys.selectionKey(&self.state, keypress.classify(key)) != null;
}

fn listKey(input: vxfw.Event, delivery: app_input.Effects.Delivery) view.Input {
    if (delivery.list_origin and delivery.under == .main and !delivery.pasted and input == .key_press) {
        // Ghostty: can send Option-arrows as word-motion keys.
        const alias: ?keymap.Key = switch (keypress.classify(input.key_press)) {
            .edit => |edit| switch (edit) {
                .word_left => .alt_left,
                .word_right => .alt_right,
                else => null,
            },
            else => null,
        };
        if (alias) |key| if (tui_keys.overview.get(key)) |action| return .{ .action = action };
    }
    return switch (keypress.selectEvent(tui_keys.overview, input, delivery.pasted)) {
        .action => |action| .{ .action = action },
        .enter => .enter,
        .left => .left,
        else => .ignored,
    };
}

test "every Option-arrow encoding folds and expands the list's tree, and neither does inside a paste" {
    const Delivery = app_input.Effects.Delivery;
    for ([_]struct { bytes: []const u8, action: view.Action }{
        .{ .bytes = "\x1b[1;3D", .action = .collapse_tree },
        .{ .bytes = "\x1b[1;3:1D", .action = .collapse_tree },
        .{ .bytes = "\x1bb", .action = .collapse_tree },
        .{ .bytes = "\x1b[1;3C", .action = .expand_tree },
        .{ .bytes = "\x1b[1;3:1C", .action = .expand_tree },
        .{ .bytes = "\x1bf", .action = .expand_tree },
    }) |case| {
        var events: app_events.Events = .init(case.bytes);
        const input = events.next().?;
        try std.testing.expectEqual(view.Input{ .action = case.action }, listKey(input, Delivery{ .under = .main, .pasted = false }));
        try std.testing.expectEqual(view.Input.ignored, listKey(input, Delivery{ .under = .main, .pasted = true }));
    }
}

test "a click where a chat's row was opens nothing while Settings or its Keys panel covers the screen" {
    for ([_]u16{ 46, 99, 140 }) |width| for ([_]bool{ false, true }) |keys_panel| {
        const rig = try openListed();
        defer rig.close();
        const overview = rig.overview;
        var listed = try rig.shown(width, 30);
        defer listed.deinit();
        const row: u16 = for (0..30) |at| {
            if (std.mem.indexOf(u8, try listed.line(@intCast(at)), "Fix the flaky test") != null) break @intCast(at);
        } else return error.TestExpectedRow;
        var ctx = rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        try overview.root.openSettings(&ctx);
        if (keys_panel) {
            overview.root.settings_page.select(.keys);
            try overview.root.settings_page.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.enter } });
        }
        for ([_]u16{ 0, 4, width / 2, width - 1 }) |column| try std.testing.expect(try rig.click(column, row, width, 30) == null);
        try std.testing.expectEqual(@as(usize, 0), Seen.now.conversations);
        try std.testing.expect(overview.root.session == null);
        try std.testing.expect(overview.root.input.layer.settingsOpen());
        try std.testing.expectEqual(keys_panel, overview.root.settings_page.shown.referenceOpen());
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

fn appClick(raw: *anyopaque, ctx: *vxfw.EventContext, click: view.Click) anyerror!void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (click.takesListFocus()) try self.root.pressList(ctx);
    if (click == .search) {
        const View = enum { search };
        switch (disclosure.press(View, if (self.search.presentation() != null) .search else null, .search)) {
            .close => try self.closeSearch(ctx),
            .open => {
                try self.openSearch(ctx);
                try self.root.focusSearch(ctx);
            },
        }
        ctx.redraw = true;
        return;
    }
    if (click == .search_result) {
        const effect = self.searchStep(.{ .choose = click.search_result });
        if (effect.follow) self.app_sessions.followSelection();
        ctx.redraw = true;
        return;
    }
    try self.appNext(ctx, try self.event(.{ .clicked = .{ .target = click, .upgrade_admitted = self.admitsUpgrade() } }));
    ctx.redraw = true;
}

fn appPointer(raw: *anyopaque, ctx: *vxfw.EventContext, held: GroupedList.Held) anyerror!void {
    const self: *Self = @ptrCast(@alignCast(raw));
    try self.carryPointer(ctx, .{ .over = held.over, .phase = switch (held.phase) {
        .held => .held,
        .released => .released,
    } });
}

fn appPointerFree(raw: *anyopaque, ctx: *vxfw.EventContext, escape: bool) bool {
    const self: *Self = @ptrCast(@alignCast(raw));
    const revision = self.state.revision();
    const consumed = view.interruptCarry(self.init.gpa, &self.state, escape);
    ctx.redraw = ctx.redraw or self.state.revision() != revision;
    return consumed;
}

fn carryPointer(self: *Self, ctx: *vxfw.EventContext, value: view.Pointer) !void {
    if (!self.state.carrying()) return;
    const revision = self.state.revision();
    var pointer = value;
    pointer.opening = if (self.root.switching != null) .retarget else if (self.root.input.listFocused() and self.root.committed != .none) .defer_selection else .select;
    try self.appNext(ctx, try self.event(.{ .pointer = pointer }));
    ctx.redraw = ctx.redraw or self.state.revision() != revision or value.phase == .released;
}

fn appNext(self: *Self, ctx: *vxfw.EventContext, next: ?Next) !void {
    const destination = next orelse return;
    switch (destination) {
        .open_settings, .open_search, .upgrade_ended => {},
        .open, .focus_chat, .compose, .new_session, .choose_startup_model, .leave => _ = self.searchStep(.supersede_activation),
    }
    switch (destination) {
        .open, .focus_chat, .open_search, .upgrade_ended => {},
        .open_settings, .choose_startup_model => if (self.root.switching == null) self.cancelOpen(),
        .compose, .new_session => if (self.app_session == null) self.cancelOpen(),
        .leave => self.cancelOpen(),
    }
    switch (destination) {
        .leave => {
            self.root.closePresentations();
            ctx.quit = true;
        },
        .upgrade_ended => |outcome| {
            const installed = self.upgrade_job.relaunchBuild() != null;
            self.keepUpgrade() catch |err| {
                if (!installed) return err;
                return self.relaunchFailed(ctx, err);
            };
            if (installed) self.leaveForUpgrade(ctx, outcome);
        },
        .open_settings => try self.root.openSettings(ctx),
        .open_search => {
            try self.openSearch(ctx);
            try self.root.focusSearch(ctx);
        },
        .choose_startup_model => |provider| {
            if (self.app_session) |attached| if (attached.frontend) |frontend| {
                if (frontend.isDraft()) return self.root.focusChat(ctx);
            };
            try self.root.openStartupModel(ctx, provider);
            askModels(self, .list);
        },
        .focus_chat => try self.root.focusChat(ctx),
        .compose => |composer| {
            try self.root.showMain(ctx);
            if (self.root.session != null) {
                try self.root.focusChat(ctx);
            } else {
                try self.openComposer(ctx, composer);
            }
        },
        .new_session => {
            try self.root.showMain(ctx);
            try self.app_session.?.frontend.?.newSession(ctx);
        },

        .open => |opening| {
            if (self.root.session == null or !self.root.input.listFocused()) try self.root.showMain(ctx);
            try self.selectDestination(ctx, opening);
        },
    }
}

fn frameDrawn(raw: *anyopaque, published: ?@import("chat_open.zig").Visit) void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (published) |visit| if (visit.requestedFocus() == .chat) view.publishChat(&self.state, visit.destination());
    self.frames.frameDrawn();
}

fn appListEntered(raw: *anyopaque, align_current: bool) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    const select_current = align_current and self.search.presentation() == null;
    const next = try self.event(if (select_current) .current_chat else .list_entered);
    if (select_current) self.app_sessions.followSelection();
    std.debug.assert(next == null);
}

fn confirmInitial(self: *Self, reference: view.Reference) view.Opening.Result {
    var origin: client.FailureOrigin = .local;
    var failure: ?protocol_reply.ReadFailure = null;
    const read: client.ReadContext = .{ .io = self.init.io, .origin = &origin, .cancellation = self.interrupted, .read_failure = &failure };
    const outcome = self.hooks.confirm(self.init, read, self.options.store, &reference);
    return .from(outcome, origin == .host_transport);
}

fn stepOpen(self: *Self, change: view.Opening.Change) view.Opening.Operation {
    const decision = self.state.stepOpening(change, .{
        .attached = self.root.session != null,
        .peer_pending = self.follow.pending != null,
        .return_to = self.follow.return_to,
    });
    if (decision.cancel) self.confirmation.task.cancel();
    if (decision.clear_return and !(change == .request and self.root.switching != null)) self.follow.return_to = null;
    switch (decision.search) {
        .keep => {},
        .abandon => self.visits.request(null),
        .land => |target| self.visits.request(target),
    }
    return decision.action;
}

fn cancelDestination(self: *Self, ctx: *vxfw.EventContext) !void {
    const held = if (self.root.switching) |pending| pending.handoff.view() else return self.cancelOpen();
    const origin = held.destination_on_cancel;
    if (held.resident) |resident| if (self.app_session) |current| {
        if (std.mem.eql(u8, &resident, &current.session)) {
            current.frontend.?.cancelReveal();
            self.cancelOpen();
            if (self.search.presentation() != null or held.list != .unfocused) return self.root.focusSearch(ctx);
            return self.root.focusInput(ctx);
        }
    };
    self.follow = .{ .return_to = self.switchOrigin() };
    if (self.app_session) |left| {
        if (left.frontend) |frontend| try frontend.cancelOpening(ctx);
        if (self.app_session != null) return;
    } else if (origin == .chat) {
        return self.followNext(ctx, null);
    } else self.cancelOpen();
    if (origin == .prospect) try self.openComposer(ctx, .kept);
    if (self.root.switching == null and (held.list != .unfocused or self.search.presentation() != null)) try self.root.focusSearch(ctx);
}

fn listOrigin(self: *const Self) bool {
    if (self.root.switching) |pending| if (pending.projection.showing() == .held) return pending.handoff.view().list != .unfocused;
    return self.root.input.listFocused();
}

fn holdingList(self: *const Self) bool {
    return self.root.holdingList();
}

fn switchOrigin(self: *Self) ?view.Reference {
    return switch (self.root.switching.?.handoff.view().destination_on_cancel) {
        .list, .prospect => null,
        .chat => |reference| reference,
    };
}

fn cancelOpen(self: *Self) void {
    self.visits.request(null);
    self.root.endSwitch();
    const action = self.stepOpen(.cancel);
    std.debug.assert(action == .none);
}

fn applyOpen(self: *Self, ctx: *vxfw.EventContext, first: view.Opening.Change) !void {
    var change = first;
    while (true) {
        const action = self.stepOpen(change);
        if ((change == .request and self.root.session == null) or action == .recover) {
            if (self.root.committed == .list) try self.root.beginSwitch(self.init.gpa, self.attention.vx, null);
            if (self.root.switching != null) self.root.visit(.{ .select = self.visits.accept(if (action == .recover) action.recover else change.request.reference) });
        }
        switch (action) {
            .none => return,
            .open_peer => |reference| {
                try self.app_session.?.frontend.?.openPeer(ctx, &reference);
                change = .peer_returned;
            },
            .confirm_initial => |reference| change = .{ .completed = self.confirmInitial(reference) },
            .start, .recover => |reference| {
                if (action == .recover) {
                    self.root.visit(.{ .restoring = self.search.presentation() != null });
                    try self.dropFailedOpen(ctx);
                }
                self.confirmation.start(self.init, self.options.store, self.hooks.confirm, reference) catch |err| {
                    change = .{ .completed = .{ .failed = err } };
                    continue;
                };
                return;
            },
            .attach => |check| {
                self.opened = check.reference;
                self.opening_notice = check.notice;
                defer self.opening_notice = null;
                self.ops.open(self, ctx) catch |err| {
                    change = .{ .failed = .{ .reference = check.reference, .err = err } };
                    continue;
                };
                return;
            },
            .store_failure => return error.CanonicalStoreFailure,
            .diagnose_transport => |failure| change = .{ .failed = .{
                .reference = failure.reference,
                .err = self.hooks.transport_failure(self.init.io, self.options.store, failure.err),
            } },
            .fail => |failure| return self.endFailedOpen(ctx, failure.reference, failure.err),
        }
    }
}

fn endFailedOpen(self: *Self, ctx: *vxfw.EventContext, reference: view.Reference, err: anyerror) void {
    if (self.app_session) |*left| left.ended = err else self.app_session = .{ .session = reference, .frontend = null, .files = null, .ended = err };
    ctx.quit = true;
}

fn dropFailedOpen(self: *Self, ctx: *vxfw.EventContext) !void {
    if (self.root.session != null) try self.root.closeSession(ctx);
    if (self.app_session) |left| {
        self.app_session = null;
        self.disposeSession(left);
    }
}

fn openSession(self: *Self, ctx: *vxfw.EventContext) !void {
    try self.attachSession(ctx, self.opened, null);
}

fn openComposer(self: *Self, ctx: *vxfw.EventContext, composer: Composer) !void {
    const binding = switch (composer) {
        .kept => return self.attachSession(ctx, null, self.prospect.?.creation),
        .fresh => |chosen| chosen,
    };
    const served = servedConnections(self);
    const selected = view.Default.orFirstServed(binding, &served) orelse return error.HostModelUnavailable;
    const saved: preferences.Values = if (self.options.home.len == 0) .{} else try preferences.load(self.options.home);
    const paths = client.resolveClientPaths(self.init.io, self.options.store) catch null;
    const store: ?[]const u8 = if (paths) |*found| found.store_identity.slice() else null;
    try self.attachSession(ctx, null, try selected.firstCreation(&saved, store, self.options.workspace));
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
    return (try preferences.load(self.options.home)).revision();
}

fn rememberConfirmed(self: *Self, confirmed: configure_outcome.Confirmed) !void {
    const failure: view.RememberChatFailure = settled: {
        const revision = confirmed.revision orelse break :settled .read;
        const remembered = preferences.rememberChat(self.options.home, revision, confirmed.lastChat(), confirmed.default_effort) catch break :settled .publish;
        if (remembered) {
            try self.setNextDefault(.confirmed(confirmed));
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
    _ = try self.event(.{ .prospect = .kept });
}

fn dropProspect(self: *Self) void {
    self.prospect.?.input.deinit(self.init.gpa);
    self.prospect = null;
}

fn showThumbnails(raw: *anyopaque, held: []const @import("composer_thumbnails.zig").Held) @import("composer_thumbnails.zig").Shown {
    const self: *Self = @ptrCast(@alignCast(raw));
    self.sweepDroppedImages();
    return self.thumbnails.reconcile(self.init.gpa, held, self.attention.images(), StoredImages{ .overview = self });
}

fn retryThumbnails(raw: *anyopaque) void {
    const self: *Self = @ptrCast(@alignCast(raw));
    self.thumbnails.clearUnread();
}

fn historyThumbnail(raw: *anyopaque, digest: [32]u8) ?@import("vaxis").Image {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (self.diagram_runtime) |runtime| if (runtime.lookup(digest)) |image| return image;
    return self.thumbnails.lookup(digest);
}

const StoredImages = struct {
    overview: *Self,

    pub fn read(self: StoredImages, gpa: std.mem.Allocator, digest: draft_image_store.Digest) ![]u8 {
        const store = self.overview.images.store orelse return error.NoDraftImageStore;
        return store.read(gpa, self.overview.init.io, digest);
    }
};

fn openImageStore(self: *Self) void {
    if (self.options.home.len == 0) return;
    self.images.open(self.init.io, self.options.home, if (self.options.restoration) |value| value.image_store else null);
}

fn keepImage(raw: *anyopaque, image: @import("SessionInput.zig").Image, bytes: []const u8) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    const store = self.images.store orelse return error.NoDraftImageStore;
    self.sweepImages();
    try store.put(self.init.io, image.digest(), bytes);
}

fn sweepDroppedImages(self: *Self) void {
    const frontend = if (self.app_session) |left| left.frontend else null;
    const count = if (frontend) |open| open.input.heldImageCount() else 0;
    if (self.images.dropped(count)) self.sweepImages();
}

fn storedImageStore(raw: *anyopaque) ?draft_image_store.Store {
    const self: *Self = @ptrCast(@alignCast(raw));
    return self.images.store;
}

fn sweepImages(self: *Self) void {
    const store = self.images.store orelse return;
    const gpa = self.init.gpa;
    var live: std.ArrayList(draft_image_store.Digest) = .empty;
    defer live.deinit(gpa);
    collect: {
        if (self.app_session) |left| if (left.frontend) |frontend| {
            for (frontend.input.heldImages()) |images| for (images) |image| live.append(gpa, image.digest()) catch break :collect;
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
    self.images.close(self.init.io);
}

fn attachSession(self: *Self, ctx: *vxfw.EventContext, reference: ?view.Reference, creation: ?SessionFrontend.FirstCreation) !void {
    const screen = self.session_screen;
    try screen.lend(self.init.io, self.init.environ_map);
    var opened: [8]std.Io.File = undefined;
    var count: usize = 0;
    errdefer for (opened[0..count]) |file| file.close(self.init.io);
    for (&opened) |*file| {
        file.* = try self.hooks.scratch(self.init);
        count += 1;
    }
    const files: SessionFrontend.Files = .{ .scratch = opened[0], .action = opened[1], .inspection = opened[2], .details = opened[3], .actions = opened[4..6].*, .parts = opened[6], .pieces = opened[7] };
    const frontend = try self.init.gpa.create(SessionFrontend);
    const lender: SessionFrontend.Lender = .{ .context = self, .image_directory = self.images.directory(), .image_store = storedImageStore, .step = conversed, .service = service, .line = conversationLine, .observed = observed, .upgrade = upgradeValue, .archive_state = archiveState, .configure_keys = configureKeys, .configure_latest = configureLatest, .models = modelsSnapshot, .ask_models = askModels, .chat_reads = chatReads, .take_chat_read = takeChatRead };
    frontend.begin(self.init, self.options.store, if (reference != null) &self.opened else "", self.options.directory, files, self.hooks.command, self.hooks.requests, self.hooks.status, screen, self.interrupted, lender);
    frontend.reader.on_complete = .{ .context = &self.reader_wake, .notify = notifyReader };
    if (creation) |draft| {
        frontend.openDraft(draft, if (self.prospect) |retained| retained.input else null);
        self.prospect = null;
        askModels(self, .list);
    }
    const diagrams = if (self.diagram_runtime != null) self.init.gpa.create(Diagrams) catch null else null;
    if (diagrams) |d| self.diagram_runtime.?.attach(d);
    const child = frontend.attach(.{ .diagrams = diagrams, .configure = self.hooks.configure, .drafts = &self.session_drafts, .caps = &self.caps, .root = .of(&self.root), .context = self, .leave = appSessionLeft, .clipboard = self.clipboard, .copy = appCopy, .on_open = appSessionFollow, .created = sessionCreated, .defaults_revision = if (self.options.home.len != 0) defaultsRevision else null, .connections = servedConnections, .keep_prospect = keepProspect, .keep_image = keepImage, .thumbnails = showThumbnails, .thumbnails_retry = retryThumbnails, .thumbnail_at = historyThumbnail, .notice = self.opening_notice, .host = .{ .context = self, .held = hostHeld, .lost = hostLost, .startable = hostStartable, .start = requestHostStart, .notice = hostNotice } });
    self.app_session = .{ .diagrams = diagrams, .session = reference orelse @splat(0), .frontend = frontend, .files = files, .ended = .detached };
    count = 0;
    if (reference) |ref| _ = try self.event(.{ .conversation = ref }) else _ = try self.event(.{ .prospect = .taken });
    try self.root.openSession(ctx, child);
    if (self.initial_chat) |chat| {
        self.initial_chat = null;
        if (reference != null) if (chat.reading) |position| frontend.restoreReadingPosition(position);
        try self.root.resumeFocus(ctx, chat.focus, reference == null);
        return;
    }
    if (reference) |ref| {
        const active = if (self.root.switching) |pending| pending.handoff.view().visit else null;
        const visit = active orelse self.visits.accept(ref);
        if (visit.matches(ref)) {
            if (visit.activity() != null) _ = self.stepOpen(.search_landed);
            if (active != null or visit.activity() != null) return self.bindVisit(ctx, frontend, visit);
        }
    }
    if (self.search.presentation() != null and app_input.sideBySide(self.root.size.width)) try self.root.focusSearch(ctx);
}

fn appSessionLeft(raw: *anyopaque, ctx: *vxfw.EventContext, outcome: SessionFrontend.Outcome) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    _ = self.thumbnails.reconcile(self.init.gpa, &.{}, self.attention.images(), StoredImages{ .overview = self });
    if (self.diagram_runtime) |runtime| runtime.detach();
    const left = &self.app_session.?;
    const from: ?view.Reference = if (left.frontend.?.isDraft()) null else left.session;
    if (from == null and self.follow.pending == null) if (self.prospect) |*retained| {
        _ = try self.event(.{ .prospect = .{ .left = .{ .empty = retained.empty() } } });
    };
    left.ended = outcome;
    if (outcome.staysInApp()) switch (left.frontend.?.back(view.canHoldSend(&self.state))) {
        .ended => |ended| left.ended = ended,
        .overview => |recovery| {
            if (recovery != .none) _ = try self.event(.{ .unconfirmed = .{ .reference = left.session, .recovery = recovery } });
            try self.retired.append(self.init.gpa, .{ .left = left.*, .frame = self.frames.count() });
            self.app_session = null;
            _ = try self.event(.{ .conversation = null });
            const source = if (self.root.switching != null) self.switchOrigin() else from;
            if (outcome == .returned and (self.follow.pending != null or self.follow.return_to != null)) {
                if (self.root.committed != .none) try self.root.beginSwitch(self.init.gpa, self.attention.vx, from);
            } else self.root.endSwitch();
            try self.root.closeSession(ctx);
            if (outcome == .returned) return self.followNext(ctx, source);
            self.follow = .{};
            if (outcome == .new_session) {
                return self.appNext(ctx, try self.event(.{ .clicked = .{ .target = .new_session } }));
            }
            return;
        },
    };
    ctx.quit = true;
}

fn appSessionFollow(raw: *anyopaque, _: *vxfw.EventContext, target: *const [session_id.bytes]u8) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    const current = self.app_session.?;
    try self.root.beginSwitch(self.init.gpa, self.attention.vx, if (current.frontend.?.isDraft()) null else current.session);
    self.follow.pending = target.*;
}

fn followNext(self: *Self, ctx: *vxfw.EventContext, from: ?view.Reference) !void {
    if (self.follow.next(from)) |target| try self.appNext(ctx, try self.event(if (self.root.switching != null) .{ .follow = target } else .{ .open = target }));
}

fn appCopy(raw: *anyopaque, file: std.Io.File, start: u64, length: u64) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    try @import("Clipboard.zig").file(self.attention.out, self.init.io, file, start, length);
}

fn appReleaseWatch(self: *Self, ctx: *vxfw.EventContext) !void {
    const release = self.release_watch.poll(self.init, self.animationMs(), self.state.upgrading());
    if (!release.replaces(self.state.release(), self.root.input.settingsOpen())) return;
    _ = try self.event(.{ .release = release });
    ctx.redraw = true;
}

fn appUpgrade(self: *Self, ctx: *vxfw.EventContext) !void {
    const job = &self.upgrade_job;
    if (!job.life.started() and try self.quiesceUpgrade() and self.conversationSettled()) job.begin(self.init, self.options.store, self.release_watch.pendingArchive()) catch {};
    const done = job.life.started() and try job.advance();
    const stands = job.status();
    if (!std.meta.eql(stands, self.state.upgradeRun().?)) {
        try self.appNext(ctx, try self.event(.{ .upgrade = stands }));
        ctx.redraw = true;
    }
    if (done) try self.appNext(ctx, .{ .upgrade_ended = stands.ended.outcome });
}

fn leaveForUpgrade(self: *Self, ctx: *vxfw.EventContext, outcome: session_upgrade.Outcome) void {
    if (self.kept.build == null) return;
    const held = self.relaunchHold();
    if (!session_upgrade.relaunch(outcome, held)) {
        if (outcome == .compatible) self.relaunchNotice(ctx, self.state.relaunchHeld(held.?));
        return self.kept.forget(self.init.gpa);
    }
    self.prepared_relaunch = self.makeRelaunch(self.app_session) catch |err| return self.relaunchFailed(ctx, err);
    ctx.quit = true;
}

fn relaunchFailed(self: *Self, ctx: *vxfw.EventContext, err: anyerror) void {
    self.relaunchNotice(ctx, self.state.relaunchFailed(err));
}

fn relaunchNotice(self: *Self, ctx: *vxfw.EventContext, notice: marks.Say) void {
    if (self.app_session) |held| if (held.frontend) |frontend| frontend.showNotice(notice);
    ctx.redraw = true;
}

fn relaunchHold(self: *const Self) ?upgrade_status.Held {
    if (self.kept.leaves_host) return .host;
    const shown = if (self.app_session) |left| left.frontend else null;
    return if (self.state.holdsRequests() or (shown != null and shown.?.holdsRequest())) .request else null;
}

fn conversationSettled(self: *const Self) bool {
    const shown = self.app_session orelse return true;
    const frontend = shown.frontend orelse return true;
    return self.root.session == null or frontend.atRest();
}

fn keepUpgrade(self: *Self) !void {
    const job = &self.upgrade_job;
    if (!job.life.started()) return;
    defer job.deinit();
    try self.kept.keep(self.init.gpa, job, if (self.caps.drawsUnicode()) .unicode else .ascii);
}

fn disposeSession(self: *Self, left: Left) void {
    if (left.diagrams) |d| {
        if (self.diagram_runtime) |runtime| if (runtime.current == d) {
            runtime.detach();
        };
    }
    defer if (left.diagrams) |d| self.init.gpa.destroy(d);
    if (left.files) |files| {
        inline for (.{ "scratch", "action", "inspection", "details", "parts" }) |name| @field(files, name).close(self.init.io);
        for (files.actions) |file| file.close(self.init.io);
        if (files.pieces) |file| file.close(self.init.io);
    }
    if (left.frontend) |frontend| {
        frontend.deinit();
        self.init.gpa.destroy(frontend);
    }
}

fn settleReads(self: *Self) error{CanonicalStoreFailure}!void {
    self.cancelOpen();
    const action = if (self.confirmation.task.thread != null) self.stepOpen(.{ .completed = self.confirmation.join() }) else .none;
    if (self.search_worker) |*worker| {
        if (worker.task.thread != null) _ = try worker.join().answer();
    }
    if (action == .store_failure) return error.CanonicalStoreFailure;
    std.debug.assert(action == .none);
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
    const answered: anyerror!?Next = if (self.settleReads()) |_| completed else |err| err;
    const saved = self.flushSaves();
    var left = self.app_session;
    self.app_session = null;
    defer if (left) |held| self.disposeSession(held);
    var departure: ?SessionFrontend.Departure = null;
    if (left) |*held| {
        if (held.frontend) |frontend| {
            departure = frontend.settleDeparture(if (overviewEnd(ended, answered, saved, kept, sign_in_ended)) |_| held.ended else |err| err, {});
            if (held.session[0] == 0 and !frontend.isDraft()) held.session = self.opened;
        }
    }
    return self.finishDeparture(ended, answered, saved, kept, sign_in_ended, left, departure);
}

fn overviewEnd(ended: anyerror!void, answered: anyerror!?Next, saved: anyerror!void, kept: anyerror!void, sign_in_ended: anyerror!void) anyerror!void {
    var end: anyerror!void = {};
    for ([_]anyerror!void{ ended, if (answered) |_| {} else |err| err, saved, kept, sign_in_ended }) |step| step catch |err| {
        end = err;
    };
    return end;
}

noinline fn finishDeparture(self: *Self, ended: anyerror!void, answered: anyerror!?Next, saved: anyerror!void, kept: anyerror!void, sign_in_ended: anyerror!void, left: ?Left, departure: ?SessionFrontend.Departure) !?Relaunch {
    var bytes: [view.max_departure_bytes]u8 = undefined;
    var text = std.Io.Writer.fixed(&bytes);
    self.departureText(&text);
    const has_failure = std.meta.isError(overviewEnd(ended, answered, saved, kept, sign_in_ended));
    const guidance = has_failure or self.kept.guidance or self.connection_failures.any() or text.buffered().len != 0 or
        (if (departure) |value| value.has_guidance else left != null);
    if (self.prepared_relaunch) |prepared| {
        self.prepared_relaunch = null;
        var request = prepared;
        if (guidance) {
            if (request.fallback) |fallback| self.init.gpa.free(fallback.receipt);
            request.fallback = null;
            self.departGuided(ended, answered, saved, kept, sign_in_ended, left, departure, text.buffered()) catch |err|
                stderr.diagnostic("rui: leaving this window: {s}\n", .{@errorName(err)});
        } else {
            _ = stderr.writeReceipt(self.kept.relaunchReceipts().previous);
        }
        return request;
    }
    try self.departGuided(ended, answered, saved, kept, sign_in_ended, left, departure, text.buffered());
    return null;
}

noinline fn departGuided(self: *Self, ended: anyerror!void, answered: anyerror!?Next, saved: anyerror!void, kept: anyerror!void, sign_in_ended: anyerror!void, left: ?Left, departure: ?SessionFrontend.Departure, text: []const u8) !void {
    if (self.kept.report != null) _ = stderr.writeReceipt(self.kept.receipt());
    _ = stderr.write(text);
    const reported = self.reportConnectionFailures();
    if (left) |held| {
        try self.leaveFinished(held, departure, overviewEnd(ended, answered, saved, kept, sign_in_ended));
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
    if (!self.connection_failures.any()) return;
    var bytes: [1024]u8 = undefined;
    var output = std.Io.File.stderr().writerStreaming(self.init.io, &bytes);
    try self.writeConnectionFailures(&output.interface);
    try output.interface.flush();
}

fn writeConnectionFailures(self: *const Self, writer: *std.Io.Writer) !void {
    try self.connection_failures.write(writer);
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
    const prospect: ?handoff.Prospect = if (self.prospect) |*retained| prospect: {
        const creation: @import("chat_creation.zig").Saved = .of(&retained.creation);
        break :prospect .{
            .active = draft_open,
            .connection = creation.connection,
            .model = creation.model,
            .effort = creation.effort,
            .workspace = creation.workspace,
            .preferred_effort = creation.preferred_effort,
            .permission = creation.permission,
            .snapshot = retained.input.snapshot,
            .images = try imageNames(temporary, retained.input.images.slice()),
        };
    } else null;
    const image_store = self.images.handoffValue();
    const bytes = try handoff.encode(gpa, .{
        .v = if (prospect != null) 3 else version,
        .store = self.options.store,
        .open = if (open) |*ref| ref else null,
        .overview = .{ .bytes = "", .cursor = 0 },
        .drafts = entries.items,
        .line = self.kept.line.slice(),
        .prospect = prospect,
        .image_store = image_store,
        .window = self.saveWindow(temporary, left),
    });
    errdefer gpa.free(bytes);
    const executable = try std.fmt.allocPrint(gpa, "{s}/bin/rui", .{self.kept.build.?});
    errdefer gpa.free(executable);
    const fallback: ?Relaunch.Fallback = if (self.kept.guidance) null else .{ .receipt = try gpa.dupe(u8, self.kept.relaunchReceipts().fallback), .open = open };
    errdefer if (fallback) |value| gpa.free(value.receipt);
    try self.images.handOver();
    return .{ .executable = executable, .handoff = bytes, .fallback = fallback };
}

fn saveWindow(self: *Self, temporary: std.mem.Allocator, left: ?Left) handoff.Window {
    const saved: WindowView = .{
        .version = 1,
        .width = self.root.preferredWidth(),
        .overview = view.saveView(&self.state, self.app_sessions.shown.first),
        .chat = if (left) |held| .{
            .focus = self.root.windowFocus(),
            .reading = if (held.frontend) |frontend| frontend.readingPosition() else null,
        } else null,
    };
    return saved.encode(temporary);
}

fn restoreWindow(self: *Self, window: handoff.Window) void {
    const saved = WindowView.restore(self.init.gpa, window, &self.state) orelse return;
    self.root.restoreWidth(saved.width);
    self.initial_chat = saved.chat;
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
        const saved_creation: @import("chat_creation.zig").Saved = .{
            .connection = saved.connection,
            .model = saved.model,
            .effort = saved.effort,
            .workspace = saved.workspace,
            .preferred_effort = saved.preferred_effort,
            .permission = saved.permission,
        };
        const creation = saved_creation.restore() catch |err| return switch (err) {
            error.InvalidConnection => error.InvalidHandoffDraft,
            else => |other| other,
        };
        try keepProspect(self, &creation, saved.snapshot, images.slice());
        if (try self.event(.{ .relaunched = .{ .composer_open = saved.active } })) |next| self.initial_next = next;
    }
    if (value.open) |id| self.options.open = id[0..session_id.bytes].*;
    self.restoreWindow(value.window);
}

fn imageNames(arena: std.mem.Allocator, images: []const @import("SessionInput.zig").Image) ![]const []const u8 {
    const names = try arena.alloc([]const u8, images.len);
    for (images, names) |image, *name| name.* = try arena.dupe(u8, &draft_image_store.fileName(image.digest()));
    return names;
}

fn restoreImages(self: *Self, names: []const []const u8) !@import("SessionInput.zig").Images {
    const Input = @import("SessionInput.zig");
    try handoff.checkImageNames(names);
    if (names.len == 0) return .{};
    const store = self.images.store orelse return error.InvalidHandoffDraft;
    const read = try self.init.gpa.alloc(Input.Image, names.len);
    defer self.init.gpa.free(read);
    for (names, read) |name, *image| {
        const digest = try handoff.imageDigest(name);
        const bytes = try store.read(self.init.gpa, self.init.io, digest);
        defer self.init.gpa.free(bytes);
        image.* = try Input.Image.validate(bytes);
        if (!std.mem.eql(u8, &image.digest(), &digest)) return error.InvalidHandoffDraft;
    }
    return Input.Images.of(read);
}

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
    return self.frames.due(awake_ms);
}

fn animationMs(self: *const Self) u64 {
    return self.frames.nowMs(self.init.io);
}

fn bottomWidget(self: *Self) vxfw.Widget {
    return .{ .userdata = self, .drawFn = drawBottom };
}

fn drawSelection(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *Self = @ptrCast(@alignCast(raw));
    return self.app_selection.widget().draw(ctx.withConstraints(.{}, .{ .width = ctx.max.width, .height = @min(1, ctx.max.height.?) }));
}

fn drawBottom(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *Self = @ptrCast(@alignCast(raw));
    const footer = try ctx.arena.create(@import("widgets/Footer.zig"));
    const messages = @import("session_notice.zig");
    const status: ?@import("marks.zig").Say = if (self.holdingList())
        (if (try self.root.switchNotice(ctx.arena)) |words| .attention(words) else .quiet(messages.opening_not_ready.words))
    else
        view.footerNotice(&self.state);
    footer.* = .{
        .left = "",
        .right = view.footerRight(&self.state),
        .notice = if (status) |notice| try @import("session_chrome.zig").noticeLine(ctx.arena, notice, .of(self.caps.drawsUnicode())) else null,
        .style = @import("widget_style.zig").of(self.caps, .{ .colour = .quiet }),
    };
    if (self.state.noticeShown()) |notice| footer.right_style = @import("widget_style.zig").of(self.caps, .{ .colour = notice.colour });
    const notice = try view.noticeSegments(ctx.arena, &self.state, ctx.max.width.?, self.caps);
    var children: [4]vxfw.Widget = undefined;
    var count: usize = 0;
    if (notice) |text| {
        children[count] = try rich(ctx, self.caps, text);
        count += 1;
    }
    if (view.footerShown(&self.state)) {
        children[count] = footer.widget();
        count += 1;
    }
    if (view.showsActions(&self.state)) {
        const width = @import("widgets/RowInset.zig").contentWidth(ctx.max.width.?);
        const line = try view.selectionControls(ctx.arena, &self.state, width, self.caps);
        const rows = try ctx.arena.create([]const GroupedList.Row);
        rows.* = try ctx.arena.dupe(GroupedList.Row, &.{.{ .segments = line.segments, .regions = line.regions }});
        self.app_selection.present(.{ .rows = .of(rows), .caps = self.caps, .on_press = .{ .userdata = self, .pressed = appClick } });
        children[count] = .{ .userdata = self, .drawFn = drawSelection };
        count += 1;
    }
    children[count] = self.app_settings_line.widget();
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
    if (part == .whole) _ = try view.stepWithAllocator(self.init.gpa, &self.state, .{ .launch_size = .{ .size = .{ .width = size.width, .height = size.height }, .wide = app_input.sideBySide(size.width) } });
    const normal = @import("widget_style.zig").of(self.caps, .{});
    self.app_screen.style = normal;
    const list_focused = self.listOrigin();
    const scene: view.Scene = .of(.{
        .whole = part == .whole,
        .first_run_sign_in = self.signInIsFirstRun(),
        .hides_overview = self.state.hidesOverview(),
        .chat_open = part == .list,
        .list_focused = list_focused,
        .on_settings_row = self.root.input.onSettingsRow(),
        .settings_chosen = self.state.selection() == .settings,
        .search_shown = self.search.presentation() != null,
    });
    if (scene.ground) {
        const ground = try vxfw.Surface.init(ctx.cell_arena, self.widget(), size);
        @memset(ground.buffer, .{ .style = normal });
        return ground;
    }
    const host = if (part == .list) null else hostNotice(self);
    const card: ?OverviewLines.Edge = if (size.width >= 2) .{ .lit = scene.keys_here } else null;
    const inner: vxfw.Size = if (card != null) .{ .width = size.width - 2, .height = size.height } else size;
    _ = try view.stepWithAllocator(self.init.gpa, &self.state, .{ .layout = .{
        .size = .{ .width = inner.width, .height = inner.height },
        .sidebar = if (part == .list) self.state.sidebarDays(@import("session_view.zig").localMidnights) else null,
        .list_focused = list_focused and !self.root.input.onSettingsRow(),
        .card = card != null,
        .pending_footer = self.holdingList(),
        .held_origin = self.root.heldOrigin(),
        .publishing_chat = if (self.root.switching) |pending| pending.projection.showing() == .publish and !self.root.input.listFocused() else false,
    } });
    const awake_ms = self.animationMs();
    const frame = awake_ms / view.spin_interval_ms;
    const rows = try ctx.arena.create(SessionRows);
    rows.* = .{ .state = &self.state, .width = @import("widgets/RowInset.zig").contentWidth(inner.width), .caps = self.caps, .frame = frame };
    self.app_sessions.present(.{
        .sidebar = part == .list,
        .view_state = &self.state,
        .mark_order = try self.state.drawnMarkOrder(ctx.arena),
        .selected = if (view.Lines.highlighted(&self.state, !scene.chat_in_front)) |line| @intCast(line) else null,
        .kept = scene.chat_in_front,
        .rows = .{ .userdata = rows, .count = @intCast(view.listLength(&self.state)), .rowFn = SessionRows.row, .countFromFn = SessionRows.count, .findFn = SessionRows.find },
        .edges = .{ .userdata = rows, .lineFn = SessionRows.edge },
        .caps = self.caps,
        .on_press = .{ .userdata = self, .pressed = appClick },
        .on_pointer = .{ .userdata = self, .moved = appPointer },
    });
    self.app_settings_line.present(.{
        .selected = scene.settings_selected,
        .memory = self.state.memoryShown(),
        .run = self.state.upgradeRun(),
        .available = self.state.availableUpgrade(),
        .caps = self.caps,
        .edge = card,
    });
    self.app_screen.input = if (part == .whole or view.showsBottom(&self.state)) self.bottomWidget() else self.app_settings_line.widget();
    self.app_header.caps = self.caps;
    self.app_new_session.present(self.caps, card, scene.search_lit, !scene.chat_in_front);
    const header = try ctx.arena.create(vxfw.BoundedColumn);
    const header_rows = [_]vxfw.Widget{ list_top_space.widget(), self.app_new_session.widget(), self.app_header.widget() };
    header.* = .{
        .before = try ctx.arena.dupe(vxfw.Widget, if (card != null) header_rows[1..] else &header_rows),
        .priority = .top,
    };
    self.app_screen.header = header.widget();
    defer {
        self.app_selection.endFrame();
        self.app_sessions.endFrame();
        self.app_screen.header = null;
        self.app_screen.host = null;
    }
    self.app_screen.host = host;
    self.app_header.drawn = false;
    var surface = try self.app_screen.drawPart(ctx.withConstraints(.{}, .{ .width = inner.width, .height = inner.height }), .whole);
    self.frames.dueAt(view.nextRedrawAt(&self.state, .{
        .first = self.app_sessions.shown.first,
        .end = self.app_sessions.shown.end,
        .header = self.app_header.drawn,
    }, self.caps, awake_ms));
    const owner = if (part == .list) self.listWidget() else self.widget();
    const edge = card orelse {
        surface.widget = owner;
        return surface;
    };
    surface.widget = self.listWidget();
    var boxed = try vxfw.Surface.init(ctx.cell_arena, owner, size);
    @memset(boxed.buffer, .{ .style = normal });
    @import("card_box.zig").box(boxed, self.caps, edge.lit);
    boxed.children = try ctx.arena.dupe(vxfw.SubSurface, &.{.{ .origin = .{ .row = 0, .col = 1 }, .surface = surface }});
    return boxed;
}

const list_top_space: vxfw.Text = .{ .text = " " };

fn failed(self: *const Self, err: anyerror, session: ?view.Reference) anyerror {
    return printFailure(err, self.options.store, session, self.started);
}

pub fn printFailure(err: anyerror, store: []const u8, session: ?view.Reference, started: ?view.Reference) anyerror {
    var bytes: [4 * (protocol.max_store_bytes + protocol.max_session_bytes) + 384]u8 = undefined;
    var notice = std.Io.Writer.fixed(&bytes);
    writeFailure(&notice, err, store, session, started) catch {};
    _ = stderr.write(notice.buffered());
    return err;
}

fn writeFailure(notice: *std.Io.Writer, err: anyerror, store: []const u8, session: ?view.Reference, started: ?view.Reference) !void {
    if (err == error.InvalidTemporaryDirectory)
        try notice.writeAll(if (session == null) "rui: Fix or unset TMPDIR before opening the overview.\n" else "rui: Fix or unset TMPDIR before resuming.\n");
    const reference = session orelse return;
    if (started) |start| if (std.mem.eql(u8, &start, &reference)) try notice.print("\nrui: Created {s}.\n", .{&reference});
    try notice.writeByte('\n');
    try resume_notice.writeResume(notice, store, &reference);
}

test "a failed open names the TMPDIR fix for the overview or a resume, a Session it created, and how to resume the Session" {
    const resume_line = "\nResume: rui session resume --store $'/s' k7m2qx\n";
    const Row = struct { err: anyerror, session: ?view.Reference, started: ?view.Reference, want: []const u8 };
    for ([_]Row{
        .{ .err = error.Unexpected, .session = null, .started = null, .want = "" },
        .{ .err = error.Unexpected, .session = null, .started = "k7m2qx".*, .want = "" },
        .{ .err = error.InvalidTemporaryDirectory, .session = null, .started = null, .want = "rui: Fix or unset TMPDIR before opening the overview.\n" },
        .{ .err = error.InvalidTemporaryDirectory, .session = null, .started = "k7m2qx".*, .want = "rui: Fix or unset TMPDIR before opening the overview.\n" },
        .{ .err = error.Unexpected, .session = "k7m2qx".*, .started = null, .want = resume_line },
        .{ .err = error.Unexpected, .session = "k7m2qx".*, .started = "09azvw".*, .want = resume_line },
        .{ .err = error.Unexpected, .session = "k7m2qx".*, .started = "k7m2qx".*, .want = "\nrui: Created k7m2qx.\n" ++ resume_line },
        .{ .err = error.InvalidTemporaryDirectory, .session = "k7m2qx".*, .started = null, .want = "rui: Fix or unset TMPDIR before resuming.\n" ++ resume_line },
        .{ .err = error.InvalidTemporaryDirectory, .session = "k7m2qx".*, .started = "k7m2qx".*, .want = "rui: Fix or unset TMPDIR before resuming.\n\nrui: Created k7m2qx.\n" ++ resume_line },
    }) |row| {
        var storage: [256]u8 = undefined;
        var out = std.Io.Writer.fixed(&storage);
        try writeFailure(&out, row.err, "/s", row.session, row.started);
        try std.testing.expectEqualStrings(row.want, out.buffered());
    }
}

fn create(init: std.process.Init, options: Options, hooks: Hooks, ops: Operations, interrupted: *client.Cancellation) !*Self {
    const self = try init.gpa.create(Self);
    errdefer init.gpa.destroy(self);
    const storage: *view.Storage = try .create(init.gpa);
    errdefer storage.destroy(init.gpa);
    self.* = .{
        .init = init,
        .memory_override = process_memory.testOverride(init.environ_map.get("RUI_TEST_MEMORY_BYTES")),
        .options = options,
        .hooks = hooks,
        .ops = ops,
        .state = undefined,
        .storage = storage,
        .caps = terminal.Environment.read(init.environ_map).caps(),
        .interrupted = interrupted,
    };
    self.root = .{ .settings_control = self.app_settings_line.widget(), .settings_activate = OverviewLines.Settings.activate, .main_presentation = .{ .context = self, .close = closeMainPresentation }, .presentation_hold = .{ .context = self, .held = prepareFrame }, .pointer_free = .{ .context = self, .free = appPointerFree }, .list_entered = .{ .context = self, .entered = appListEntered }, .frame_drawn = .{ .context = self, .drawn = frameDrawn }, .overview = self.widget(), .overview_keys = .{ .context = self, .take = appKey, .takes_text = takesListText }, .search = &self.search, .list = self.listWidget(), .settings_page = .{ .backend = self.settingsBackend(), .version = @import("build_identity.zig").version() }, .input = .{ .area = .list, .layer = if (options.sign_in) .{ .sign_in = .{ .over = .main } } else .main } };
    if (init.environ_map.get("RUI_TEST_SETTLE") != null) self.root.settle = .{ .context = self, .report = reportSettled, .explain = explainSettle };
    self.sign_in = .{ .clipboard = &self.clipboard, .init = init, .activate = hooks.activate, .ready = hooks.ready, .scratch = hooks.scratch, .userdata = self, .on_done = signedIn, .on_named = addNamed, .on_close = closeSignIn, .caps = &self.caps };
    try self.sign_in.open(options.selectors, options.store);
    self.root.sign_in = self.sign_in.widget();
    self.app_screen = .{ .content = &self.app_sessions, .input = self.bottomWidget(), .userdata = self, .on_event = appEvent };
    self.app_header = .{ .state = &self.state };
    self.app_new_session = .{ .state = &self.state, .userdata = self, .on_click = appClick, .on_pointer = .{ .userdata = self, .moved = appPointer } };
    self.app_settings_line = .{ .props = .{ .caps = self.caps }, .userdata = self, .on_click = appClick };
    self.app_sessions.present(.{ .caps = self.caps, .on_press = .{ .userdata = self, .pressed = appClick }, .on_pointer = .{ .userdata = self, .moved = appPointer } });
    self.app_sessions.on_presence = .{ .userdata = self, .changed = appPresence };
    self.state.init(storage, .{ .home = options.home, .login_at = options.login_at, .default = options.default });
    self.confirmation.task.on_complete = .{ .context = &self.reader_wake, .notify = notifyReader };
    self.state.search = &self.search;
    if (options.launch) |launch| self.host.apply(.{ .launched = launch });
    return self;
}

fn closeMainPresentation(raw: *anyopaque) void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (self.app_session) |left| if (left.frontend) |frontend| frontend.closePresentation();
}

fn openSignIn(self: *Self, ctx: *vxfw.EventContext) !void {
    if (self.sign_in.task.thread != null) return error.DefaultsUnavailable;
    if (!view.admitsDefaultsEdit(&self.state) or self.defaultsSave() == .pending or self.queuedOrRunning(.sign_out) != null) return error.DefaultsUnavailable;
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
    return self.root.input.firstRunSignIn(self.state.defaultChoice() != null);
}

fn closeSignIn(raw: *anyopaque, ctx: *vxfw.EventContext) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (self.signInIsFirstRun()) return;
    try self.root.closeSignIn(ctx);
}

fn addNamed(raw: *anyopaque, ctx: *vxfw.EventContext, choice: @import("sign_in.zig").Named) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    try self.root.addNamedConnection(ctx, choice);
}

fn signedIn(raw: *anyopaque, ctx: *vxfw.EventContext, activation: SignIn.Activation) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    const first_run = self.signInIsFirstRun();
    if (!std.mem.eql(u8, self.options.store, activation.store.slice())) {
        std.debug.assert(self.worker.thread == null);
        self.cancelOpen();
        self.signed_in_store = activation.store;
        self.options.store = self.signed_in_store.slice();
    }
    const settings = self.root.input.settingsOpen();
    try self.appNext(ctx, try self.event(.{ .signed_in = .{
        .at_s = self.realMs() / 1000,
        .binding = if (settings) null else Options.chatDefault(activation.binding),
        .default_failed = activation.default_failed,
    } }));
    try self.root.signedIn(ctx);
    if (settings) return;
    if (first_run) _ = try self.event(.{ .presentation_start = self.animationMs() });
    if (self.root.session == null) try ctx.requestFocus(self.widget());
}

pub fn saveDefaults(self: *Self, edit: preferences.Edit) !void {
    if (!view.admitsDefaultsEdit(&self.state) or self.defaultsSave() == .pending or self.commands.full()) return error.DefaultsUnavailable;
    const owned = try DefaultsEdit.init(self.init.gpa, edit);
    self.queue(.{ .defaults = owned });
}

fn queuedOrRunning(self: *const Self, kind: Commands.Kind) ?Job {
    return self.commands.custody(if (self.worker.thread != null) self.job else null, kind);
}

fn defaultsSave(self: *const Self) AppSettings.SaveState {
    if (self.queuedOrRunning(.defaults) != null) return .pending;
    const written = self.state.defaultsWritten() orelse return .idle;
    return if (written) .saved else .failed;
}

fn admitsUpgrade(self: *const Self) bool {
    if (self.root.switching != null or self.state.hasLeft()) return false;
    const shown = self.app_session orelse return true;
    const frontend = shown.frontend orelse return true;
    return frontend.admitsUpgrade();
}

pub fn startUpgrade(self: *Self) !void {
    if (!self.admitsUpgrade()) return error.UpgradeUnavailable;
    const next = try self.event(.start_upgrade);
    std.debug.assert(next == null);
}

fn localConnections(self: *const Self) provider_selection.Readinesses {
    return self.hooks.ready(self.init, self.options.store);
}

fn settingsBackend(self: *Self) AppSettings.Backend {
    const Callbacks = struct {
        fn owner(raw: *anyopaque) *Self {
            return @ptrCast(@alignCast(raw));
        }
        fn read(raw: *anyopaque) !@import("settings_read.zig").Stored {
            const overview = owner(raw);
            const defaults = try preferences.load(overview.options.home);
            const local = overview.localConnections();
            if (overview.connections_seen != null and overview.state.followsDefaults()) try overview.resolveNewChat(defaults, local);
            return .{ .values = defaults, .local = local };
        }
        fn pickStartupModel(raw: *anyopaque, ctx: *vxfw.EventContext, provider: view.Provider, id: []const u8) !void {
            const overview = owner(raw);
            const model = try protocol.Bounded(protocol.max_model_bytes).from(id);
            try overview.appNext(ctx, try overview.event(.{ .startup_model_picked = .{ .provider = provider, .model = model } }));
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
        fn checkUpdates(raw: *anyopaque) void {
            const overview = owner(raw);
            overview.release_watch.ask(overview.animationMs());
        }
        fn signIn(raw: *anyopaque, ctx: *vxfw.EventContext, entry: @import("sign_in.zig").Entry) !void {
            try owner(raw).openSignIn(ctx);
            owner(raw).sign_in.state = .init(entry);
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
        fn mcp(raw: *anyopaque, command: []const u8) !void {
            const overview = owner(raw);
            if (overview.state.hasLeft()) return error.Closing;
            try overview.commands.add(.{ .mcp = command });
        }
        fn openLink(raw: *anyopaque, url: []const u8) !void {
            const init = owner(raw).init;
            const opener = @import("os").linkOpener(init.environ_map) orelse return error.NoBrowser;
            try opener.open(init.io, url);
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
        fn editConnection(raw: *anyopaque, request: *connection_editor.Request) !void {
            const overview = owner(raw);
            if (overview.state.hasLeft() or overview.commands.full()) return error.ConnectionSettingsBusy;
            const receipt = try overview.connection_failures.reserve(overview.init.gpa);
            overview.queue(.{ .connection_edit = .{ .request = request, .kind = std.meta.activeTag(request.change.?), .receipt = receipt } });
        }
        fn signOut(raw: *anyopaque, target: AppSettings.SignOutTarget) !void {
            const overview = owner(raw);
            if (overview.state.hasLeft() or overview.sign_in.task.thread != null or overview.queuedOrRunning(.sign_out) != null) return error.ConnectionSettingsBusy;
            try overview.commands.add(.{ .sign_out = target });
        }
        fn checkDraftConnection(raw: *anyopaque, ticket: u64, request: *connection_editor.Request) !void {
            const overview = owner(raw);
            if (overview.state.hasLeft() or overview.commands.full()) return error.ConnectionSettingsBusy;
            overview.queue(.{ .connection_check = .{ .ticket = ticket, .request = request } });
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
        fn checkConnection(raw: *anyopaque, name: @import("connection_name.zig").Name) void {
            view.checkConnection(&owner(raw).state, name);
        }
        fn restartHost(raw: *anyopaque) void {
            const overview = owner(raw);
            if (overview.state.hasLeft()) return;
            overview.commands.add(.restart) catch return;
        }
        fn restartOf(raw: *anyopaque) AppSettings.Restart {
            const overview = owner(raw);
            const shown: AppSettings.RestartView = if (overview.queuedOrRunning(.restart) != null) .running else if (overview.restarted) |category| .{ .done = category } else .idle;
            return .{ .view = shown, .words = overview.restart_words.slice() };
        }
        fn connectionCheck(raw: *anyopaque, name: @import("connection_name.zig").Name) Refresh.Check {
            return view.connectionCheck(&owner(raw).state, name);
        }
    };
    return .{ .context = self, .read = Callbacks.read, .save = Callbacks.save, .save_state = Callbacks.saveState, .profiling = .{ .io = self.init.io, .home = self.options.home }, .upgrade = Callbacks.upgrade, .upgrade_facts = upgradeValue, .check_updates = Callbacks.checkUpdates, .caps = Callbacks.caps, .models = modelsSnapshot, .ask_models = askModels, .pick_startup_model = Callbacks.pickStartupModel, .sign_in = Callbacks.signIn, .memory = memoryValue, .connections = Callbacks.connections, .mcp = .{ .clipboard = &self.clipboard, .allocator = self.init.gpa, .context = self, .submit = Callbacks.mcp, .open_link = Callbacks.openLink }, .ask_connections = Callbacks.askConnections, .edit_connections = if (platform.resolveClientSelection(self.options.store) == .directory) .{ .allocator = self.init.gpa, .file = .{ .init = self.init, .named = self.options.selectors.store != null or self.init.environ_map.contains("RUI_STORE"), .store = self.options.store, .clipboard = &self.clipboard }, .detail = Callbacks.connectionDetail, .submit = Callbacks.editConnection, .check = .{ .submit = Callbacks.checkDraftConnection, .cancel = Callbacks.cancelDraftConnectionCheck } } else null, .sign_out = if (platform.resolveClientSelection(self.options.store) == .directory) Callbacks.signOut else null, .check_connection = Callbacks.checkConnection, .check_of = Callbacks.connectionCheck, .restart_host = Callbacks.restartHost, .restart_of = Callbacks.restartOf, .seconds = Callbacks.seconds };
}

fn destroy(self: *Self) void {
    self.root.endSwitch();
    std.debug.assert(self.confirmation.task.thread == null);
    if (self.search_worker) |*search_worker| search_worker.deinit();
    self.search.deinit(self.init.gpa);
    self.root.closeSettingsReference();
    self.connection_failures.deinit(self.init.gpa);
    self.sign_in.deinit();
    self.session_drafts.deinit(self.init.gpa);
    if (self.prospect) |retained| retained.input.deinit(self.init.gpa);
    self.closeImageStore();
    std.debug.assert(self.worker.thread == null);
    self.upgrade_job.deinit();
    self.release_watch.deinit();
    self.kept.deinit(self.init.gpa);
    self.job.deinit(self.init.gpa);
    for (self.commands.queued()) |job| job.deinit(self.init.gpa);
    self.closeLine();
    if (self.scratch) |file| file.close(self.init.io);
    self.storage.destroy(self.init.gpa);
    self.models_menu.deinit(self.init.gpa);
    self.answer.deinit(self.init.gpa);
    self.init.gpa.destroy(self);
}

const Ending = union(enum) { overview, conversation: Left };

const Next = union(enum) { leave, upgrade_ended: session_upgrade.Outcome, open: view.Opening.Destination, open_settings, open_search, choose_startup_model: view.Provider, compose: Composer, focus_chat, new_session };

const Composer = union(enum) { kept, fresh: ?view.Default };

fn event(self: *Self, value: view.Event) error{OutOfMemory}!?Next {
    return (try self.eventResult(value)).next;
}

fn menuRead(self: *Self, menu: model_picker.Menu) error{OutOfMemory}!?Next {
    var owned = menu;
    return self.menuAnswered(.{ .models = .{ .menu = .of(&owned) } }, &owned);
}

fn menuAnswered(self: *Self, value: view.Event, menu: *model_picker.Menu) error{OutOfMemory}!?Next {
    const before = modelsSnapshot(self).revision;
    defer if (modelsSnapshot(self).revision != before) {
        self.models_menu.deinit(self.init.gpa);
        self.models_menu = menu.*;
    } else menu.deinit(self.init.gpa);
    return self.event(value);
}

const EventResult = struct { next: ?Next = null, intent_admission: view.IntentAdmission = .refused };

fn eventResult(self: *Self, value: view.Event) !EventResult {
    const held_host = self.state.holdsHost();
    const effects = try view.stepWithAllocator(self.init.gpa, &self.state, value);
    if (self.state.upgrading()) _ = self.searchStep(.supersede_activation);
    if (self.state.upgrading() or self.state.hasLeft()) self.cancelOpen();
    if (held_host and !self.state.holdsHost()) {
        self.host.apply(.released);
        self.queueHost(null);
    }
    return self.runEffects(effects);
}

fn runEffects(self: *Self, effects: view.Effects) !EventResult {
    if (effects.remember_chat) |remember| try self.rememberConfirmed(remember);
    return self.runQueued(effects);
}

fn runQueued(self: *Self, effects: view.Effects) EventResult {
    var next: ?Next = null;
    for (effects.slice()) |effect| switch (effect) {
        .open_settings => next = .open_settings,
        .open_search => next = .open_search,
        .choose_startup_model => |provider| next = .{ .choose_startup_model = provider },
        .compose => |binding| next = .{ .compose = .{ .fresh = binding } },
        .compose_kept => next = .{ .compose = .kept },
        .drop_prospect => self.dropProspect(),
        .focus_chat => next = .focus_chat,
        .new_session => next = .new_session,
        .list => |request| {
            self.walk = .start(request);
            self.queue(.list);
        },
        .continue_list => self.queue(.list),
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
        .list_models => |mode| self.queue(.{ .models = .{ .list = mode } }),
        .open => |reference| next = .{ .open = .{ .reference = reference } },
        .exit => return .{ .next = .leave, .intent_admission = effects.intent_admission },
    };
    self.sendStatuses();
    return .{ .next = next, .intent_admission = effects.intent_admission };
}

fn sendStatuses(self: *Self) void {
    if (!self.state.statusesDue()) return;
    const out = self.attention;
    switch (self.state.statusWork((preferences.load(self.options.home) catch preferences.Values{}).notifies())) {
        .none => {},
        .clear => {
            out.clear() catch return;
            self.state.statusesCleared();
        },
        .forget => self.state.statusesCleared(),
        .send => {
            var records = self.state.unsettledStatuses();
            while (records.next()) |record| {
                if (out.report(&record.reference, record.name, record.status) catch return) self.state.statusTaken(record.taken());
            }
        },
    }
}

fn queue(self: *Self, job: Job) void {
    self.commands.add(job) catch unreachable;
}

fn dispatch(self: *Self, jobs: enum { all, lent }) !void {
    const now = std.Io.Clock.Timestamp.now(self.init.io, .awake).raw.nanoseconds;
    const refresh = self.state.modelRefreshOpportunity(now, !self.commands.empty() or self.worker.thread != null);
    if (self.worker.thread != null) return;
    const next: Job = while (self.commands.next(jobs == .lent)) |job| {
        if (job != .list) break job;
        var effects: view.Effects = .{};
        if (self.state.admitListBatch(&effects)) break job;
        _ = try self.runEffects(effects);
    } else if (refresh) |value|
        .{ .models = .{ .refresh = value } }
    else if (view.lookupModel(&self.state, &self.models_menu, self.modelTarget())) |lookup|
        .{ .models = .{ .resolve = lookup } }
    else
        return;
    self.job.deinit(self.init.gpa);
    self.job = next;
    self.worker.start(self.init.io, self, work) catch |err| {
        if (next == .mcp or next == .connection_edit or next == .connection_detail or next == .saved_connections or next == .connection_check or next == .sign_out) {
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
            const recording = @import("profile.zig");
            const start = recording.begin();
            var attempt: u64 = 0;
            if (start != 0) {
                self.init.io.random(std.mem.asBytes(&attempt));
                if (dial.retry) recording.span(start, .line_retry, attempt, 0);
            }
            defer if (start != 0) {
                recording.end(start, .line_dial, attempt);
                recording.span(start, .host_unavailable, attempt, 0);
            };
            self.answer = .{ .dialed = .{ .refused = .other } };
            self.answer.dialed = try self.ops.dial(self, requests, if (dial.instance) |*id| id else null);
        },
        .start_host => |start| {
            if (start.restore) self.ops.restore_settings(self) catch |err| {
                self.answer = .{ .start_host = .{ .launch = .{ .failed = .{ .kind = .restore_failed, .err = err } }, .read = self.ops.host(self) } };
                return;
            };
            const launch = self.ops.start_host(self);
            self.answer = .{ .start_host = .{ .launch = launch, .read = self.ops.host(self) } };
        },
        .list => {
            self.answer = .{ .list = .{ .walk = self.walk, .batch = .init(self.init.gpa), .fetched = undefined } };
            try self.readList(requests, &self.answer.list);
        },
        .archived => |read| {
            self.answer = .{ .archived = undefined };
            if (try self.ops.window(self, requests, .{ .cursor = read.from, .rows = read.rows }, &self.answer.archived)) |failure| return failure.err();
        },
        .lines => |reads| {
            self.answer = .{ .lines = @splat(.{}) };
            for (reads.slice(), self.answer.lines[0..reads.len]) |read, *line|
                try line.record(try self.ops.first_line(self, requests, &read.reference, read.position, read.content, &line.bytes));
        },
        .stop => |*reference| {
            self.answer = .{ .reply = .refused(view.unanswered(.stop)) };
            try self.ops.stop(self, requests, .{ .store = self.options.store, .session = reference }, &self.answer.reply);
        },
        .stop_action => |*request| {
            self.answer = .{ .reply = .refused(view.unanswered(.stop_action)) };
            try self.ops.stop_action(self, requests, .{ .store = self.options.store, .session = &request.reference, .action_id = request.action }, &self.answer.reply);
        },
        .pin => |*request| {
            self.answer = .{ .reply = .refused(view.unanswered(.pin)) };
            try self.ops.pin(self, requests, .{ .store = self.options.store, .session = &request.reference, .pinned = request.pinned }, &self.answer.reply);
        },
        .archive => |*request| {
            self.answer = .{ .reply = .refused(view.unanswered(.archive)) };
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
            const readiness = self.localConnections();
            self.answer = .{ .defaults = try preferences.update(self.options.home, edit.edit, &readiness) };
        },
        .restart => self.answer = .{ .restarted = try self.ops.restart(self, requests) },
        .mcp => |command| self.answer = .{ .mcp = try @import("mcp_client.zig").request(self.init.io, self.init.gpa, self.options.store, command) },
        .saved_connections => self.answer = .{ .saved_connections = self.readSavedConnections() },
        .connection_detail => |request| {
            var failure: @import("start_report.zig").Failure = .init(.settings_invalid, "Host settings could not be read.");
            const detail = @import("host_start.zig").inspectSavedConnection(self.init, self.options.store, request.target.name, self.init.gpa, &failure);
            self.answer = .{ .connection_detail = if (detail) |found| .{ .found = found } else |err| .{ .failed = .of(err, failure) } };
        },
        .connection_check => |check| self.answer = .{ .connection_check = try check.request.check(self.init, self.options.store, context.cancellation.?) },
        .sign_out => |method| self.answer = .{ .signed_out = @import("provider_login.zig").logoutBuiltin(self.init, method) },
        .connection_edit => |edit| {
            const result = edit.request.execute(self.init, self.options.store);
            self.answer = .{ .connection_edit = .{ .result = result, .saved = self.readSavedConnections() } };
        },
    }
}

fn readList(self: *Self, requests: client.Requests, list: *@FieldType(Answer, "list")) !void {
    const started = std.Io.Clock.Timestamp.now(self.init.io, .awake).raw.nanoseconds;
    while (true) {
        try requests.check();
        if (try self.ops.list(self, requests, list.walk.traversal.cursor, list.walk.traversal.archive, &list.fetched)) |failure| return failure.err();
        var rows: [view.max_page_rows]view.Listed = undefined;
        try list.batch.add(list.walk.page(&list.fetched, &rows));
        if (list.batch.done(std.Io.Clock.Timestamp.now(self.init.io, .awake).raw.nanoseconds - started, list.walk.budget_ns)) return;
        if (self.commands.waitingAcrossThreads()) return;
    }
}

fn readSavedConnections(self: *const Self) ?SavedConnections {
    var failure: @import("start_report.zig").Failure = undefined;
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
    const applying = timing.begin();
    defer timing.end(applying, .task_apply, 0);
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
            self.walk = answer.list.walk;
            return self.event(.{ .list = .{ .page = answer.list.batch.page() } });
        },
        .archived => |read| {
            outcome catch return self.event(.{ .archived = .{ .read = read, .page = null } });
            var rows: [session_list.max_window_rows]view.Listed = undefined;
            const page = view.ArchivedPage.of(&answer.archived, &rows);
            return self.event(.{ .archived = .{ .read = read, .page = page } });
        },
        .lines => |reads| for (reads.slice(), answer.lines[0..reads.len]) |read, *line| {
            if (try self.event(.{ .first_line = line.firstLine(read) })) |next| return next;
        },
        .stop => |reference| return self.event(.{ .stop = .{ .reference = reference, .outcome = answer.reply.result() } }),
        .stop_action => |request| {
            return self.event(.{ .stop_action = .{ .request = request, .outcome = answer.reply.result() } });
        },
        .pin => |request| return self.event(.{ .pin = .{ .request = request, .outcome = answer.reply.result() } }),
        .archive => |request| {
            const result: view.ArchiveResult = .{ .request = request, .outcome = answer.reply.result() };
            if (self.app_session) |attached| if (attached.frontend) |frontend| frontend.archiveAnswered(result);
            return self.event(.{ .archive = result });
        },

        .models => |model_job| switch (model_job) {
            .resolve => |lookup| return self.event(.{ .model_resolved = lookup.complete(if (outcome) |_| &answer.menu.value else |err| err) }),
            .list => {
                outcome catch |err| return self.event(.{ .models = .failed(err) });
                const menu = answer.menu.value;
                answer.* = .none;
                return self.menuRead(menu);
            },
            .refresh => |issued| {
                const now = std.Io.Clock.Timestamp.now(self.init.io, .awake).raw.nanoseconds;
                var menu: model_picker.Menu = if (outcome) |_| answer.model_refresh.menu else |_| .{};
                const reply: ?view.ModelRefreshAnswer = if (outcome) |_| .{
                    .ticket = .{ .instance = answer.model_refresh.ticket.instance, .generation = answer.model_refresh.ticket.generation },
                    .status = answer.model_refresh.status,
                    .cause = answer.model_refresh.cause,
                    .menu = .of(&menu),
                } else |_| null;
                answer.* = .none;
                return self.menuAnswered(.{ .model_refresh = .{ .work = issued, .at_ns = now, .reply = reply } }, &menu);
            },
        },
        .mcp => self.root.updateConnections(.{ .mcp = if (outcome) |_| answer.mcp else |err| err }),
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
                self.connection_failures.record(edit.receipt, result.answered.failed);
            } else self.connection_failures.release(edit.receipt);
            self.root.updateConnections(.{ .edited = .{ .kind = edit.kind, .result = result } });
            if (self.state.hasLeft()) if (result.departureError()) |err| return err;
        },
        .sign_out => |target| {
            const result = if (outcome) |_| answer.signed_out else |err| err;
            self.root.updateConnections(.{ .signed_out = .{ .target = target, .result = result } });
            if (self.state.hasLeft()) if (chatgpt_plan_login.Ended.departureError(result)) |err| return err;
        },
        .restart => {
            if (outcome) |_| {
                self.restart_words = answer.restarted.words;
                self.restarted = answer.restarted.category;
                if (self.state.hasLeft()) {
                    if (answer.restarted.failure) |err| return err;
                } else self.queueHost(null);
            } else |err| {
                self.restart_words.set("could not restart the Host") catch unreachable;
                self.restarted = .failed;
                if (self.state.hasLeft()) return err;
            }
        },
        .defaults => |change| {
            const save = view.DefaultsWrite.of(outcome, self.state.hasLeft());
            const published = if (save.written) answer.defaults else null;
            if (save.saved and change.edit.changesChatDefaults()) try self.applySavedDefault(published);
            const ended = try self.event(.{ .defaults_written = save.written });
            std.debug.assert(ended == null);
            if (save.departure) |err| return err;
        },
    }
    return null;
}

fn applySavedDefault(self: *Self, published: ?preferences.Values) !void {
    const defaults = published orelse preferences.load(self.options.home) catch return;
    try self.resolveNewChat(defaults, self.localConnections());
}

fn resolveNewChat(self: *Self, defaults: preferences.Values, local: provider_selection.Readinesses) !void {
    const snapshot: new_session_selection.Snapshot = .{ .intent = self.options.selectors, .defaults = defaults };
    const served = if (self.connections_seen) |*seen| &seen.facts else null;
    const binding = snapshot.choose(null, .new_chat, .init(local, served)) catch null;
    try self.setNextDefault(Options.chatDefault(binding));
}

fn setNextDefault(self: *Self, binding: ?view.Default) !void {
    const next = try self.event(.{ .defaults_saved = binding });
    std.debug.assert(next == null);
}

fn listModels(self: *Self, requests: client.Requests, gpa: std.mem.Allocator, model_job: ModelWork) !ModelBody {
    const attempt, const ticket, const deadline = switch (model_job) {
        .list, .resolve => {
            const bytes = try requests.modelList(self.options.store, gpa, if (model_job == .resolve)
                .{ .resolve = model_job.resolve.target }
            else
                .{ .menu = model_job.list });
            defer gpa.free(bytes);
            return .{ .ready = .{ .menu = try protocol_reply.modelList(gpa, bytes) } };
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
    const result = try self.eventResult(.{ .conversed = .{ .reference = self.opened, .work = kind, .input = input } });
    std.debug.assert(result.next == null);
    try self.dispatch(.lent);
    return result.intent_admission;
}

fn observed(raw: *anyopaque, read: session_list.Snapshot, opening: bool) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    const next = try self.event(.{ .observed = .{ .reference = self.opened, .read_version = read.read_version, .work = read.work, .opening = opening } });
    std.debug.assert(next == null);
}

fn service(raw: *anyopaque) !bool {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (self.state.upgradeBlocks()) return false;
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
    if (self.confirmation.task.thread != null) return false;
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
                .open_settings, .open_search, .choose_startup_model, .compose, .focus_chat, .new_session, .upgrade_ended => unreachable,
            };
        }
    }
    return self.worker.thread == null and self.commands.empty();
}

fn memoryValue(raw: *anyopaque) ?view.Memory {
    const self: *Self = @ptrCast(@alignCast(raw));
    return self.state.memoryShown();
}

fn modelTarget(self: *const Self) ?model_picker.Target {
    if (self.state.hasLeft() or self.state.upgrading()) return null;
    if (self.root.input.settingsOpen()) return self.root.settings_page.modelTarget();
    const open = self.app_session orelse return null;
    return (open.frontend orelse return null).modelTarget();
}

fn modelsSnapshot(raw: *anyopaque) @import("model_choice.zig").Snapshot {
    const self: *Self = @ptrCast(@alignCast(raw));
    return view.models(&self.state, &self.models_menu);
}

fn chatReads(raw: *anyopaque) view.ChatReads {
    const self: *Self = @ptrCast(@alignCast(raw));
    return self.state.chatReads();
}

fn takeChatRead(raw: *anyopaque) ?host_link.Ticket {
    const self: *Self = @ptrCast(@alignCast(raw));
    return self.state.takeChatRead();
}

fn askModels(raw: *anyopaque, request: view.ModelRequest) void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (view.requestModels(&self.state, request)) |mode| self.queue(.{ .models = .{ .list = mode } });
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
        .done, .accepted => .saved,
        .failed, .unknown, .not_sent => .failed,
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

fn leaveFinished(self: *Self, left: Left, settled: ?SessionFrontend.Departure, overview: anyerror!void) !void {
    const session: ?[]const u8 = if (left.session[0] != 0) &left.session else null;
    const departure: ?SessionFrontend.Departure = if (left.frontend) |frontend| written: {
        frontend.writeDeparture(settled.?);
        break :written settled.?;
    } else null;
    const leave = SessionFrontend.Close.of(if (left.ended) |_| {} else |err| err, overview, departure);
    switch (leave.notice) {
        .none => {},
        .guide => TerminalApp.detached(self.options.store, session, departure.?.action),
        .hint => return self.failed(leave.err.?, if (session != null) left.session else null),
    }
    if (leave.err) |err| return err;
}

fn takeHostRead(self: *Self, read: HostRead, asked: ?host_link.Ticket) !?Next {
    self.host.apply(.{ .read = read.observation });
    const routes_changed = if (read.connections) |*latest| self.connections_seen == null or !self.connections_seen.?.sameRoutes(latest) else false;
    self.connections_seen = read.connections;
    const refresh_default = self.state.followsDefaults() and !self.signInIsFirstRun();
    if (routes_changed and self.options.home.len != 0 and (refresh_default or self.root.input.settingsOpen())) {
        self.root.updateConnections(.routes_changed);
    }
    if (read.memory) |memory| _ = try self.event(.{ .memory = memory });
    if (try self.event(.{ .host = read.observation.facts() })) |next| return next;
    const ticket = asked orelse return null;
    return self.event(.{ .host_seen = .{
        .ticket = ticket,
        .seen = read.observation.restartSeen(),
        .instance = read.observation.instance(),
        .start_available = !self.hostStarting() and self.host.launchNext() != null,
    } });
}

fn runLink(self: *Self, effect: host_link.Effect) void {
    switch (effect) {
        .dial => |dial| {
            self.closeLine();
            self.queue(.{ .dial = dial });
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
    return self.queuedOrRunning(.start_host) != null;
}

const HostState = host_facts.HostFacts.Shown;

fn hostLine(state: HostState) struct { mark: marks.Mark, words: []const u8 } {
    return switch (state) {
        .ready => .{ .mark = .finished, .words = "Host ready" },
        .stopped => .{ .mark = .stopped, .words = "Host stopped" },
        .paused => .{ .mark = .stopped, .words = "Host paused" },
        .incompatible => .{ .mark = .stopped, .words = "Host is a different Rui version" },
        .unreadable => .{ .mark = .stopped, .words = "Host unreachable" },
        .starting => .{ .mark = .active, .words = "Host starting" },
    };
}

fn hostState(self: *const Self) HostState {
    return self.host.shown(self.state.upgrading(), self.hostStarting());
}

fn tickSeen(self: *const Self) host_facts.Changed {
    return self.host.seen(self.state.revision(), self.state.upgrading(), self.hostStarting());
}

fn hostHeld(raw: *anyopaque) bool {
    const self: *Self = @ptrCast(@alignCast(raw));
    return self.host.held();
}

fn hostLost(raw: *anyopaque) void {
    const self: *Self = @ptrCast(@alignCast(raw));
    self.host.apply(.lost);
    var effects: view.Effects = .{};
    self.state.hostLost(&effects);
    const ran = self.runQueued(effects);
    std.debug.assert(ran.next == null);
}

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
    if (self.hostState() == .ready and self.host.failedStart() == null) {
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
            _ = try requestStart(raw, ctx, index == 1);
            break;
        };
        ctx.consumeEvent();
    }
}

fn drawHostNotice(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *Self = @ptrCast(@alignCast(raw));
    const state = self.hostState();
    const line = hostLine(state);
    const detail: ?*const HostLaunch = if (self.state.holdsHost() or state == .incompatible or state == .unreadable) null else self.host.failedStart();
    const mark = marks.marks.get(if (detail != null and detail.?.* == .failed) .failed else line.mark);
    const key = if (self.hostNext()) |next| if (self.root.session != null) host_facts.nextLabel(next) else @tagName(next) else "";
    const script: glyphs.Script = .of(self.caps.drawsUnicode());
    const between = glyphs.get(script).separator;
    const parts = .{ if (self.caps.drawsUnicode()) mark.unicode else mark.ascii, line.words, if (key.len == 0) "" else between, key };
    const display_text = @import("display_text.zig");
    const max_width = ctx.max.width.?;
    const restore = self.hostNext() != null and detail != null and detail.?.* == .failed and detail.?.failed.restore();
    const tail: []const u8 = if (restore) try std.mem.concat(ctx.arena, u8, &.{ between, "restore" }) else "";
    const reason = if (detail) |launch| try hostNoticeWords(ctx.arena, launch) else "";
    const short_words = if (detail != null and detail.?.* == .failed) detail.?.failed.words() else reason;
    const candidates = [_]struct { notice: []const u8, tail: []const u8 }{
        .{ .notice = reason, .tail = tail },
        .{ .notice = short_words, .tail = tail },
        .{ .notice = "", .tail = tail },
        .{ .notice = short_words, .tail = "" },
        .{ .notice = "", .tail = "" },
    };
    var words: []const u8 = "";
    var restore_shown = false;
    for (candidates[0..if (key.len == 0) 2 else candidates.len]) |candidate| {
        words = try hostNoticeLine(ctx.arena, parts, candidate.notice, candidate.tail, script);
        restore_shown = candidate.tail.len != 0;
        if (display_text.width(words, .terminal) <= max_width) break;
    }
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

fn hostNoticeLine(arena: std.mem.Allocator, parts: anytype, notice: []const u8, tail: []const u8, script: glyphs.Script) std.mem.Allocator.Error![]const u8 {
    const line = try std.fmt.allocPrint(arena, "{s} {s}{s}{s}{s}{s}{s}", .{ parts[0], parts[1], if (notice.len == 0) "" else glyphs.get(script).separator, notice, parts[2], parts[3], tail });
    var out: std.Io.Writer = .fixed(try arena.alloc(u8, line.len));
    glyphs.project(&out, line, script) catch unreachable;
    return out.buffered();
}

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
    switch (try @import("host_start.zig").restoreApplied(self.init, self.options.store)) {
        .restored, .unchanged => {},
        .no_checkpoint => return error.NoAppliedSettings,
    }
}

fn hostFacts(self: *Self) HostRead {
    const status = client.hostStatus(self.init.io, .{ .selected = self.options.store }, null);
    const seen: ?@TypeOf(status.ready) = if (status == .ready) status.ready else null;
    const observation: host_facts.Observation = switch (status) {
        .ready => |host| .{ .ready = .{
            .facts = .{ .instance = host.instance, .started_at = host.started_at, .slots = host.active_capacity, .slots_in_use = host.custody_occupied, .served = @import("connection_limits.zig").servedNames(host.capabilities.connections.slice()), .limited = @import("connection_limits.zig").limitedNames(host.capabilities.connections.slice(), @intCast(@max(std.Io.Clock.real.now(self.init.io).toSeconds(), 0))) },
            .paused = host.paused,
        } },
        .unavailable => .{ .stopped = platform.StoreLease.lastStop(self.init.io, self.options.store) },
        .fenced, .owned_unavailable => .unavailable,
        .incompatible => .incompatible,
        .access_failure => .unreadable,
    };
    const connections: ?AppSettings.ConnectionsSnapshot = switch (observation) {
        .ready => if (seen) |host| .{ .facts = host.capabilities.connections, .now = @intCast(@max(std.Io.Clock.real.now(self.init.io).toSeconds(), 0)) } else null,
        else => null,
    };
    return .{ .observation = observation, .memory = self.liveMemory(if (observation.facts()) |host| host.started_at else null), .connections = connections };
}

const HostLookup = struct {
    overview: *Self,

    pub fn pid(self: HostLookup) ?i32 {
        const process = client.observeHostProcess(self.overview.init.io, .{ .selected = self.overview.options.store }, null) catch return null;
        return process.pid;
    }
};

fn liveMemory(self: *Self, host_started_at: ?u64) view.Memory {
    if (self.memory_override) |memory| return memory;
    const host_pid = self.host_process.of(host_started_at, HostLookup{ .overview = self });
    var processes: host_identity.Processes = .{};
    return process_memory.read(&processes, std.c.getpid(), host_pid);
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
            reply.* = .{ .outcome = .completed };
        }
    }.stop,
    .stop_action = struct {
        fn stop(_: *Self, _: client.Requests, input: client.ActionStopInput, reply: *Reply) !void {
            Seen.now.action_stops += 1;
            Seen.now.stopped = input.session[0..6].*;
            Seen.now.stopped_action = input.action_id;
            reply.* = .{ .outcome = .completed };
        }
    }.stop,
    .archive = struct {
        fn archive(_: *Self, _: client.Requests, input: client.SessionArchiveInput, reply: *Reply) !void {
            Seen.now.archives += 1;
            Seen.now.archive_session = input.session[0..6].*;
            Seen.now.archive_requested = input.archived;
            reply.* = .{ .outcome = if (input.archived) .accepted else .completed, .handle = try .from("archive-handle") };
        }
    }.archive,
    .pin = struct {
        fn pin(_: *Self, _: client.Requests, input: client.SessionPinInput, reply: *Reply) !void {
            Seen.now.pins += 1;
            Seen.now.pin_session = input.session[0..6].*;
            Seen.now.pin_requested = input.pinned;
            reply.* = .{ .outcome = .completed };
        }
    }.pin,
    .models = struct {
        fn models(_: *Self, _: client.Requests, gpa: std.mem.Allocator, _: ModelWork) !ModelBody {
            Seen.now.model_lists += 1;
            var reply: std.Io.Writer.Allocating = .init(gpa);
            errdefer reply.deinit();
            try reply.writer.writeAll(protocol.model_list_reply.head);
            try model_list.writeProviders(&reply.writer, model_catalog.shipped, &.{
                .{ .provider = provider_route.nameOf(.codex), .catalog_provider = "openai", .list = .{ .live = .{ .bytes = "gpt-5.5\ngpt-6-luna\n" } } },
                .{ .provider = provider_route.nameOf(.openai), .catalog_provider = "openai", .list = .{ .live = .{ .bytes = "gpt-5.5\ngpt-6-luna\nwhisper-1\n" } } },
            }, model_list.unrefused);
            try reply.writer.writeAll(protocol.model_list_reply.suffix(.validated));
            const bytes = try reply.toOwnedSlice();
            defer gpa.free(bytes);
            return .{ .ready = .{ .menu = try protocol_reply.modelList(gpa, bytes) } };
        }
    }.models,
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
    surface: vxfw.Surface,

    fn rowPress(self: *const Shown, list: *GroupedList, ref: view.Reference, mods: @FieldType(vaxis.Mouse, "mods")) !vaxis.Mouse {
        const origin = testWidgetOrigin(self.surface, list.widget(), .{ .row = 0, .col = 0 }) orelse return error.NoList;
        const row = for (list.shown_at) |span| {
            if (span.target) |target| if (target == .open and std.meta.eql(target.open, ref)) break span.row;
        } else return error.NoRow;
        return .{ .button = .left, .type = .press, .col = @intCast(origin.col + 5), .row = @intCast(origin.row + row), .mods = mods };
    }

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

    fn cursor(self: *const Shown) ?vaxis.Screen.Cursor {
        return if (self.screen.cursor_vis) self.screen.cursor else null;
    }
};

fn walkSoon(overview: *Self) !void {
    var effects: view.Effects = .{};
    overview.state.listSoon(&effects);
    _ = try overview.runEffects(effects);
}

fn numberedScratch(dir: std.Io.Dir, io: std.Io, number: u8) !std.Io.File {
    var name: [3]u8 = undefined;
    return dir.createFile(io, try std.fmt.bufPrint(&name, "{d}", .{number}), .{ .read = true });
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

    fn readChatRoutes(self: *Rig, routes: protocol.Connections) !void {
        const overview = self.overview;
        var read = overview.ops.host(overview);
        read.observation.ready.facts.served = @import("connection_limits.zig").servedNames(routes.slice());
        read.connections = .{ .facts = routes, .now = test_now_s };
        try std.testing.expect(try overview.takeHostRead(read, null) == null);
    }

    fn pickAfterRouteChange(removed: bool) !void {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try tmp.dir.setPermissions(std.testing.io, .fromMode(0o700));
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const home = path[0..try tmp.dir.realPath(std.testing.io, &path)];
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = home, .workspace = "/work", .home = home, .directory = home }, fake_operations, &cancellation);
        defer rig.close();
        const overview = rig.overview;
        try rig.readChatRoutes(protocol.connectionsOfRoutes(.{ .codex = .unserved, .openai = .endpoint, .chatgpt = .unserved }));
        try overview.prepareLaunch(.defaults);
        var ctx = rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        const root = &overview.root;
        try root.widget().handleEvent(&ctx, .init);
        const page = root.settings_page.widget();
        var before = try rig.shownTo(140, 30, page);
        defer before.deinit();
        try std.testing.expect(std.mem.indexOf(u8, try before.text(), "openai") != null);
        try app_events.send(&ctx, "local-model", root.widget(), page);
        try rig.readChatRoutes(protocol.connectionsOfRoutes(.{ .codex = .chatgpt_device, .openai = if (removed) .unserved else .endpoint, .chatgpt = .unserved }));
        try app_events.send(&ctx, "\r", root.widget(), page);
        if (removed) {
            try std.testing.expect(root.input.settingsOpen());
            try std.testing.expect(overview.app_session == null);
            var after = try rig.shownTo(140, 30, page);
            defer after.deinit();
            try std.testing.expect(std.mem.indexOf(u8, try after.text(), "connection no longer served") != null);
            try std.testing.expectEqualStrings("codex", overview.state.nextStart().?.provider.slice());
        } else {
            try std.testing.expect(!root.input.settingsOpen());
            const session = overview.app_session orelse return error.TestExpectedDraft;
            const draft = session.frontend.?.draftCreation().?;
            try std.testing.expectEqualStrings("openai", draft.route.connection.slice());
            try std.testing.expectEqualStrings("local-model", draft.route.model.slice());
            try std.testing.expect(overview.state.nextStart() == null);
        }
    }

    fn noneReady(_: std.process.Init, _: []const u8) preferences.Readinesses {
        return .initFill(.missing);
    }

    fn codexReady(_: std.process.Init, _: []const u8) preferences.Readinesses {
        var local: preferences.Readinesses = .initFill(.missing);
        local.set(view.pn(.codex), .configured);
        return local;
    }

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
        rig.overview = try create(rig.init, options, .{ .scratch = scratch, .command = undefined, .requests = undefined, .status = undefined, .confirm = confirmed, .transport_failure = transportFailure, .ready = codexReady, .start_host = undefined }, ops, interrupted);
        rig.overview.caps = .{ .depth = .none };
        rig.overview.session_screen = rig.screen;
        rig.out = .init(std.testing.allocator);
        rig.attention = .{ .vx = &rig.screen.vx, .out = &rig.out.writer };
        rig.overview.attention = &rig.attention;
        rig.overview.state.read_instance = @splat(1);
        _ = try view.step(&rig.overview.state, .{ .layout = .{ .size = .{ .width = 80, .height = 24 } } });
        return rig;
    }

    fn confirmed(_: std.process.Init, _: client.ReadContext, _: []const u8, _: []const u8) !void {}

    fn transportFailure(_: std.Io, _: []const u8, err: anyerror) anyerror {
        return err;
    }

    fn finishOpen(rig: *Rig, ctx: *vxfw.EventContext) !void {
        const wake = &rig.overview.reader_wake;
        while (rig.overview.confirmation.task.thread != null) {
            try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), &wake.pending, test_poll.isSet);
            wake.pending.store(false, .release);
            try appReaderWake(rig.overview, ctx);
        }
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
        rig.overview.cancelOpen();
        if (rig.overview.confirmation.task.thread != null) _ = rig.overview.confirmation.join();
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
        try rig.finishOpen(&ctx);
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
        try app_events.mouse(&ctx, frame, .{ .col = @intCast(column), .row = @intCast(row), .button = .left, .type = .release, .mods = .{} });
        try rig.finishOpen(&ctx);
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

    fn shownTo(rig: *Rig, width: u16, height: u16, focused: vxfw.Widget) !Shown {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        errdefer arena.deinit();
        const surface = try rig.overview.root.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = height }, .cell_size = .{} });
        var screen: vaxis.Screen = try .init(arena.allocator(), .{ .rows = height, .cols = width, .x_pixel = 0, .y_pixel = 0 });
        const window: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = width, .height = height, .screen = &screen };
        try surface.render(window, focused);
        return .{ .arena = arena, .screen = screen, .surface = surface };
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
        try rig.finishOpen(&ctx);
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
        const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests", .default = .of("loopback", "") }, fake_operations, &cancellation);
        defer rig.close();
        const root = &rig.overview.root;
        try rig.overview.prepareLaunch(rig.overview.options.launchIntent());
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

test "Line dial records client duration and missing Host timing on refusal" {
    const recording = @import("profile.zig");
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests" }, fake_operations, &cancellation);
    defer rig.close();
    recording.testStart();
    defer recording.testStop();
    _ = try rig.overview.event(.{ .tick = test_now_s * 1000 });
    try rig.untilListQueued();
    try std.testing.expectEqual(@as(usize, 1), recording.testCount(.line_dial));
    try std.testing.expectEqual(@as(usize, 1), recording.testCount(.host_unavailable));
    try std.testing.expectEqual(@as(usize, 0), recording.testCount(.line_retry));
}

test "the first tick dials the live line, and without one the roster is read once a Host read names the Host" {
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests" }, fake_operations, &cancellation);
    defer rig.close();
    _ = try rig.overview.event(.{ .tick = test_now_s * 1000 });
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

test "late image support reaches a compact session without drawing the list or invalidating every tick" {
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests" }, fake_operations, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    const chat: vxfw.Text = .{ .text = "Chat" };
    overview.root.session = chat.widget();
    overview.root.input.area = .main;
    const vx = rig.attention.vx;
    vx.screen.width = 84;
    vx.screen.height = 24;
    vx.screen.width_pix = 840;
    vx.screen.height_pix = 480;
    var ctx = rig.context();
    ctx.redraw = false;
    overview.refreshCapabilities(&ctx);
    try std.testing.expect(!overview.caps.placesImages() and !ctx.redraw);
    vx.caps.kitty_graphics = true;
    overview.refreshCapabilities(&ctx);
    try std.testing.expect(overview.caps.placesImages() and ctx.redraw);
    ctx.redraw = false;
    overview.refreshCapabilities(&ctx);
    try std.testing.expect(!ctx.redraw);
    vx.screen.width_pix = 0;
    var frame = try rig.shown(84, 24);
    defer frame.deinit();
    try std.testing.expect(!overview.caps.placesImages());
    vx.screen.width_pix = 840;
    var restored = try rig.shown(84, 24);
    defer restored.deinit();
    try std.testing.expect(overview.caps.placesImages());
    overview.refreshCapabilities(&ctx);
    try std.testing.expect(!ctx.redraw);
}

fn overviewGround() !void {
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests", .default = .of("codex", "gpt-5.5"), .selectors = .{ .provider = "codex", .model = "gpt-5.5" } }, fake_operations, &cancellation);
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
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests", .default = .of("codex", "gpt-5.5") }, fake_operations, &cancellation);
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
            return numberedScratch(dir, init.io, count);
        }
    };
    Scratch.dir = tmp.dir;
    Scratch.count = 0;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = home, .workspace = "/work", .home = home, .directory = home, .default = .of("codex", "gpt-6-luna") }, ops, &cancellation);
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
    const values = (try rig.overview.root.settings_page.backend.?.read(rig.overview)).values;
    try std.testing.expectEqual(@as(?model_capability.ReasoningEffort, .high), values.reasoning_effort);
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
        const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = home, .directory = "/requests", .default = .of(if (pinned) "openai" else "codex", if (pinned) "gpt-6-luna" else "gpt-5.5") }, fake_operations, &cancellation);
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
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = home, .directory = "/requests", .default = .of("codex", "gpt-5.5") }, fake_operations, &cancellation);
    defer rig.close();
    try std.testing.expect(try rig.settle() == null);
    try pin(home, "openai", "gpt-6-luna");
    var buffer: [1024]u8 = undefined;
    _ = try finishedGuidance(rig, &buffer);
    const values = try preferences.load(home);
    try std.testing.expectEqualStrings("openai", values.provider.slice());
    try std.testing.expectEqualStrings("gpt-6-luna", values.model.slice());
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
            const deadline = from.overview.frames.due_at orelse return false;
            if (deadline > from.overview.animationMs() + view.spin_interval_ms) return false;
            if (from.overview.wantsFrameAt(deadline - 1)) return error.TestUnexpectedResult;
            return from.overview.wantsFrameAt(deadline);
        }
    };
    try std.testing.expect(try Frames.after(rig, 24));
    _ = try rig.press("\x1b[F\x1b[A");
    try std.testing.expect(!try Frames.after(rig, 5));
    try std.testing.expect(try Frames.after(rig, 24));
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    try rig.overview.root.openSettings(&ctx);
    try std.testing.expect(!try Frames.after(rig, 24));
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
        _ = overview.searchStep(.{ .open = false });
        _ = overview.searchStep(.{ .typed = .{ .text = "search", .cursor = 6 } });
        const request = overview.searchStep(.take_work).work.?;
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

test "a walk reads several pages in each job until its budget is spent" {
    const pages = 2 * ListWalk.max_batch_pages + 6;
    const Listing = struct {
        fn list(self: *Self, requests: client.Requests, cursor: protocol_reply.SessionListCursor, archive: protocol.SessionArchiveFilter, page: *protocol_reply.SessionListPage) !?protocol_reply.ReadFailure {
            _ = try fake_operations.list(self, requests, cursor, archive, page);
            const at = Seen.now.lists - 1;
            var reference: [6]u8 = undefined;
            _ = try std.fmt.bufPrint(&reference, "w{d:0>5}", .{at});
            try page.rows[0].reference.set(&reference);
            page.rows[0].label = try protocol.Bounded(100).from("Named");
            if (at + 1 < pages) page.next = .{};
            return null;
        }
    };
    var ops = fake_operations;
    ops.list = Listing.list;
    var cancellation: client.Cancellation = .{};
    for ([_]struct { budget_ns: i96, jobs: usize }{
        .{ .budget_ns = std.math.maxInt(i96), .jobs = 3 },
        .{ .budget_ns = 0, .jobs = pages },
    }) |case| {
        const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
        defer rig.close();
        const overview = rig.overview;
        Seen.now.listed = 1;
        try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 }) == null);
        var jobs: usize = 0;
        while (true) {
            overview.walk.budget_ns = case.budget_ns;
            try overview.dispatch(.all);
            if (overview.worker.thread == null) break;
            if (overview.job == .list) jobs += 1;
            try rig.answered();
            try std.testing.expect(try overview.complete() == null);
        }
        try std.testing.expectEqual(case.jobs, jobs);
        try std.testing.expectEqual(pages, Seen.now.lists);
        try std.testing.expectEqual(pages, view.Lines.count(&overview.state));
    }
}

test "a command queued during a walk runs before its next page" {
    const pages = 4;
    const Listing = struct {
        fn list(self: *Self, requests: client.Requests, cursor: protocol_reply.SessionListCursor, archive: protocol.SessionArchiveFilter, page: *protocol_reply.SessionListPage) !?protocol_reply.ReadFailure {
            _ = try fake_operations.list(self, requests, cursor, archive, page);
            const at = Seen.now.lists - 1;
            var reference: [6]u8 = undefined;
            _ = try std.fmt.bufPrint(&reference, "w{d:0>5}", .{at});
            try page.rows[0].reference.set(&reference);
            if (at + 1 < pages) page.next = .{};
            if (at == 1) self.queueHost(null);
            return null;
        }
    };
    var ops = fake_operations;
    ops.list = Listing.list;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    Seen.now.listed = 1;
    try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 }) == null);
    var ran_after: ?usize = null;
    while (true) {
        overview.walk.budget_ns = std.math.maxInt(i96);
        try overview.dispatch(.all);
        if (overview.worker.thread == null) break;
        if (overview.job == .host and Seen.now.lists != 0) ran_after = Seen.now.lists;
        try rig.answered();
        try std.testing.expect(try overview.complete() == null);
    }
    try std.testing.expectEqual(2, ran_after);
    try std.testing.expectEqual(pages, Seen.now.lists);
    try std.testing.expectEqual(pages, view.Lines.count(&overview.state));
}

test "a Host change ends the old cursor and never shows pages from both Hosts together" {
    const Script = struct {
        const max_jobs = 20;
        const End = enum { failed, last, more, rejected };
        var ending: End = undefined;
        var cursors: [max_jobs]u64 = undefined;

        fn host(self: *Self) HostRead {
            var read = fake_operations.host(self);
            if (Seen.now.hosts == 2) return .{ .observation = .unavailable };
            if (Seen.now.hosts > 2) read.observation.ready.facts.instance = @splat(2);
            return read;
        }

        fn dial(_: *Self, _: client.Requests, instance: ?*const [16]u8) !Dialed {
            return .{ .refused = if (instance != null and instance.?[0] == 1) .instance_changed else .no_line_route };
        }

        fn list(self: *Self, requests: client.Requests, cursor: protocol_reply.SessionListCursor, archive: protocol.SessionArchiveFilter, page: *protocol_reply.SessionListPage) !?protocol_reply.ReadFailure {
            cursors[Seen.now.lists] = cursor.before;
            _ = try fake_operations.list(self, requests, cursor, archive, page);
            if (Seen.now.hosts >= 2) page.since.instance = @splat(2);
            page.rows[0].read_version = page.since;
            page.rows[0].label = try .from(if (cursor.before == 0 and Seen.now.hosts == 1) "Original" else "Replacement");
            switch (cursor.before) {
                0 => if (Seen.now.hosts == 1) {
                    page.next = .{ .before = 9 };
                } else {
                    try page.rows[0].reference.set("bbbbbb");
                    page.next = .{ .before = 3 };
                },
                9 => {
                    if (ending == .rejected) try page.rows[0].reference.set("xxxxxx") else page.count = 0;
                    page.next = .{ .before = 8 };
                },
                8 => switch (ending) {
                    .failed, .rejected => return error.ConnectionRefused,
                    .last => page.count = 0,
                    .more => {
                        page.count = 0;
                        page.next = .{ .before = 7 };
                    },
                },
                3 => try page.rows[0].reference.set("cccccc"),
                else => {
                    try page.rows[0].reference.set("xxxxxx");
                    page.next = .{ .before = cursor.before - 1 };
                },
            }
            return null;
        }
    };
    for (std.enums.values(Script.End)) |ending| {
        errdefer std.debug.print("old page {s}\n", .{@tagName(ending)});
        Script.ending = ending;
        var ops = fake_operations;
        ops.host = Script.host;
        ops.dial = Script.dial;
        ops.list = Script.list;
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
        defer rig.close();
        const overview = rig.overview;
        _ = try overview.event(.{ .tick = test_now_s * 1000 });
        for (0..Script.max_jobs) |_| {
            overview.walk.budget_ns = 0;
            try overview.dispatch(.all);
            if (overview.worker.thread == null) break;
            try rig.answered();
            if (overview.job == .list) switch (Seen.now.lists) {
                1 => _ = try overview.event(.{ .link = .lost }),
                2 => _ = try overview.event(.{ .tick = view.testLinkDue(&overview.state) }),
                else => {},
            };
            _ = try overview.complete();
            if (overview.job == .host and Seen.now.hosts == 3) _ = try overview.event(.{ .tick = view.testLinkDue(&overview.state) });
            try std.testing.expect(overview.state.find("xxxxxx".*) == null);
            if (overview.job == .list) {
                var shown = try rig.shown(106, 30);
                defer shown.deinit();
                const text = try shown.text();
                errdefer std.debug.print("{s}\n", .{text});
                const original = std.mem.indexOf(u8, text, "Original") != null;
                const replacement = std.mem.indexOf(u8, text, "Replacement") != null;
                try std.testing.expect(original != replacement);
            }
        }
        try std.testing.expectEqualSlices(u64, if (ending == .rejected) &.{ 0, 9, 0, 3 } else &.{ 0, 9, 8, 0, 3 }, Script.cursors[0..Seen.now.lists]);
        try std.testing.expect(overview.state.find("bbbbbb".*) != null);
        try std.testing.expect(overview.state.find("cccccc".*) != null);
        try std.testing.expectEqual(2, view.Lines.count(&overview.state));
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

test "a line whose watch set cannot be sent closes and reports the line closed" {
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests" }, fake_operations, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "line", .data = "" });
    const file = try tmp.dir.openFile(std.testing.io, "line", .{ .mode = .read_only });
    const ticket: host_link.Ticket = .{ .slot = .line, .epoch = 7 };
    overview.line = .{ .socket = file.handle };
    overview.line_ticket = ticket;
    overview.runLink(.{ .send_watch = .all });
    try std.testing.expect(overview.line == null);
    try std.testing.expectEqual(ticket, overview.line_lost.?);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    try overview.pumpLine(&ctx);
    try std.testing.expect(overview.line_lost == null);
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

fn stopOnDeparture(sent: client.Stepped(client.MutationSendError, protocol_reply.MutationReply), buffer: []u8) ![]const u8 {
    const Host = struct {
        var result: @TypeOf(sent) = undefined;
        fn stop(_: *Self, _: client.Requests, _: client.SessionStopInput, reply: *Reply) !void {
            return reply.record(result, "stop-handle");
        }
    };
    Host.result = sent;
    var ops = fake_operations;
    ops.stop = Host.stop;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
    defer rig.close();
    try std.testing.expect(try rig.overview.event(.{ .tick = test_now_s * 1000 }) == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expect(try rig.press("\x1b[H\x1b[B\x1b[B\x18\x18") == null);
    try rig.overview.dispatch(.all);
    try std.testing.expectEqual(Job.stop, std.meta.activeTag(rig.overview.job));
    return finishedGuidance(rig, buffer);
}

test "a stop whose reply was lost offers a read-only check and warns before a resend" {
    var buffer: [1024]u8 = undefined;
    const lost = try stopOnDeparture(.{ .failed = .{ .step = .admission_response, .err = error.Cancelled } }, &buffer);
    try std.testing.expectEqualStrings("rui: Stop for k7m2qx is unconfirmed. Check with rui request inspect stop-handle\n" ++
        "Resending can stop newer work. To resend, run rui request recover stop-handle\n", lost);
}

test "a stop joined on departure reports the completion in the receipt" {
    var buffer: [1024]u8 = undefined;
    for (std.enums.values(protocol.SessionStopCompletion)) |completion| {
        const guidance = try stopOnDeparture(.{ .done = .{
            .status = 200,
            .context = .{ .kind = .session_stop, .session = try .from("k7m2qx") },
            .target = .session_stop,
            .answer = .{ .result = .{ .accepted = .{ .session_stop = .{ .turn = 7, .admission_cutoff = 9, .completion = completion } } }, .replayed = false },
        } }, &buffer);
        try std.testing.expectEqualStrings(switch (completion) {
            .pending => "rui: Stop for k7m2qx was accepted and is pending. Check with rui request inspect stop-handle\n",
            .completed => "rui: Stopped k7m2qx.\n",
        }, guidance);
    }
}

test "archive joined on departure distinguishes a pending request from a completed archive" {
    const Host = struct {
        var completion: protocol.SessionStopCompletion = undefined;
        fn archive(_: *Self, _: client.Requests, input: client.SessionArchiveInput, reply: *Reply) !void {
            return reply.record(.{ .done = .{
                .status = 200,
                .context = .{ .kind = .session_archive, .session = try .from(input.session) },
                .target = .{ .session_archive = .{ .archived = input.archived } },
                .answer = .{ .result = .{ .accepted = .{ .session_archive = .{ .archived = input.archived, .completion = completion } } }, .replayed = false },
            } }, "archive-handle");
        }
    };
    var ops = fake_operations;
    ops.archive = Host.archive;
    for (std.enums.values(protocol.SessionStopCompletion)) |completion| {
        Host.completion = completion;
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
        defer rig.close();
        _ = try rig.overview.event(.{ .conversed = .{ .reference = "k7m2qx".*, .work = .working, .input = .{ .archive = .active } } });
        try rig.overview.dispatch(.all);
        try std.testing.expectEqual(Job.archive, std.meta.activeTag(rig.overview.job));
        var buffer: [1024]u8 = undefined;
        try std.testing.expectEqualStrings(switch (completion) {
            .pending => "rui: Archive for k7m2qx was accepted and is pending. Check with rui request inspect archive-handle\n",
            .completed => "rui: Archive request completed for k7m2qx.\n",
        }, try finishedGuidance(rig, &buffer));
    }
}

test "a tool stop joined on departure distinguishes acceptance from an already finished tool" {
    const Host = struct {
        var resolution: ?u64 = null;
        fn stop(_: *Self, _: client.Requests, input: client.ActionStopInput, reply: *Reply) !void {
            return reply.record(.{ .done = .{
                .status = 200,
                .context = .{ .kind = .action_stop, .session = try .from(input.session) },
                .target = .{ .action_stop = input.action_id },
                .answer = .{ .result = .{ .accepted = .{ .action_stop = resolution } }, .replayed = false },
            } }, "tool-handle");
        }
    };
    var ops = fake_operations;
    ops.stop_action = Host.stop;
    for ([_]?u64{ null, 23 }) |resolution| {
        Host.resolution = resolution;
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
        defer rig.close();
        _ = try rig.overview.event(.{ .conversed = .{ .reference = "k7m2qx".*, .work = .working, .input = .{ .stop_action = 7 } } });
        try rig.overview.dispatch(.all);
        try std.testing.expectEqual(Job.stop_action, std.meta.activeTag(rig.overview.job));
        var buffer: [1024]u8 = undefined;
        try std.testing.expectEqualStrings(if (resolution == null)
            "rui: Stop for tool 7 in k7m2qx was accepted. Check with rui request inspect tool-handle\n"
        else
            "rui: Tool 7 in k7m2qx had already finished.\n", try finishedGuidance(rig, &buffer));
    }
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
    const unsure = "! k7m2qx stop unconfirmed · details on exit";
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
        return numberedScratch(dir, init.io, files);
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
        const text = try shown.text();
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "Host stopped ·"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, " Settings "));
        try std.testing.expect(std.mem.startsWith(u8, try shown.line(height - 1), "╰──── Settings "));
        try std.testing.expect(std.mem.startsWith(u8, try shown.line(height - 2), "│   ▪ Host stopped ·"));
    };
    HostRecovery.availability = .ready;
    overview.host.observation = .unread;
    var shown = try rig.shown(46, 12);
    defer shown.deinit();
    try std.testing.expect(std.mem.indexOf(u8, try shown.line(10), "Host") == null);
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
        overview.state.upgrade.release = .{ .latest = .{ .newer = version } };
        overview.state.notice = if (notice) .{ .colour = .quiet, .len = "Copied 3 lines".len } else null;
        if (overview.state.notice) |*said| @memcpy(said.bytes[0..said.len], "Copied 3 lines");
        var shown = try rig.shown(width, height);
        defer shown.deinit();
        try std.testing.expect(overview.root.session == null);
        try std.testing.expect(std.mem.startsWith(u8, try shown.line(height - 1), "╰──── Settings "));
        try std.testing.expectEqualStrings("│", shown.screen.readCell(0, height - 2).?.char.grapheme);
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

test "a click on the Host line starts the Host" {
    const ops = HostRecovery.operations();
    HostRecovery.availability = .stopped;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    _ = try overview.event(.{ .tick = test_now_s * 1000 });
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expectEqual(HostState.stopped, overview.hostState());
    var shown = try rig.shown(46, 26);
    defer shown.deinit();
    var row: u16 = 0;
    while (row < shown.screen.height) : (row += 1) {
        if (std.mem.indexOf(u8, try shown.line(row), "Host stopped") != null) break;
    }
    try std.testing.expect(row < shown.screen.height);
    try std.testing.expect(try rig.click(4, row, 46, 26) == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expectEqual(@as(usize, 1), HostRecovery.starts);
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

test "Host recovery availability is independent of admission pause for the whole Session service" {
    const Inspection = struct {
        fn requests(_: std.process.Init, _: client.ReadContext, _: []const u8, _: []const u8, out: *std.Io.Writer, saved: *session_reads.SavedRequests) !void {
            saved.* = .{};
            try out.writeAll("No requests.\n");
        }
    };
    for ([_]HostRecovery.Availability{ .paused, .stopped }) |availability| {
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

test "Host recovery shows starting while its start job is in custody, then what the Host read says" {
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
    overview.worker.cancel();
    overview.worker.join() catch {};
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expectEqual(@as(usize, 1), HostRecovery.starts);
    try std.testing.expect(!overview.hostStarting());
    try std.testing.expectEqual(HostState.ready, overview.hostState());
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
            const clipped = clipped: {
                var lines = std.mem.splitScalar(u8, text, '\n');
                while (lines.next()) |line| if (std.mem.indexOf(u8, line, " Host ") != null) break :clipped width < 100 and std.mem.indexOf(u8, line, "…") != null;
                break :clipped false;
            };
            const words = if (width < 100) case.narrow orelse case.words else case.words;
            if (words.len != 0 and !clipped) try std.testing.expectEqual(detail, std.mem.indexOf(u8, text, words) != null);
            try std.testing.expectEqual(next == .retry, std.mem.indexOf(u8, text, "· retry") != null);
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
    try walkSoon(overview);
    try overview.dispatch(.all);
    try std.testing.expect(overview.job == .list);
    try rig.answered();
    try std.testing.expect(try rig.next(try overview.complete()) == null);
    try std.testing.expectEqual(@as(usize, 1), overview.commands.queued().len);
    try std.testing.expect(overview.commands.queued()[0].host != null);
    HostRecovery.availability = .ready;
    try std.testing.expect(try overview.takeHostRead(overview.ops.host(overview), null) == null);
    try std.testing.expectEqual(@as(usize, 1), overview.commands.queued().len);
    try std.testing.expect(overview.commands.queued()[0] == .host);
    HostRecovery.availability = .stopped;
    try overview.dispatch(.all);
    try rig.answered();
    try std.testing.expect(try rig.next(try overview.complete()) == null);
    try std.testing.expect(overview.commands.queued().len == 1 and std.meta.activeTag(overview.commands.queued()[0]) == .start_host);
}

test "a Host that stopped unasked starts again once by itself, on the worker" {
    const ops = HostRecovery.operations();
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    _ = try overview.event(.{ .tick = test_now_s * 1000 });
    try std.testing.expect(try rig.settle() == null);
    HostRecovery.availability = .stopped;
    HostRecovery.last_stop = .unasked;
    try readHostOnce(rig);
    try std.testing.expectEqual(HostState.starting, overview.hostState());
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expectEqual(@as(usize, 1), HostRecovery.starts);
    try std.testing.expect(HostRecovery.worker_id.? != std.Thread.getCurrentId());
    try std.testing.expect(hostNotice(overview) == null);
}

test "Host recovery reports a vanished checkpoint instead of starting" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var host = try tmp.dir.createDirPathOpen(io, "host", .{ .permissions = .fromMode(0o700) });
    defer host.close(io);
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const store = path[0..try host.realPath(io, &path)];
    var ops = fake_operations;
    ops.restore_settings = restoreSettings;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = store, .workspace = "/work", .home = "/home", .directory = "/requests" }, ops, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    overview.job = .{ .start_host = .{ .restore = true } };
    var origin: client.FailureOrigin = .local;
    try overview.runJob(.{ .io = io, .origin = &origin });
    const failure = overview.answer.start_host.launch.failed;
    try std.testing.expectEqual(HostLaunch.Failure.Kind.restore_failed, failure.kind);
    try std.testing.expectEqual(error.NoAppliedSettings, failure.err);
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
            return numberedScratch(dir, init.io, count);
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
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests", .default = .of("codex", "gpt-5.5") }, fake_operations, &cancellation);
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
            return reply.record(.{ .failed = .{ .step = .connect, .err = error.FileNotFound } }, "stop-handle");
        }
    }.stop;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
    defer rig.close();
    try std.testing.expect(try rig.overview.event(.{ .tick = test_now_s * 1000 }) == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expect(try rig.press("\x1b[H\x1b[B\x1b[B\x18\x18") == null);
    try std.testing.expect(try rig.settle() == null);
    try say_text.expect("! k7m2qx stop not sent · details on exit", rig.overview.state.notice.?.said());
    var buffer: [1024]u8 = undefined;
    try std.testing.expectEqualStrings("rui: Stop for k7m2qx was not sent. Check with rui request inspect stop-handle\n" ++
        "Resending can stop newer work. To resend, run rui request recover stop-handle\n", try finishedGuidance(rig, &buffer));
}

test "leaving drops a stop still queued instead of sending it" {
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests" }, fake_operations, &cancellation);
    defer rig.close();
    try std.testing.expect(try rig.overview.event(.{ .tick = test_now_s * 1000 }) == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expect((try rig.press("\x1b[H\x1b[B\x1b[B\x18\x18\x03")).? == .overview);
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
        const inside = width - 2;
        const visible = drawn[0..@min(drawn.len, inside)];
        const footer_row = 22;
        const footer = cardInside(try shown.line(footer_row));
        try std.testing.expectEqualStrings("╰", shown.screen.readCell(0, footer_row + 1).?.char.grapheme);
        try std.testing.expectEqualStrings(visible, footer[footer.len - @min(footer.len, visible.len) ..]);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, try shown.text(), visible));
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
            try std.testing.expect(std.mem.indexOf(u8, try shown.text(), "enter open") == null);
            if (case.notice != null) {
                const visible = case.displayed[0..@min(case.displayed.len, width - 2)];
                try std.testing.expect(std.mem.endsWith(u8, cardInside(try shown.line(22)), std.mem.trimEnd(u8, visible, " ")));
                continue;
            }
            var rows: [2][]const u8 = undefined;
            for (&rows, 21..) |*row, at| row.* = std.mem.trim(u8, cardInside(try shown.line(@intCast(at))), " ");
            const joined = try std.mem.join(shown.arena.allocator(), " ", &rows);
            try std.testing.expect(std.mem.endsWith(u8, joined, case.displayed));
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

const Wheel = struct {
    const Layout = struct { total: usize, families: usize = 0, size: usize = 1, pins: usize = 0 };

    fn start(comptime layout: Layout) !*Rig {
        const Roster = struct {
            fn list(_: *Self, _: client.Requests, cursor: protocol_reply.SessionListCursor, _: protocol.SessionArchiveFilter, page: *protocol_reply.SessionListPage) !?protocol_reply.ReadFailure {
                if (cursor.before == 0) Seen.now.lists += 1;
                const end = @min(cursor.before + view.max_page_rows, layout.total);
                page.* = .{ .since = .{ .instance = @splat(1), .generation = Seen.now.lists }, .count = end - cursor.before, .delta = .full, .next = if (end == layout.total) null else .{ .before = end } };
                for (page.rows[0..page.count], cursor.before..) |*row, at| {
                    row.* = try chat(at, page.since);
                    if (at < layout.pins) row.pin_order = layout.pins - at;
                    if (at >= layout.families * layout.size) continue;
                    if (at % layout.size == 0) {
                        row.descendant_count = layout.size - 1;
                    } else {
                        var parent: view.Reference = undefined;
                        row.creator = try .from(try std.fmt.bufPrint(&parent, "m{d:0>5}", .{at - at % layout.size}));
                    }
                }
                return null;
            }
        };
        const rig = try openOverview();
        errdefer rig.close();
        rig.overview.ops.list = Roster.list;
        _ = try rig.overview.event(.{ .tick = test_now_s * 1000 });
        return rig;
    }

    fn width(rig: *Rig) u16 {
        return if (rig.overview.root.session == null) 80 else 140;
    }

    fn scroll(rig: *Rig, button: vaxis.Mouse.Button, presses: usize) !void {
        try Wheel.turn(rig, button, presses, 4, null);
        var drawn = try rig.shown(width(rig), 12);
        drawn.deinit();
    }

    fn turn(rig: *Rig, button: vaxis.Mouse.Button, presses: usize, row: i16, move_to: ?i16) !void {
        try turnAt(rig, 12, button, presses, row, move_to);
    }

    fn turnAt(rig: *Rig, height: u16, button: vaxis.Mouse.Button, presses: usize, row: i16, move_to: ?i16) !void {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const draw: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width(rig), .height = height }, .cell_size = .{} };
        const root = rig.overview.root.widget();
        const frame = try root.draw(draw);
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        for (0..presses) |_| try app_events.mouse(&ctx, frame, .{ .col = 4, .row = row, .button = button, .type = .press, .mods = .{} });
        if (move_to) |to| try app_events.mouse(&ctx, frame, .{ .col = 4, .row = to, .button = .none, .type = .motion, .mods = .{} });
    }

    fn deliverTick(rig: *Rig) !void {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        rig.overview.release_watch.settle();
        try rig.overview.root.widget().handleEvent(&ctx, .tick);
    }

    fn expectChat(rig: *Rig, name: []const u8) !void {
        var shown = try rig.shown(width(rig), 12);
        defer shown.deinit();
        const text = try shown.text();
        try std.testing.expect(std.mem.indexOf(u8, text, name) != null);
    }

    fn chat(at: usize, version: view.Token) !protocol.SessionRow {
        var reference: view.Reference = undefined;
        _ = try std.fmt.bufPrint(&reference, "m{d:0>5}", .{at});
        const since = test_now_s - 10 - at;
        var row: protocol.SessionRow = .{
            .read_version = version,
            .label = try .from(&reference),
            .state_change_at = since,
            .subtree_state_change_at = since,
            .work = fixtureSessionWork(.{ .state = .{ .finished = .{ .since = since } } }),
        };
        try row.reference.set(&reference);
        row.first_message = .{ .position = 1, .admission = 4, .admitted_at = since, .sender = null, .content = .{ .value = .{ .text = .{ .length = 27, .digest = @splat(0) } } } };
        return row;
    }

    fn archive(rig: *Rig, at: usize) !void {
        const version: view.Token = .{ .instance = @splat(1), .generation = 2 };
        var removed = try chat(at, version);
        removed.archive_state = .archived;
        removed.archive_seq = 10;
        _ = try view.testWalk(&rig.overview.state);
        _ = try rig.overview.event(.{ .list = .{ .page = .{ .rows = &.{.of(&removed)}, .answer = .{ .delta = .changed, .since = version } } } });
    }

    fn expectHovered(rig: *Rig, name: []const u8) !void {
        var shown = try rig.shown(width(rig), 12);
        defer shown.deinit();
        try std.testing.expect(std.mem.indexOf(u8, try shown.line(4), name) != null);
    }
};

test "Overview wheel pages both ways with the highlight still at the first chat" {
    for ([_]bool{ false, true }) |early| {
        errdefer std.debug.print("selected during the opening walk: {}\n", .{early});
        const rig = try Wheel.start(.{ .total = view.max_rows + 8 });
        defer rig.close();
        if (early) {
            try rig.untilListQueued();
            rig.overview.walk.budget_ns = 0;
            try rig.overview.dispatch(.all);
            try rig.answered();
            _ = try rig.overview.complete();
        } else _ = try rig.settle();
        try std.testing.expectEqual(!early, rig.overview.state.listedOnce());
        _ = try rig.press("\x1b[H\x1b[B\x1b[B");
        _ = try rig.settle();
        try Wheel.expectChat(rig, "m00000");
        try Wheel.scroll(rig, .wheel_down, view.max_rows);
        try Wheel.expectChat(rig, "m01023");
        try Wheel.deliverTick(rig);
        _ = try rig.settle();
        try std.testing.expectEqual(2, Seen.now.lists);
        try Wheel.scroll(rig, .wheel_down, 4);
        try Wheel.expectChat(rig, "m01031");
        try Wheel.deliverTick(rig);
        try Wheel.scroll(rig, .wheel_up, view.max_rows);
        try Wheel.expectHovered(rig, "m00506");
        try Wheel.deliverTick(rig);
        _ = try rig.settle();
        try std.testing.expectEqual(3, Seen.now.lists);
        try Wheel.expectHovered(rig, "m00506");
        try Wheel.scroll(rig, .wheel_up, view.max_rows);
        try Wheel.expectChat(rig, "m00001");
        try Wheel.deliverTick(rig);
        _ = try rig.settle();
        try std.testing.expectEqual(3, Seen.now.lists);
        try std.testing.expectEqualStrings("m00000", &rig.overview.state.selection().session);
    }
}

test "Overview wheel pages a folded sidebar in both directions while the first chat stays open" {
    try sidebarRoundTrip(.folded);
}

test "Overview wheel pages past a pinned prefix while the first chat stays open" {
    try sidebarRoundTrip(.pinned);
}

fn wheelSidebar(comptime layout: Wheel.Layout) !*Rig {
    const rig = try Wheel.start(layout);
    errdefer rig.close();
    rig.overview.ops.open = SidebarChat.open;
    try rig.lend();
    var before = try rig.shown(140, 12);
    before.deinit();
    try std.testing.expect(try rig.press("\r") == null);
    try std.testing.expectEqualStrings("m00000", &rig.overview.state.conversing.?);
    return rig;
}

fn expectSidebarReads(rig: *Rig, reads: usize) !void {
    const state = &rig.overview.state;
    for (0..2) |_| {
        try Wheel.deliverTick(rig);
        try rig.lend();
        try std.testing.expectEqual(reads, Seen.now.lists);
        try std.testing.expect(state.rows.items.len <= view.max_rows);
        try std.testing.expect(state.find("m00000".*) != null);
        try std.testing.expectEqualStrings("m00000", &state.conversing.?);
        try std.testing.expectEqualStrings("m00000", &state.selection().session);
    }
}

test "Overview grouped keyboard paging settles after loading the next band" {
    const rig = try Wheel.start(.{ .total = 2048, .families = 128, .size = 16, .pins = 1 });
    defer rig.close();
    try rig.lend();
    var first = try rig.shown(80, 60);
    first.deinit();
    try std.testing.expect(try rig.press("\x1b[F\x1b[A") == null);
    for (0..2) |_| {
        try Wheel.deliverTick(rig);
        try rig.lend();
        try std.testing.expectEqual(2, Seen.now.lists);
        try std.testing.expectEqualStrings("m01023", &rig.overview.state.selection().session);
        try std.testing.expect(rig.overview.state.find("m01024".*) != null);
    }
}

test "Overview wheel follows the requested edge when both paging margins cover the sidebar" {
    try wheelOverlapping(60);
}

test "Overview wheel pages only on input when the whole folded sidebar fits" {
    try wheelOverlapping(90);
}

fn wheelOverlapping(height: u16) !void {
    const rig = try wheelSidebar(.{ .total = 2048, .families = 128, .size = 16 });
    defer rig.close();
    const state = &rig.overview.state;
    var first = try rig.shown(140, height);
    defer first.deinit();
    try std.testing.expect(std.mem.indexOf(u8, try first.text(), "m00016") != null);
    try std.testing.expectEqual(64, view.sessionsFrom(state, 0));
    try expectSidebarReads(rig, 1);
    for ([_]struct { button: vaxis.Mouse.Button, reads: usize, has_older_chat: bool }{
        .{ .button = .wheel_down, .reads = 2, .has_older_chat = true },
        .{ .button = .wheel_up, .reads = 3, .has_older_chat = false },
        .{ .button = .wheel_up, .reads = 3, .has_older_chat = false },
    }) |movement| {
        try Wheel.turnAt(rig, height, movement.button, view.max_rows, 4, null);
        var frame = try rig.shown(140, height);
        frame.deinit();
        try expectSidebarReads(rig, movement.reads);
        try std.testing.expectEqual(movement.has_older_chat, state.find("m01024".*) != null);
        try std.testing.expectEqual(!movement.has_older_chat, state.find("m00016".*) != null);
    }
    var head = try rig.shown(140, height);
    defer head.deinit();
    try std.testing.expect(std.mem.indexOf(u8, try head.text(), "m00016") != null);
}

test "Overview wheel can reverse inside a folded family larger than the roster" {
    const rig = try wheelSidebar(.{ .total = 2048, .families = 1, .size = 2048, .pins = 1 });
    defer rig.close();
    try Wheel.expectChat(rig, "m00000");
    try expectSidebarReads(rig, 1);
    const state = &rig.overview.state;
    try Wheel.scroll(rig, .wheel_down, 1);
    try expectSidebarReads(rig, 2);
    try std.testing.expect(state.find("m01024".*) != null);
    try std.testing.expect(state.find("m00001".*) == null);
    try Wheel.scroll(rig, .wheel_up, 1);
    try expectSidebarReads(rig, 3);
    try std.testing.expect(state.find("m00001".*) != null);
    try std.testing.expect(state.find("m01024".*) == null);
    try Wheel.expectChat(rig, "m00000");
}

test "Overview wheel reaches older chats when one folded family fills the roster" {
    try wheelPastFamily(false);
}

test "Overview wheel reaches older chats when one expanded family fills the roster" {
    try wheelPastFamily(true);
}

fn wheelPastFamily(comptime expanded: bool) !void {
    const rig = try wheelSidebar(.{ .total = view.max_rows + 8, .families = 1, .size = view.max_rows });
    defer rig.close();
    try Wheel.expectChat(rig, "m00000");
    if (expanded) {
        _ = try rig.overview.event(.{ .input = .{ .key = .{ .action = .expand_tree } } });
        try Wheel.expectChat(rig, "m00001");
    }
    try std.testing.expectEqual(if (expanded) view.max_rows else 1, view.sessionsFrom(&rig.overview.state, 0));
    try expectSidebarReads(rig, 1);
    try Wheel.scroll(rig, .wheel_down, view.max_rows);
    try Wheel.expectChat(rig, if (expanded) "m01023" else "m00000");
    try expectSidebarReads(rig, 2);
    try Wheel.scroll(rig, .wheel_down, view.max_rows);
    try Wheel.expectChat(rig, "m01031");
    try expectSidebarReads(rig, 2);
    try Wheel.scroll(rig, .wheel_up, view.max_rows);
    try expectSidebarReads(rig, 3);
    try Wheel.expectChat(rig, "m00000");
}

fn sidebarRoundTrip(comptime shape: enum { folded, pinned }) !void {
    const rig = try wheelSidebar(switch (shape) {
        .folded => .{ .total = 1032, .families = 300, .size = 3 },
        .pinned => .{ .total = 1032, .pins = 700 },
    });
    defer rig.close();
    const overview = rig.overview;
    try Wheel.expectChat(rig, "m00003");
    try std.testing.expectEqual(if (shape == .folded) 424 else 1024, view.sessionsFrom(&overview.state, 0));
    const movements = [_]struct { button: vaxis.Mouse.Button, reads: usize, shown: ?[]const u8 = null }{
        .{ .button = .wheel_down, .reads = 2, .shown = "m01023" },
        .{ .button = .wheel_down, .reads = 2, .shown = "m01031" },
        .{ .button = .wheel_up, .reads = 3 },
        .{ .button = .wheel_up, .reads = 3, .shown = "m00003" },
    };
    for (movements) |movement| {
        try Wheel.scroll(rig, movement.button, view.max_rows);
        if (movement.shown) |name| try Wheel.expectChat(rig, name);
        try expectSidebarReads(rig, movement.reads);
    }
    try std.testing.expect(overview.state.find("m00700".*) != null);
}

test "Overview wheel settles after each page with a distant highlight" {
    try wheelRoundTrip(false);
}

test "Overview wheel leaves New chat selected for Enter after Home" {
    try wheelRoundTrip(true);
}

fn wheelRoundTrip(home: bool) !void {
    const rig = try Wheel.start(.{ .total = 2000 });
    defer rig.close();
    const overview = rig.overview;
    try rig.lend();
    try std.testing.expectEqual(1, Seen.now.lists);
    _ = try rig.press(if (home) "\x1b[H" else "\x1b[H\x1b[B\x1b[B");
    const selected: view.Selection = if (home) .new_session else .{ .session = "m00000".* };
    try std.testing.expectEqual(selected, overview.state.selection());
    const movements = [_]struct { button: vaxis.Mouse.Button, reads: usize, shown: ?[]const u8 = null }{
        .{ .button = .wheel_down, .reads = 2, .shown = "m01023" },
        .{ .button = .wheel_down, .reads = 3 },
        .{ .button = .wheel_down, .reads = 3, .shown = "m01999" },
        .{ .button = .wheel_up, .reads = 4 },
        .{ .button = .wheel_up, .reads = 5 },
        .{ .button = .wheel_up, .reads = 5, .shown = "m00001" },
    };
    for (movements) |movement| {
        try Wheel.scroll(rig, movement.button, view.max_rows);
        if (movement.shown) |name| try Wheel.expectChat(rig, name);
        for (0..2) |_| {
            try Wheel.deliverTick(rig);
            try rig.lend();
            try std.testing.expectEqual(movement.reads, Seen.now.lists);
            try std.testing.expectEqual(selected, overview.state.selection());
        }
    }
    const next = (try overview.event(.{ .input = .{ .key = .enter } })) orelse return error.TestExpectedEqual;
    if (home) {
        try std.testing.expect(next == .compose);
    } else {
        try std.testing.expect(next == .open);
        try std.testing.expectEqualStrings("m00000", &next.open.reference);
    }
}

test "Overview wheel at an edge during a refresh pages once unless the user moves away" {
    for ([_]bool{ false, true }) |move_away| {
        const rig = try Wheel.start(.{ .total = view.max_rows + 8 });
        defer rig.close();
        const overview = rig.overview;
        _ = try rig.settle();
        _ = try view.testWalk(&overview.state);
        try Wheel.scroll(rig, .wheel_down, view.max_rows);
        try Wheel.expectChat(rig, "m01023");
        try Wheel.deliverTick(rig);
        if (move_away) try Wheel.scroll(rig, .wheel_up, view.max_rows);
        _ = try overview.event(.{ .list = .{ .page = .{ .rows = &.{}, .answer = .{ .delta = .not_modified, .since = .{ .instance = @splat(1), .generation = 1 } } } } });
        try Wheel.deliverTick(rig);
        try rig.lend();
        try std.testing.expectEqual(@as(usize, if (move_away) 1 else 2), Seen.now.lists);
        if (move_away) {
            try Wheel.expectChat(rig, "m00001");
        } else {
            try Wheel.scroll(rig, .wheel_down, 4);
            try Wheel.expectChat(rig, "m01031");
        }
    }
}

test "Overview wheel retires on a tab round trip while the staged roster still commits" {
    const rig = try Wheel.start(.{ .total = view.max_rows + 8 });
    defer rig.close();
    const overview = rig.overview;
    _ = try rig.settle();
    const version: view.Token = .{ .instance = @splat(1), .generation = 2 };
    var changed = try Wheel.chat(1, version);
    changed.label = try .from("New pin");
    changed.pin_order = 1;
    _ = try view.testWalk(&overview.state);
    _ = try overview.event(.{ .list = .{ .page = .{ .rows = &.{.of(&changed)}, .answer = null } } });
    try Wheel.scroll(rig, .wheel_down, view.max_rows);
    try Wheel.expectChat(rig, "m01023");
    _ = try overview.event(.{ .clicked = .{ .target = .archived } });
    _ = try overview.event(.{ .clicked = .{ .target = .sessions } });
    try std.testing.expect(overview.commands.next(false).? == .list);
    _ = try overview.event(.{ .list = .{ .page = .{ .rows = &.{}, .answer = .{ .delta = .changed, .since = version } } } });
    try Wheel.deliverTick(rig);
    _ = try rig.settle();
    try std.testing.expectEqual(1, Seen.now.lists);
    try Wheel.scroll(rig, .wheel_up, view.max_rows);
    try Wheel.expectChat(rig, "New pin");
}

test "Overview wheel on an unpaged list leaves a subsequent restoration intact" {
    const rig = try openListed();
    defer rig.close();
    try Wheel.scroll(rig, .wheel_down, 1);
    const state = &rig.overview.state;
    const saved: view.Snapshot = .{ .selected = .{ .session = shownRow(rig, 1) }, .top = .{ .reference = shownRow(rig, 0), .heading = false } };
    try view.restore(state, saved);
    try Wheel.deliverTick(rig);
    const kept = view.saveView(state, 0);
    try std.testing.expectEqual(saved.selected, kept.selected);
    try std.testing.expectEqual(saved.top, kept.top);
    try std.testing.expectEqual(1, Seen.now.lists);
}

test "Overview wheel requests more only for the search results it showed" {
    for ([_]enum { same, queued, edited, retained }{ .same, .queued, .edited, .retained }) |query| {
        const rig = try openOverview();
        defer rig.close();
        const overview = rig.overview;
        _ = try rig.press("\x13old");
        const row: overview_search.Row = .{ .target = .{ .session = "aaaaaa".*, .position = 3, .ordinal = 1 }, .label = try .from("Old result"), .snippet = try .from("item"), .archived = false };
        try std.testing.expect(overview.acceptSearchPage(overview.takeSearchWork().?, .{ .rows = &.{row}, .next = try .from("old-page"), .catching_up = false }));
        if (query == .retained) _ = try rig.press("x");
        try Wheel.expectChat(rig, "Old result");
        try Wheel.turn(rig, .wheel_down, 1, 4, null);
        if (query != .queued) try Wheel.expectChat(rig, "Old result");
        if (query != .same) {
            if (query != .retained) _ = try rig.press("x");
            var other = row;
            other.label = try .from("New result");
            try std.testing.expect(overview.acceptSearchPage(overview.takeSearchWork().?, .{ .rows = &.{other}, .next = try .from("new-page"), .catching_up = false }));
            try Wheel.expectChat(rig, "New result");
        }
        try Wheel.deliverTick(rig);
        if (query == .same) {
            const asked = overview.takeSearchWork().?;
            try std.testing.expectEqualStrings("old-page", asked.request.next.slice());
            var more = row;
            more.target.session = "bbbbbb".*;
            more.label = try .from("Second result");
            try std.testing.expect(overview.acceptSearchPage(asked, .{ .rows = &.{more}, .next = try .from("later"), .catching_up = false }));
            try Wheel.expectChat(rig, "Second result");
            try Wheel.deliverTick(rig);
        }
        try std.testing.expect(overview.takeSearchWork() == null);
    }
}

test "Overview wheel counts new results past the last drawn match when the indexing notice changes" {
    for ([_]usize{ 4, 5 }) |count| {
        const rig = try openOverview();
        defer rig.close();
        const overview = rig.overview;
        _ = try rig.press("\x13match");
        var rows: [6]overview_search.Row = undefined;
        for (&rows, 0..) |*row, i| {
            var ref: view.Reference = undefined;
            _ = try std.fmt.bufPrint(&ref, "s{d:0>5}", .{i});
            row.* = .{ .target = .{ .session = ref, .position = 1, .ordinal = 0 }, .label = null, .snippet = try .from(&ref), .kind = .label, .archived = false };
        }
        try std.testing.expect(overview.acceptSearchPage(overview.takeSearchWork().?, .{ .rows = rows[0..1], .next = try .from("second"), .catching_up = count == 5 }));
        _ = try rig.press("\x1b[B");
        const second = overview.takeSearchWork().?;
        try Wheel.scroll(rig, .wheel_down, 1);
        try Wheel.expectChat(rig, "s00000");
        try std.testing.expect(overview.acceptSearchPage(second, .{ .rows = rows[1..][0..count], .next = try .from("third"), .catching_up = count == 4 }));
        try Wheel.deliverTick(rig);
        const next = overview.takeSearchWork();
        try std.testing.expectEqual(count == 4, next != null);
        if (next) |asked| try std.testing.expectEqualStrings("third", asked.request.next.slice());
    }
}

const WheelArchive = struct {
    var requests: usize = 0;

    fn open() !*Rig {
        const rig = try openOverview();
        rig.overview.ops.window = window;
        requests = 0;
        return rig;
    }

    fn window(_: *Self, _: client.Requests, asked: session_list.ArchivedWindow, page: *protocol_reply.ArchivedWindowPage) !?protocol_reply.ReadFailure {
        const total = 400;
        const start: usize = switch (asked.cursor) {
            .head => 0,
            .below => |seq| total + 1 - seq,
            .above => |seq| total - seq -| asked.rows,
            .tail => unreachable,
        };
        requests += 1;
        const end = @min(start + asked.rows, total);
        page.* = .{ .since = .{ .instance = @splat(1), .generation = Seen.now.lists }, .count = end - start, .first = total - start, .last = total - end + 1, .more_above = start != 0, .more_below = end != total };
        for (page.rows[0..page.count], start..) |*row, at| {
            var ref: view.Reference = undefined;
            _ = try std.fmt.bufPrint(&ref, "x{d:0>5}", .{at});
            row.* = .{
                .reference = .{ .value = try .from(&ref) },
                .archive_seq = total - at,
                .stopped_at = test_now_s - at,
                .label = .{ .value = try .from(&ref) },
                .first = .{ .position = 1, .admission = 4, .admitted_at = test_now_s - at, .sender = null, .content = .{ .value = .{ .text = .{ .length = 27, .digest = @splat(0) } } } },
                .first_prefix = null,
                .unreadable = false,
            };
        }
        return null;
    }
};

test "Overview wheel takes over an Archived restoration before the saved selection arrives" {
    for ([_]?i16{ null, 10, 4 }) |row| {
        errdefer std.debug.print("wheel row: {any}\n", .{row});
        const rig = try WheelArchive.open();
        defer rig.close();
        const overview = rig.overview;
        const saved: view.Snapshot = .{ .archive = .archived, .selected = .{ .session = "x00077".* }, .top = .{ .reference = "x00080".*, .archive_seq = 320, .heading = false } };
        try view.restore(&overview.state, saved);
        _ = try overview.event(.{ .tick = test_now_s * 1000 });
        while (WheelArchive.requests == 0) {
            try overview.dispatch(.all);
            try std.testing.expect(overview.worker.thread != null);
            try rig.answered();
            _ = try overview.complete();
        }
        try Wheel.expectChat(rig, "x00080");
        const selected = overview.state.selection();
        try std.testing.expect(!std.meta.eql(saved.selected, selected));
        try overview.dispatch(.all);
        try rig.answered();
        try std.testing.expectEqual(2, WheelArchive.requests);
        if (row) |at| {
            try Wheel.turn(rig, .wheel_down, 1, at, null);
            try Wheel.expectChat(rig, "x00089");
        }
        try Wheel.deliverTick(rig);
        _ = try rig.settle();
        try std.testing.expectEqual(2, WheelArchive.requests);
        if (row != null) {
            try std.testing.expectEqual(selected, overview.state.selection());
            try Wheel.expectChat(rig, "x00089");
        } else {
            try std.testing.expectEqual(saved.selected, overview.state.selection());
            try Wheel.expectChat(rig, "x00080");
        }
    }
}

test "Overview wheel before a tab switch cannot scroll retained Archived chats" {
    for ([_]enum { queued, applied, settled, queued_again }{ .queued, .applied, .settled, .queued_again }) |switched| {
        errdefer std.debug.print("switch after {s}\n", .{@tagName(switched)});
        const rig = try Wheel.start(.{ .total = view.max_rows + 8 });
        defer rig.close();
        const overview = rig.overview;
        overview.ops.window = WheelArchive.window;
        WheelArchive.requests = 0;
        _ = try rig.settle();
        _ = try overview.event(.{ .clicked = .{ .target = .archived } });
        _ = try rig.settle();
        try Wheel.expectChat(rig, "x00000");
        _ = try overview.event(.{ .clicked = .{ .target = .sessions } });
        if (switched != .queued) {
            try Wheel.scroll(rig, .wheel_down, 1);
            try Wheel.expectChat(rig, "m00003");
            if (switched != .applied) try Wheel.deliverTick(rig);
        }
        if (switched == .queued or switched == .queued_again) try Wheel.turn(rig, .wheel_down, 40, 4, null);
        _ = try overview.event(.{ .clicked = .{ .target = .archived } });
        try Wheel.expectChat(rig, "x00000");
        try Wheel.deliverTick(rig);
        _ = try rig.settle();
        try std.testing.expectEqual(1, WheelArchive.requests);
        try Wheel.scroll(rig, .wheel_down, 40);
        try Wheel.expectChat(rig, "x00039");
        try Wheel.deliverTick(rig);
        _ = try rig.settle();
        try std.testing.expectEqual(2, WheelArchive.requests);
    }
}

test "Overview wheel keeps the drawn chats when a held Archived reply inserts a page above" {
    try archivedPrepend(.after_draw);
    try archivedPrepend(.before_draw);
    try archivedPrepend(.on_indicator);
    try archivedPrepend(.after_motion);
    try archivedPrepend(.after_leave);
    try archivedPrepend(.draw_then_leave);
    try archivedPrepend(.draw_then_motion);
}

fn archivedPrepend(reply: enum { after_draw, before_draw, on_indicator, after_motion, after_leave, draw_then_leave, draw_then_motion }) !void {
    errdefer std.debug.print("reply order: {s}\n", .{@tagName(reply)});
    const rig = try WheelArchive.open();
    defer rig.close();
    const overview = rig.overview;
    _ = try overview.event(.{ .tick = test_now_s * 1000 });
    _ = try rig.settle();
    _ = try overview.event(.{ .clicked = .{ .target = .archived } });
    _ = try rig.settle();
    for ([_][]const u8{ "x00039", "x00079", "x00119", "x00159", "x00199", "x00239" }) |name| {
        try Wheel.scroll(rig, .wheel_down, 40);
        try Wheel.expectChat(rig, name);
        try Wheel.deliverTick(rig);
        _ = try rig.settle();
    }
    try Wheel.scroll(rig, .wheel_up, 100);
    try Wheel.deliverTick(rig);
    try overview.dispatch(.all);
    try rig.answered();
    try Wheel.turn(rig, .wheel_down, 1, if (reply == .on_indicator) 10 else 4, if (reply == .after_motion) 10 else null);
    if (reply == .draw_then_leave or reply == .draw_then_motion) {
        try Wheel.expectChat(rig, "x00156");
        if (reply == .draw_then_motion) try Wheel.turn(rig, .wheel_down, 0, 4, 10);
    }
    if (reply == .after_leave or reply == .draw_then_leave) {
        var ctx = rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        try overview.app_sessions.widget().handleEvent(&ctx, .mouse_leave);
    }
    if (reply != .after_draw) try Wheel.deliverTick(rig);
    try Wheel.expectChat(rig, "x00156");
    try Wheel.expectChat(rig, "x00162");
    try Wheel.deliverTick(rig);
    _ = try rig.settle();
    try Wheel.expectChat(rig, "x00156");
    try Wheel.expectChat(rig, "x00162");
    try std.testing.expectEqual(8, WheelArchive.requests);
    try Wheel.scroll(rig, .wheel_up, 40);
    try Wheel.expectChat(rig, "x00113");
    try Wheel.deliverTick(rig);
    _ = try rig.settle();
    try std.testing.expectEqual(9, WheelArchive.requests);
}

fn archivedFirstChat(_: *Self, _: client.Requests, _: session_list.ArchivedWindow, page: *protocol_reply.ArchivedWindowPage) !?protocol_reply.ReadFailure {
    const identity: content_value.Reference = .{ .length = 7, .digest = @splat(0x5c) };
    const wire: protocol.ArchivedRow.Fields = .{ .reference = "k7m2qx", .archive_seq = 42, .stopped_at = test_now_s, .label = null, .first = .{ .position = 3, .admission = 9, .admitted_at = 1, .sender = null, .content = .{ .value = .{ .parts = .{ .identity = identity, .owner = .{ .message = 9 } } } } }, .first_prefix = null };
    var json: [protocol.ArchivedRow.Fields.max_json_bytes]u8 = undefined;
    var out = std.Io.Writer.fixed(&json);
    try wire.writeJson(&out);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    page.* = .{ .since = .{ .instance = @splat(1), .generation = Seen.now.lists + 1 }, .count = 1, .first = 42, .last = 42, .more_above = false, .more_below = false };
    page.rows[0] = try std.json.parseFromSliceLeaky(protocol_reply.ArchivedRowRead, arena.allocator(), out.buffered(), .{});
    return null;
}

test "the Overview tick reports a wheel viewport once even if the list has left the frame" {
    var ops = fake_operations;
    ops.window = archivedFirstChat;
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
    try overview.root.widget().handleEvent(&ctx, .tick);
    try std.testing.expect(overview.state.viewport == null);
    _ = try overview.root.widget().draw(draw);
    try overview.app_sessions.widget().handleEvent(&ctx, .mouse_leave);
    _ = try overview.root.widget().draw(draw.withConstraints(.{}, .{ .width = 100, .height = 0 }));
    try overview.root.widget().handleEvent(&ctx, .tick);
    try std.testing.expect(overview.app_sessions.anchor == null);
    const viewport = (overview.state.viewport orelse return error.TestExpectedEqual).archived;
    try std.testing.expectEqualStrings("k7m2qx", &viewport.first);
    try std.testing.expectEqualStrings("k7m2qx", &viewport.last);
    overview.state.viewport = null;
    try overview.root.widget().handleEvent(&ctx, .tick);
    try std.testing.expect(overview.state.viewport == null);
}

test "overview Archived window effect runs one job and its reply becomes the window event" {
    const Window = struct {
        var calls: usize = 0;
        var last: session_list.ArchivedCursor = .head;

        fn window(self: *Self, requests: client.Requests, asked: session_list.ArchivedWindow, page: *protocol_reply.ArchivedWindowPage) !?protocol_reply.ReadFailure {
            calls += 1;
            last = asked.cursor;
            return archivedFirstChat(self, requests, asked, page);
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

test "paged session edges show inert directions even at the loaded boundary" {
    const rig = try openListed();
    defer rig.close();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const state = &rig.overview.state;
    const rows: SessionRows = .{ .state = state, .width = 40, .caps = .{}, .frame = 0 };
    const end = SessionRows.count(&rows, 0);
    const List = @import("widgets/List.zig").List(view.Target);
    const range: List.Range = .{ .first = 1, .end = end };
    const counts: List.Counts = .{ .above = end - SessionRows.count(&rows, 1), .below = SessionRows.count(&rows, end) };
    const counted_marker = (try SessionRows.edge(&rows, .above, range, counts, arena.allocator())).?;
    try std.testing.expectEqualStrings("↑ 1 more", counted_marker.line[0].text);
    try std.testing.expect(try SessionRows.edge(&rows, .below, range, counts, arena.allocator()) == null);
    state.older = true;
    const above = (try SessionRows.edge(&rows, .above, range, counts, arena.allocator())).?;
    const below = (try SessionRows.edge(&rows, .below, range, counts, arena.allocator())).?;
    try std.testing.expectEqualStrings("↑ more", above.line[0].text);
    try std.testing.expectEqualStrings("↓ more", below.line[0].text);
    try std.testing.expect(above.target == null and below.target == null);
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
    try say_text.expect(try std.fmt.bufPrint(&expected, "! {s} not stopped: {s}", .{ &first, view.unanswered(.stop) }), overview.state.notice.?.said());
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
            reply.* = .{ .outcome = .completed };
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
    try std.testing.expect(overview.kept.report == null);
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
    try std.testing.expectEqual(@as(?i32, std.c.getpid()), overview.host_process.of(1, struct {
        pub fn pid(_: @This()) ?i32 {
            return std.c.getpid();
        }
    }{}));
    const second = overview.hostFacts();
    try std.testing.expect(second.observation.facts() == null);
    try std.testing.expect(overview.host_process.sampled == null);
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
            return numberedScratch(dir, init.io, count);
        }
    };
    Scratch.dir = tmp.dir;
    Scratch.count = 0;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = home, .workspace = "/work", .home = home, .directory = home, .default = .of("codex", "gpt-6-luna") }, ops, &cancellation);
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
    try std.testing.expect(overview.kept.report == null);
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
    view.checkConnection(&overview.state, @import("connection_name.zig").Name.parse("work").?);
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

test "the worker resolves the current App settings effort choices without changing discovery" {
    const api = provider_route.nameOf(.openai);
    const Stub = struct {
        var failure: ?anyerror = null;

        fn models(_: *Self, _: client.Requests, _: std.mem.Allocator, job: ModelWork) !ModelBody {
            Seen.now.model_lists += 1;
            if (job != .resolve) return error.TestUnexpectedResult;
            if (failure) |err| {
                failure = null;
                return err;
            }
            const target = &job.resolve.target;
            return .{ .ready = .{ .menu = try model_picker.testMenu(&.{.{
                .provider = target.provider,
                .catalog_provider = "openai",
                .list = .{ .live = .{ .bytes = "" } },
                .exact = target.model.slice(),
            }}) } };
        }

        fn deliverNext(rig: *Rig, ctx: *vxfw.EventContext) !void {
            const overview = rig.overview;
            try overview.dispatch(.all);
            try std.testing.expect(overview.worker.thread != null);
            try rig.answered();
            ctx.redraw = false;
            const before = overview.state.revision();
            try overview.root.widget().handleEvent(ctx, .tick);
            try std.testing.expect(overview.state.revision() != before);
            try std.testing.expect(ctx.redraw);
            try std.testing.expect(try rig.settle() == null);
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = path[0..try tmp.dir.realPath(std.testing.io, &path)];
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = home, .directory = "/requests" }, fake_operations, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    try overview.root.widget().handleEvent(&ctx, .tick);
    try std.testing.expect(try rig.settle() == null);
    overview.ops.models = Stub.models;
    _ = try overview.menuRead(try model_picker.testMenu(&.{.{ .provider = api, .catalog_provider = "openai", .list = .{ .live = .{ .bytes = "visible\n" } } }}));
    try overview.root.openSettings(&ctx);
    const page = &overview.root.settings_page;
    for ([_][]const u8{ "gpt-4.1", "unlisted-custom" }, [_]bool{ true, false }) |id, known| {
        try pin(home, api.slice(), id);
        page.select(.effort);
        try page.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.enter } });
        defer page.cancelChoice();
        var pending = try rig.shown(140, 40);
        defer pending.deinit();
        try std.testing.expectEqual(1, page.panel.cursor.choice.?.list.labels.len);
        const revision = modelsSnapshot(overview).revision;
        const requests = Seen.now.model_lists;
        Stub.failure = if (known) error.InvalidResponse else error.ConnectionResetByPeer;
        try Stub.deliverNext(rig, &ctx);
        try std.testing.expectEqual(requests + 1, Seen.now.model_lists);
        var failure_frame = try rig.shown(46, 30);
        defer failure_frame.deinit();
        try std.testing.expect(std.mem.indexOf(u8, try failure_frame.text(), "Retry") != null);
        try std.testing.expectEqual(revision, modelsSnapshot(overview).revision);
        try page.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.down } });
        try page.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.enter } });
        try Stub.deliverNext(rig, &ctx);
        var resolved = try rig.shown(46, 30);
        defer resolved.deinit();
        const labels = page.panel.cursor.choice.?.list.labels;
        try std.testing.expectEqualStrings("model default", labels[0]);
        try std.testing.expectEqual(known, labels.len == 1);
        const snapshot = modelsSnapshot(overview);
        try std.testing.expectEqual(revision, snapshot.revision);
        try std.testing.expectEqual(known, snapshot.offer(api, id).?.known);
        try std.testing.expectEqual(!known, snapshot.efforts(api, id).contains(.high));
        try std.testing.expectEqual(1, overview.models_menu.entries.len);
        try std.testing.expectEqualStrings("visible", overview.models_menu.entries[0].id);
        try std.testing.expectEqual(requests + 2, Seen.now.model_lists);
    }
}

test "model refresh worker installs a successful reply" {
    const Stub = struct {
        fn models(_: *Self, _: client.Requests, _: std.mem.Allocator, job: ModelWork) !ModelBody {
            if (job != .refresh) return error.TestUnexpectedResult;
            const ticket: client.ModelRefreshTicket = .{ .instance = @splat(1), .generation = 4 };
            if (job.refresh == .begin) return .{ .refresh = .{ .ticket = ticket, .status = .pending, .cause = .none, .menu = .{} } };
            if (!std.mem.eql(u8, &job.refresh.observe.ticket.instance, &ticket.instance) or job.refresh.observe.ticket.generation != ticket.generation) return error.TestUnexpectedResult;
            return .{ .refresh = .{ .ticket = ticket, .status = .succeeded, .cause = .none, .menu = try model_picker.testMenu(&.{.{ .provider = provider_route.nameOf(.codex), .catalog_provider = "openai", .list = .{ .live = .{ .bytes = "fresh\n" } } }}) } };
        }
    };
    var ops = fake_operations;
    ops.models = Stub.models;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, ops, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    _ = try overview.menuRead(try model_picker.testMenu(&.{.{ .provider = provider_route.nameOf(.codex), .catalog_provider = "openai", .list = .{ .live = .{ .bytes = "old\n" } } }}));
    _ = try overview.event(.{ .conversed = .{ .reference = "k7m2qx".*, .work = .idle, .input = .{ .configure = .{ .reserve = .{ .text = "account" } } } } });
    _ = try overview.event(.{ .conversed = .{ .reference = "k7m2qx".*, .work = .idle, .input = .{ .configure = .{ .completed = .{ .outcome = .{ .accepted = null } } } } } });
    view.checkConnection(&overview.state, @import("connection_name.zig").Name.parse("work").?);
    try overview.dispatch(.all);
    try rig.answered();
    _ = try overview.complete();
    try std.testing.expectEqualStrings("old", overview.models_menu.entries[0].id);
    const Observation = struct {
        fn started(current: *Self) !bool {
            try current.dispatch(.all);
            return current.worker.thread != null;
        }
    };
    try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), overview, Observation.started);
    try rig.answered();
    _ = try overview.complete();
    try std.testing.expectEqualStrings("fresh", overview.models_menu.entries[0].id);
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
    const checked = @import("connection_name.zig").Name.parse("work").?;
    const other = @import("connection_name.zig").Name.parse("home").?;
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
    const name = @import("connection_name.zig").Name.parse("work").?;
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
    const base = overview.commands.queued().len;
    try check.submit(backend.context, 1, try connection_editor.Request.capture(overview.init.gpa, name, .{ .remove = @splat(0) }));
    try check.submit(backend.context, 2, try connection_editor.Request.capture(overview.init.gpa, name, .{ .remove = @splat(0) }));
    try std.testing.expectEqual(base + 2, overview.commands.queued().len);
    check.cancel(backend.context, 1);
    try std.testing.expectEqual(@as(usize, 0), Held.count(overview, 1));
    try std.testing.expectEqual(@as(usize, 1), Held.count(overview, 2));
    try std.testing.expectEqual(base + 1, overview.commands.queued().len);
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
    rig.overview.queue(.{ .models = .{ .list = .list } });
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
        const want = try std.fmt.allocPrint(selected.arena.allocator(), "{s}     {s}{s}{s}   {s}", .{ border, if (unicode) case.prefix else case.prefix[0 .. case.prefix.len - 2], if (unicode) "…" else "...", case.age, border });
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

const HeldConfirmation = struct {
    var entered: std.atomic.Value(bool) = .init(false);
    var release: std.atomic.Value(bool) = .init(false);
    var outcome: anyerror!void = {};
    var observed_cancel: bool = false;
    var store_selector: []const u8 = undefined;
    var reported: bool = false;
    var calls: [3]view.Reference = undefined;
    var count: usize = 0;

    fn begin(rig: *Rig, ctx: *vxfw.EventContext, result: anyerror!void) !void {
        entered.store(false, .release);
        release.store(false, .release);
        outcome = result;
        observed_cancel = false;
        reported = false;
        count = 0;
        const overview = rig.overview;
        store_selector = overview.options.store;
        overview.hooks.confirm = confirm;
        overview.hooks.transport_failure = report;
        overview.follow.pending = "b4n8wd".*;
        try overview.followNext(ctx, "k7m2qx".*);
        try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), &entered, test_poll.isSet);
    }

    fn confirm(_: std.process.Init, read: client.ReadContext, store: []const u8, reference: []const u8) !void {
        try std.testing.expectEqualStrings(store_selector, store);
        calls[count] = reference[0..session_id.bytes].*;
        count += 1;
        if (count != 1) return read.requests().check();
        entered.store(true, .release);
        try test_poll.waitUntil(read.io, test_poll.after(read.io, .fromSeconds(10)), &release, test_poll.isSet);
        observed_cancel = read.cancellation.?.stopped.load(.acquire);
        try std.testing.expectEqualStrings("b4n8wd", reference);
        read.origin.* = .host_transport;
        return outcome;
    }

    fn report(_: std.Io, _: []const u8, err: anyerror) anyerror {
        reported = true;
        return if (err == error.ConnectionRefused) error.HostStopping else err;
    }
};

test "Session confirmation on explicit resume attaches before the first keystroke" {
    const rig = try openOverview();
    defer rig.close();
    const overview = rig.overview;
    overview.ops.open = openSession;
    overview.options.open = "b4n8wd".*;
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    try overview.root.widget().handleEvent(&ctx, .init);
    const frontend = overview.app_session.?.frontend.?;
    try std.testing.expectEqualStrings("b4n8wd", frontend.session);
    try app_events.send(&ctx, "early", overview.root.widget(), frontend.widget());
    try std.testing.expectEqualStrings("early", frontend.input.composition().bytes);
}

test "Session confirmation keeps a stop off the highlighted row until the user returns to the list" {
    const Gate = HeldConfirmation;
    const rig = try openListed();
    defer rig.close();
    const overview = rig.overview;
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    defer Gate.release.store(true, .release);
    try Gate.begin(rig, &ctx, {});
    try app_events.send(&ctx, "\x1b[B", overview.root.widget(), overview.widget());
    const highlighted = overview.state.selection().session;
    try std.testing.expectEqual(shownRow(rig, 1), highlighted);
    try std.testing.expect(!std.mem.eql(u8, "b4n8wd", &highlighted));
    try app_events.send(&ctx, "\x18", overview.root.widget(), overview.widget());
    try std.testing.expectEqual(@as(usize, 0), overview.state.request_count);
    var frame = try rig.shown(80, 24);
    defer frame.deinit();
    try std.testing.expect(std.mem.indexOf(u8, try frame.text(), @import("session_notice.zig").opening_not_ready.words) != null);
    try app_events.send(&ctx, "\x1b", overview.root.widget(), overview.widget());
    try std.testing.expect(view.footerNotice(&overview.state) == null);
    try app_events.send(&ctx, "\x18", overview.root.widget(), overview.widget());
    try std.testing.expectEqual(@as(usize, 1), overview.state.request_count);
    Gate.release.store(true, .release);
    try rig.finishOpen(&ctx);
    try std.testing.expectEqual(@as(usize, 0), Seen.now.conversations);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expectEqual(@as(usize, 1), Seen.now.stops);
    try std.testing.expectEqualStrings(&highlighted, &Seen.now.stopped);
}

test "Session confirmation redraws the overview while the roster waits and only attaches the latest choice" {
    const Gate = HeldConfirmation;
    const Roster = struct {
        var entered: std.atomic.Value(bool) = .init(false);
        fn list(_: *Self, requests: client.Requests, _: protocol_reply.SessionListCursor, _: protocol.SessionArchiveFilter, _: *protocol_reply.SessionListPage) !?protocol_reply.ReadFailure {
            entered.store(true, .release);
            try test_poll.waitUntil(requests.io, test_poll.after(requests.io, .fromSeconds(10)), &requests.cancellation.?.stopped, test_poll.isSet);
            return error.Cancelled;
        }
    };
    for ([_]anyerror!void{ {}, error.SessionNotConfigured, error.ConnectionRefused }) |outcome| {
        const rig = try openListed();
        defer rig.close();
        const overview = rig.overview;
        const alias = @as([protocol.max_store_bytes]u8, @splat('/')) ++ "store".*;
        overview.options.store = &alias;
        overview.ops.open = openSession;
        overview.ops.list = Roster.list;
        Roster.entered.store(false, .release);
        overview.queue(.list);
        try overview.dispatch(.all);
        try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), &Roster.entered, test_poll.isSet);
        var ctx = rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        defer Gate.release.store(true, .release);
        try Gate.begin(rig, &ctx, outcome);
        for ([_]u16{ 140, 46 }) |width| {
            var frame = try rig.shown(width, 24);
            defer frame.deinit();
            try std.testing.expect(std.mem.indexOf(u8, try frame.text(), "Archived") != null);
            try std.testing.expect(overview.root.session == null);
        }
        try std.testing.expectEqual(shownRow(rig, 0), overview.state.selection().session);
        const latest = shownRow(rig, 2);
        try app_events.send(&ctx, "\x1b[1;3B\x1b[1;3B", overview.root.widget(), overview.widget());
        Gate.release.store(true, .release);
        try rig.finishOpen(&ctx);
        try std.testing.expect(Gate.observed_cancel and !Gate.reported and !ctx.quit);
        try std.testing.expectEqualSlices(view.Reference, &.{ "b4n8wd".*, latest }, Gate.calls[0..Gate.count]);
        const frontend = overview.app_session.?.frontend.?;
        try std.testing.expectEqualStrings(&latest, frontend.session);
        try std.testing.expect(overview.root.session.?.eql(frontend.widget()));
        try std.testing.expect(overview.follow.return_to == null);
    }
}

test "Session confirmation lands the latest search match when it replaces a pending link" {
    const Gate = HeldConfirmation;
    const rig = try openListed();
    defer rig.close();
    const overview = rig.overview;
    overview.ops.open = openSession;
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    defer Gate.release.store(true, .release);
    try overview.openSearch(&ctx);
    _ = overview.searchStep(.{ .typed = .{ .text = "needle", .cursor = 6 } });
    const target: overview_search.Target = .{ .session = "a1b2c3".*, .position = 17, .ordinal = 2 };
    const row: overview_search.Row = .{ .target = target, .label = null, .snippet = try overview_search.Snippet.from("needle"), .archived = false };
    try std.testing.expect(overview.acceptSearchPage(overview.takeSearchWork().?, .{ .rows = &.{row}, .next = null, .catching_up = false }));
    var listed = try rig.shown(140, 28);
    defer listed.deinit();
    try Gate.begin(rig, &ctx, error.SessionNotConfigured);
    _ = overview.searchStep(.{ .key = .enter });
    try overview.pumpSearch(&ctx);
    Gate.release.store(true, .release);
    try rig.finishOpen(&ctx);
    try std.testing.expect(Gate.observed_cancel and !Gate.reported and !ctx.quit);
    try std.testing.expectEqualSlices(view.Reference, &.{ "b4n8wd".*, target.session }, Gate.calls[0..Gate.count]);
    const frontend = overview.app_session.?.frontend.?;
    try std.testing.expectEqualStrings(&target.session, frontend.session);
    try std.testing.expectEqualDeep(@as(?feed_window.Key, .{ .position = target.position, .ordinal = target.ordinal }), frontend.asks.reveal.queued);
    try std.testing.expect(overview.follow.return_to == null);
}

test "Session confirmation propagates a fatal Store failure on wake and during departure" {
    const Gate = HeldConfirmation;
    const Action = enum { current, escape, replace, leave, departure };
    for (std.enums.values(Action)) |action| {
        const rig = try openListed();
        defer rig.close();
        const overview = rig.overview;
        var ctx = rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        defer Gate.release.store(true, .release);
        try Gate.begin(rig, &ctx, error.CanonicalStoreFailure);
        switch (action) {
            .current => {},
            .escape => try app_events.send(&ctx, "\x1b", overview.root.widget(), overview.widget()),
            .replace => try overview.appNext(&ctx, .{ .open = .{ .reference = "k7m2qx".* } }),
            .leave => _ = try overview.event(.leave),
            .departure => overview.stopApp(),
        }
        Gate.release.store(true, .release);
        if (action == .departure) {
            var buffer: [4096]u8 = undefined;
            _ = try finishedWith(rig, {}, error.CanonicalStoreFailure, &buffer);
        } else try std.testing.expectError(error.CanonicalStoreFailure, rig.finishOpen(&ctx));
        try std.testing.expectEqual(@as(usize, 1), Gate.count);
        try std.testing.expect(!Gate.reported);
        try std.testing.expectEqual(action != .current, Gate.observed_cancel);
    }
}

test "Session confirmation discards late failures on departure and navigation and reports a current failure on wake" {
    const Gate = HeldConfirmation;
    const Action = enum { quit, leave, upgrade, escape, settings, search, current };
    for (std.enums.values(Action)) |action| {
        errdefer std.debug.print("action: {s}\n", .{@tagName(action)});
        const rig = try openListed();
        defer rig.close();
        const overview = rig.overview;
        var ctx = rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        defer Gate.release.store(true, .release);
        try Gate.begin(rig, &ctx, error.ConnectionRefused);
        switch (action) {
            .quit => try app_events.send(&ctx, "\x03", overview.root.widget(), overview.widget()),
            .leave => _ = try overview.event(.leave),
            .upgrade => {
                try overview.startUpgrade();
                try std.testing.expect(!try overview.quiesceUpgrade());
            },
            .escape => try app_events.send(&ctx, "\x1b", overview.root.widget(), overview.widget()),
            .settings => try overview.appNext(&ctx, .open_settings),
            .search => try overview.appNext(&ctx, .open_search),
            .current => {},
        }
        try std.testing.expectEqual(action == .quit, ctx.quit);
        try std.testing.expect(!Gate.reported);
        Gate.release.store(true, .release);
        try rig.finishOpen(&ctx);
        try std.testing.expectEqual(action != .current, Gate.observed_cancel);
        try std.testing.expectEqual(action == .current, Gate.reported);
        try std.testing.expectEqual(action == .quit or action == .current, ctx.quit);
        if (action == .current) {
            const failed_open = overview.app_session.?;
            try std.testing.expectEqualStrings("b4n8wd", &failed_open.session);
            try std.testing.expectError(error.HostStopping, failed_open.ended);
        } else try std.testing.expect(overview.app_session == null);
    }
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
            return numberedScratch(dir, init.io, count);
        }
    };
    Scratch.dir = tmp.dir;
    Scratch.count = 0;
    var ops = fake_operations;
    ops.open = openSession;
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = home, .workspace = "/work", .home = home, .directory = home, .default = .of("codex", "gpt-6-luna") }, ops, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    overview.hooks.scratch = Scratch.scratch;
    defer if (overview.app_session) |left| overview.disposeSession(left);
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    overview.follow.pending = "m3n4p5".*;
    overview.hooks.confirm = struct {
        fn confirm(_: std.process.Init, _: client.ReadContext, _: []const u8, reference: []const u8) !void {
            if (std.mem.eql(u8, reference, "m3n4p5")) return error.SessionNotConfigured;
        }
    }.confirm;
    overview.root.committed = .chat;
    try overview.root.beginSwitch(std.testing.allocator, overview.attention.vx, "k7m2qx".*);
    defer overview.root.endSwitch();
    try overview.followNext(&ctx, "k7m2qx".*);
    try rig.finishOpen(&ctx);
    try std.testing.expect(!ctx.quit);
    const reopened = overview.app_session.?;
    try std.testing.expectEqualStrings("k7m2qx", &reopened.session);
    const now_ms: u64 = @intCast(@max(std.Io.Clock.real.now(overview.init.io).toMilliseconds(), 0));
    try say_text.expect(view.Opening.missing_notice.words, reopened.frontend.?.notice.current(now_ms).?);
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
    try rig.finishOpen(&ctx);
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
            if (layout.open and overview.root.session == null) try overview.root.openSession(&ctx, .{ .widget = session.widget(), .readiness = .immediate });
            if (!layout.open and overview.root.session != null) try overview.root.closeSession(&ctx);
            _ = try overview.root.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = layout.width, .height = 24 }, .cell_size = .{} });
            const drawn: view.Drawn = .{ .first = overview.app_sessions.shown.first, .end = overview.app_sessions.shown.end };
            const awake_ms = overview.animationMs();
            const deadline = view.nextRedrawAt(&overview.state, drawn, overview.caps, awake_ms);
            for (0..2) |_| {
                overview.frames.dueAt(if (spinning) awake_ms else deadline);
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
        try std.testing.expectEqual(width - 2, overview.state.size.width);
        try std.testing.expectEqual(@as(usize, 1), Find.count(surface, header));
        try std.testing.expectEqual(@as(usize, 1), Find.count(surface, overview.widget()));
    }
    const chat: vxfw.Text = .{ .text = "Chat", .width_basis = .parent };
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    try overview.root.openSession(&ctx, .{ .widget = chat.widget(), .readiness = .immediate });
    const wide = try overview.root.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 140, .height = 40 }, .cell_size = .{} });
    const panes = wide.children[0].surface.children;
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
        const span = for (overview.app_sessions.shown_at) |item| {
            if (item.target != null) break item;
        } else return error.TestExpectedEqual;
        var ctx = rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        try overview.app_sessions.widget().handleEvent(&ctx, .{ .mouse = .{ .col = 1, .row = @intCast(span.row), .button = .none, .type = .motion, .mods = .{} } });
        try std.testing.expect(overview.app_sessions.anchor != null);
        for (0..4) |_| try appKey(overview, &ctx, .{ .key_press = .{ .codepoint = vaxis.Key.down, .mods = .{ .shift = shift } } }, .{ .under = .main, .pasted = false });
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
            return numberedScratch(dir, init.io, count);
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
            try overview.root.openSession(ctx, .{ .widget = overview.app_sessions.widget(), .readiness = .immediate });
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
    try app_events.mouse(&ctx, frame, .{ .col = 4, .row = @intCast(origin.row + Find.row(overview, "k7m2qx")), .button = .left, .type = .release, .mods = .{} });
    try std.testing.expect(overview.root.session.?.eql(original));
    try std.testing.expect(overview.follow.pending == null);
    try std.testing.expectEqual(@as(usize, 0), Seen.now.conversations);
    try app_events.mouse(&ctx, frame, .{ .col = 4, .row = @intCast(origin.row + Find.row(overview, "b4n8wd")), .button = .left, .type = .press, .mods = .{} });
    try app_events.mouse(&ctx, frame, .{ .col = 4, .row = @intCast(origin.row + Find.row(overview, "b4n8wd")), .button = .left, .type = .release, .mods = .{} });
    try rig.finishOpen(&ctx);
    try std.testing.expectEqual(@as(usize, 1), Seen.now.conversations);
    try std.testing.expectEqualStrings("b4n8wd", &Seen.now.conversed);
    try std.testing.expect(overview.follow.pending == null);
    try std.testing.expect(!ctx.quit);
}

fn testWidgetOrigin(surface: vxfw.Surface, target: vxfw.Widget, from: vxfw.RelativePoint) ?vxfw.RelativePoint {
    if (surface.widget.eql(target)) return from;
    for (surface.children) |child| {
        if (testWidgetOrigin(child.surface, target, .{ .row = from.row + child.origin.row, .col = from.col + child.origin.col })) |found| return found;
    }
    return null;
}

test "modified clicks mark without opening a chat across the overflow threshold" {
    for ([_]bool{ false, true }) |shift| for ([_]u16{ 7, 8 }) |height| {
        const rig = try openListed();
        defer rig.close();
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var ctx = rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        const dc: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 140, .height = height }, .cell_size = .{} };
        const frame = try rig.overview.root.widget().draw(dc);
        const list = &rig.overview.app_sessions;
        try std.testing.expectEqual(height == 7, list.shown.end < listed_references.len);
        const origin = testWidgetOrigin(frame, list.widget(), .{ .row = 0, .col = 0 }) orelse return error.NoList;
        const span = for (list.shown_at) |s| {
            if (s.target != null and s.target.? == .open) break s;
        } else return error.NoRow;
        var mouse: vaxis.Mouse = .{ .col = @intCast(origin.col + 5), .row = @intCast(origin.row + span.row), .button = .left, .type = .press, .mods = .{ .ctrl = !shift, .shift = shift } };
        try app_events.mouse(&ctx, frame, mouse);
        try std.testing.expect(ctx.consume_event);
        mouse.type = .release;
        try app_events.mouse(&ctx, frame, mouse);
        try std.testing.expect(rig.overview.state.marked(span.target.?.open));
        try std.testing.expect(!rig.overview.state.carrying());
        try std.testing.expect(rig.overview.root.switching == null);
        try std.testing.expect(rig.overview.confirmation.task.thread == null);
    };
}

test "a chat row pressed in the list and released on the Archived tab archives it, and a release off every list does not" {
    const Find = struct {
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
                    const list = testWidgetOrigin(frame, rig.overview.app_sessions.widget(), .{ .row = 0, .col = 0 }).?;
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
    const Release = enum { tab, outside, escape, escape_pressed, escape_idle };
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
        if (released != .tab and released != .outside) try appClick(rig.overview, &ctx, .{ .mark = .{ .reference = carried } });
        if (released == .escape_idle) {
            _ = try rig.press("\x1b[27u");
            try std.testing.expect(!rig.overview.state.marked(carried));
            continue;
        }
        const press = try Find.cell(rig, arena.allocator(), 140, .{ .row = carried });
        try app_events.mouse(&ctx, press.frame, .{ .col = @intCast(press.col), .row = @intCast(press.row), .button = .left, .type = .press, .mods = .{} });
        try std.testing.expectEqualStrings(&carried, &rig.overview.state.carry.pressed.?.open);
        if (released == .escape_pressed) {
            _ = try rig.press("\x1b[27u");
            try std.testing.expect(rig.overview.state.marked(carried));
            try std.testing.expect(!rig.overview.state.carrying());
            continue;
        }
        const away = try Find.cell(rig, arena.allocator(), 140, .{ .row = other });
        try app_events.mouse(&ctx, away.frame, .{ .col = @intCast(away.col), .row = @intCast(away.row), .button = .left, .type = .drag, .mods = .{} });
        try std.testing.expect(rig.overview.state.carry.dragging());
        var release = switch (released) {
            .escape_pressed, .escape_idle => unreachable,
            .tab, .escape => try Find.cell(rig, arena.allocator(), 140, .archived),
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
        if (released == .escape) {
            _ = try rig.press("\x1b[27u");
            try std.testing.expect(rig.overview.state.marked(carried));
            try std.testing.expect(!rig.overview.state.carrying());
        }
        try app_events.mouse(&ctx, release.frame, .{ .col = @intCast(release.col), .row = @intCast(release.row), .button = .left, .type = .release, .mods = .{} });
        try std.testing.expect(!rig.overview.state.carry.dragging());
        try std.testing.expect(rig.overview.state.carry.pressed == null);
        if (released == .outside) {
            const tab = try Find.cell(rig, arena.allocator(), 140, .archived);
            try app_events.mouse(&ctx, tab.frame, .{ .col = 100, .row = 20, .button = .left, .type = .press, .mods = .{} });
            try app_events.mouse(&ctx, tab.frame, .{ .col = @intCast(tab.col), .row = @intCast(tab.row), .button = .left, .type = .drag, .mods = .{} });
            try app_events.mouse(&ctx, tab.frame, .{ .col = @intCast(tab.col), .row = @intCast(tab.row), .button = .left, .type = .release, .mods = .{} });
        }
        try std.testing.expect(try rig.settle() == null);
        try std.testing.expectEqual(@as(usize, 0), Seen.now.conversations);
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
                if (open) try overview.root.openSession(&events, .{ .widget = session.widget(), .readiness = .immediate }) else try overview.root.closeSession(&events);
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

test "App list click opens its chat and retires the open one" {
    const Click = struct {
        var dir: std.Io.Dir = undefined;
        var files: u8 = 0;
        fn scratch(init: std.process.Init) !std.Io.File {
            files += 1;
            return numberedScratch(dir, init.io, files);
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
            try overview.root.openSession(ctx, .{ .widget = overview.app_sessions.widget(), .readiness = .immediate });
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    Click.dir = tmp.dir;
    for ([_]bool{ false, true }) |open| {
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
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        try app_events.mouse(&ctx, frame, .{ .col = 4, .row = @intCast(at.row + row), .button = .left, .type = .press, .mods = .{} });
        try app_events.mouse(&ctx, frame, .{ .col = 4, .row = @intCast(at.row + row), .button = .left, .type = .release, .mods = .{} });
        try rig.finishOpen(&ctx);
        try std.testing.expectEqual(@as(usize, 1), Seen.now.conversations);
        try std.testing.expect(overview.follow.pending == null);
        try std.testing.expect(!ctx.quit);
        try std.testing.expectEqualStrings("b4n8wd", &Seen.now.conversed);
        try std.testing.expectEqualStrings("b4n8wd", &overview.state.cursor.selected.session);
        try std.testing.expectEqual(@as(usize, @intFromBool(open)), overview.retired.items.len);
    }
}

test "App root navigation shows and focuses the main pane before every Session selection" {
    const Nav = struct {
        var dir: std.Io.Dir = undefined;
        var files: u8 = 0;
        var inits: usize = 0;
        fn scratch(init: std.process.Init) !std.Io.File {
            files += 1;
            return numberedScratch(dir, init.io, files);
        }
        fn open(overview: *Self, ctx: *vxfw.EventContext) !void {
            try std.testing.expect(overview.root.session == null);
            try std.testing.expect(!overview.root.input.layer.settingsOpen());
            try std.testing.expect((try focus(ctx)).eql(overview.widget()));
            Seen.now.conversations += 1;
            Seen.now.conversed = overview.opened;
            try overview.root.openSession(ctx, .{ .widget = @This().widget(overview), .readiness = .immediate });
            if (overview.root.switching) |pending| {
                const target = pending.handoff.view().visit.?;
                overview.root.visit(.{ .bound = overview.visits.bind(target, &overview.opened).? });
            }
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
                        try overview.carryPointer(&ctx, .{ .over = .{ .open = target }, .phase = .released });
                        try rig.finishOpen(&ctx);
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
            return numberedScratch(dir, init.io, files);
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
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = home, .directory = "/requests", .default = .of("codex", "gpt-6-luna") }, fake_operations, &cancellation);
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

fn confirmedSettingsChat(home: []const u8, cancellation: *client.Cancellation, provider: []const u8, selectors: new_session_selection.Intent) !*Rig {
    var readiness: preferences.Readinesses = .initFill(.configured);
    readiness.set(ConnectionName.parse(provider).?, .configured);
    const saved = try preferences.update(home, .{ .provider = .{ .set = provider }, .model = .{ .set = "saved" }, .reasoning_effort = .{ .set = .medium } }, &readiness);
    const rig = try Rig.open(.{ .store = home, .workspace = "/work", .home = home, .directory = home, .default = .of(selectors.provider orelse provider, selectors.model orelse "saved"), .selectors = selectors }, fake_operations, cancellation);
    errdefer rig.close();
    const facts = protocol.connectionsOfRoutes(.{ .codex = .endpoint, .openai = .unserved, .chatgpt = .unserved });
    try rig.readChatRoutes(facts);
    try rig.overview.rememberConfirmed(.{ .revision = saved.revision(), .accepted = .{
        .store = try .from(home),
        .choice = .{ .connection = view.pn(.codex), .model = try .from("remembered"), .effort = .high },
    } });
    return rig;
}

test "New chat facts select the second served connection in launch and Settings" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.setPermissions(std.testing.io, .fromMode(0o700));
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = path[0..try tmp.dir.realPath(std.testing.io, &path)];
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = home, .workspace = "/work", .home = home, .directory = home }, fake_operations, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    overview.hooks.ready = struct {
        fn ready(_: std.process.Init, _: []const u8) preferences.Readinesses {
            var local: preferences.Readinesses = .initFill(.missing);
            local.set(view.pn(.openai), .configured);
            return local;
        }
    }.ready;
    const routes = protocol.connectionsOfRoutes(.{ .codex = .chatgpt_device, .openai = .key_file, .chatgpt = .unserved });
    try std.testing.expectEqualStrings("openai", routes.items[1].name.slice());
    try rig.readChatRoutes(routes);
    const launch: new_session_selection.Snapshot = .{ .intent = .{}, .defaults = .{} };
    const local = overview.localConnections();
    const choice = try launch.choose(null, .resolved, .init(local, &routes));
    try std.testing.expectEqualStrings("openai", choice.?.provider.slice());
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    try overview.root.openSettings(&ctx);
    const page = &overview.root.settings_page;
    page.select(.model);
    try std.testing.expectEqualStrings("Choose a model", page.fields[@backingInt(AppSettings.Row.model)].value);
    try page.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.enter } });
    try std.testing.expect(page.hasChoice());
    try std.testing.expectEqualStrings("openai", page.model_choice.pickProvider().slice());
    try std.testing.expectEqualStrings("openai", overview.state.nextStart().?.provider.slice());
    try std.testing.expect(overview.state.nextStart().?.needsModel());
}

test "New chat facts reconsider the only usable connection when the Host adds or replaces a route" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.setPermissions(std.testing.io, .fromMode(0o700));
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = path[0..try tmp.dir.realPath(std.testing.io, &path)];
    for ([_]bool{ false, true }) |replace| {
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = home, .workspace = "/work", .home = home, .directory = home }, fake_operations, &cancellation);
        defer rig.close();
        const overview = rig.overview;
        try rig.readChatRoutes(protocol.connectionsOfRoutes(.{ .codex = .chatgpt_device, .openai = .unserved, .chatgpt = .unserved }));
        try std.testing.expectEqualStrings("codex", overview.state.nextStart().?.provider.slice());
        _ = try rig.press("\rkeep this");
        try rig.readChatRoutes(protocol.connectionsOfRoutes(.{ .codex = if (replace) .unserved else .chatgpt_device, .openai = .endpoint, .chatgpt = .unserved }));
        const frontend = overview.app_session.?.frontend.?;
        try std.testing.expectEqualStrings("keep this", frontend.input.composition().bytes);
        try std.testing.expectEqualStrings("codex", frontend.draftCreation().?.route.connection.slice());
        try std.testing.expectEqualStrings(@import("product_defaults.zig").recommended_model, frontend.draftCreation().?.route.model.slice());
        if (replace) {
            const next = overview.state.nextStart() orelse return error.TestExpectedBinding;
            try std.testing.expectEqualStrings("openai", next.provider.slice());
            try std.testing.expect(next.needsModel());
        } else try std.testing.expect(overview.state.nextStart() == null);
    }
}

test "New chat facts keep a remembered recommendation only for its Store" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.setPermissions(std.testing.io, .fromMode(0o700));
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = path[0..try tmp.dir.realPath(std.testing.io, &path)];
    const model = @import("product_defaults.zig").recommended_model;
    try std.testing.expect(try preferences.rememberChat(home, 0, .{
        .store = try .from(home),
        .connection = view.pn(.codex),
        .model = try .from(model),
        .effort = .high,
    }, .keep));
    for ([_]bool{ true, false }) |same| {
        const store = if (same) home else "/other-store";
        var cancellation: client.Cancellation = .{};
        const launch: new_session_selection.Snapshot = .{ .intent = .{}, .defaults = try preferences.load(home) };
        var local: preferences.Readinesses = .initFill(.missing);
        local.set(view.pn(.codex), .configured);
        const choice = try launch.choose(store, .resolved, .init(local, null));
        const rig = try Rig.open(.{ .store = store, .workspace = "/work", .home = home, .directory = home, .default = Options.chatDefault(choice) }, fake_operations, &cancellation);
        defer rig.close();
        const overview = rig.overview;
        try std.testing.expectEqualStrings(model, overview.state.nextStart().?.model.slice());
        try rig.readChatRoutes(protocol.connectionsOfRoutes(.{ .codex = .endpoint, .openai = .unserved, .chatgpt = .unserved }));
        const next = overview.state.nextStart() orelse return error.TestExpectedBinding;
        try std.testing.expectEqualStrings("codex", next.provider.slice());
        try std.testing.expectEqualStrings(if (same) model else "", next.model.slice());
        if (!same) {
            try overview.rememberConfirmed(.{ .revision = launch.defaults.revision(), .accepted = .{
                .store = try .from(store),
                .choice = .{ .connection = view.pn(.codex), .model = try .from(model), .effort = .high },
            } });
            try rig.readChatRoutes(protocol.connectionsOfRoutes(.{ .codex = .endpoint, .openai = .endpoint, .chatgpt = .unserved }));
            try std.testing.expectEqualStrings(model, overview.state.nextStart().?.model.slice());
        }
    }
}

test "New chat facts wait for first-run sign-in to select the Store and binding" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.setPermissions(std.testing.io, .fromMode(0o700));
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = path[0..try tmp.dir.realPath(std.testing.io, &path)];
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/before", .workspace = "/work", .home = home, .directory = home, .sign_in = true }, fake_operations, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    overview.hooks.ready = Rig.noneReady;
    try overview.prepareLaunch(.defaults);
    try rig.readChatRoutes(protocol.connectionsOfRoutes(.{ .codex = .chatgpt_device, .openai = .unserved, .chatgpt = .unserved }));
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    try overview.root.widget().handleEvent(&ctx, .init);
    try overview.root.widget().handleEvent(&ctx, .tick);
    try std.testing.expect(overview.state.nextStart() == null);
    try std.testing.expect(overview.worker.thread == null);
    try signedIn(overview, &ctx, .{ .binding = .{ .provider = try .from("codex"), .model = try .from("gpt-6-luna") }, .store = try .from("/after") });
    try std.testing.expectEqualStrings("/after", overview.options.store);
    try std.testing.expectEqualStrings("gpt-6-luna", overview.state.nextStart().?.model.slice());
    try std.testing.expect(!overview.root.input.signInOpen());
}

test "New chat facts follow sign-in with unchanged Host routes" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.setPermissions(std.testing.io, .fromMode(0o700));
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = path[0..try tmp.dir.realPath(std.testing.io, &path)];
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = home, .workspace = "/work", .home = home, .directory = home }, fake_operations, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    const routes = protocol.connectionsOfRoutes(.{ .codex = .chatgpt_device, .openai = .key_file, .chatgpt = .unserved });
    overview.hooks.ready = Rig.noneReady;
    try rig.readChatRoutes(routes);
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    try overview.root.openSettings(&ctx);
    const page = &overview.root.settings_page;
    page.select(.model);
    try std.testing.expectEqualStrings("Choose a connection", page.fields[@backingInt(AppSettings.Row.model)].value);
    try std.testing.expect(overview.state.nextStart() == null);
    try overview.root.openSignIn(&ctx);
    overview.hooks.ready = Rig.codexReady;
    const model = @import("product_defaults.zig").recommended_model;
    try signedIn(overview, &ctx, .{ .binding = .{ .provider = try .from("codex"), .model = try .from(model) }, .store = try .from(home) });
    try rig.readChatRoutes(routes);
    page.select(.model);
    try std.testing.expectEqualStrings(model, page.fields[@backingInt(AppSettings.Row.model)].value);
    const next = overview.state.nextStart() orelse return error.TestExpectedBinding;
    try std.testing.expectEqualStrings("codex", next.provider.slice());
    try std.testing.expectEqualStrings(model, next.model.slice());
}

test "New chat facts follow sign-out with unchanged Host routes and preserve drafts and confirmations" {
    for ([_]bool{ false, true }) |confirmed| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try tmp.dir.setPermissions(std.testing.io, .fromMode(0o700));
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const home = path[0..try tmp.dir.realPath(std.testing.io, &path)];
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = home, .workspace = "/work", .home = home, .directory = home }, fake_operations, &cancellation);
        defer rig.close();
        const overview = rig.overview;
        const routes = protocol.connectionsOfRoutes(.{ .codex = .chatgpt_device, .openai = .key_file, .chatgpt = .unserved });
        try rig.readChatRoutes(routes);
        const model = @import("product_defaults.zig").recommended_model;
        if (confirmed) try overview.rememberConfirmed(.{ .revision = (try preferences.load(home)).revision(), .accepted = .{
            .store = try .from(home),
            .choice = .{ .connection = view.pn(.codex), .model = try .from(model), .effort = .high },
        } });
        _ = try rig.press("\rkeep this");
        var ctx = rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        try overview.root.openSettings(&ctx);
        const page = &overview.root.settings_page;
        page.select(.model);
        try std.testing.expectEqualStrings(model, page.fields[@backingInt(AppSettings.Row.model)].value);
        page.local_sign_out = .{ .pending = .device_code };
        overview.hooks.ready = Rig.noneReady;
        overview.job = .{ .sign_out = .device_code };
        overview.answer = .{ .signed_out = .{ .device_code = .removed } };
        _ = try overview.deliver({});
        try rig.readChatRoutes(routes);
        try page.widget().handleEvent(&ctx, .tick);
        page.select(.model);
        try std.testing.expectEqualStrings("Choose a connection", page.fields[@backingInt(AppSettings.Row.model)].value);
        if (confirmed) {
            const next = overview.state.nextStart() orelse return error.TestExpectedBinding;
            try std.testing.expectEqualStrings(model, next.model.slice());
        } else try std.testing.expect(overview.state.nextStart() == null);
        const frontend = overview.app_session.?.frontend.?;
        try std.testing.expectEqualStrings("keep this", frontend.input.composition().bytes);
        try std.testing.expectEqualStrings("codex", frontend.draftCreation().?.route.connection.slice());
        try std.testing.expectEqualStrings(model, frontend.draftCreation().?.route.model.slice());
    }
}

test "startup model uses the visible connection after a second usable route appears" {
    try Rig.pickAfterRouteChange(false);
}

test "startup model reports a removed connection instead of silently closing Settings" {
    try Rig.pickAfterRouteChange(true);
}

test "New chat facts redraw open Settings when a delayed Host identifies an endpoint" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.setPermissions(std.testing.io, .fromMode(0o700));
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = path[0..try tmp.dir.realPath(std.testing.io, &path)];
    _ = try preferences.update(home, .{ .provider = .{ .set = "codex" } }, &.initFill(.missing));
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = home, .workspace = "/work", .home = home, .directory = home }, fake_operations, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    try overview.applySavedDefault(null);
    try std.testing.expect(!overview.state.nextStart().?.needsModel());
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    try overview.root.openSettings(&ctx);
    const page = &overview.root.settings_page;
    page.select(.model);
    try std.testing.expect(page.modelTarget() != null);
    const routes = protocol.connectionsOfRoutes(.{ .codex = .endpoint, .openai = .unserved, .chatgpt = .unserved });
    try rig.readChatRoutes(routes);
    ctx.redraw = false;
    try page.widget().handleEvent(&ctx, .tick);
    try std.testing.expect(ctx.redraw);
    page.select(.model);
    try std.testing.expectEqualStrings("Choose a model", page.fields[@backingInt(AppSettings.Row.model)].value);
    try std.testing.expect(page.modelTarget() == null);
    try std.testing.expect(overview.state.nextStart().?.needsModel());
}

test "Settings publishes the next New chat without changing an open draft" {
    const Case = struct {
        edit: preferences.Edit,
        draft: bool = false,
        launch: enum { defaults, model, named } = .defaults,
        later_save: bool = false,
        model: []const u8,
        effort: ?model_capability.ReasoningEffort,
    };
    const low: preferences.Edit = .{ .reasoning_effort = .{ .set = .low } };
    for ([_]Case{
        .{ .edit = .{ .notifications = false }, .model = "remembered", .effort = .high },
        .{ .edit = low, .draft = true, .model = "remembered", .effort = .high },
        .{ .edit = low, .model = "saved", .effort = .low },
        .{ .edit = .{ .reasoning_effort = .clear }, .model = "saved", .effort = null },
        .{ .edit = low, .launch = .model, .model = "explicit", .effort = .low },
        .{ .edit = low, .launch = .named, .draft = true, .model = "remembered", .effort = .high },
        .{ .edit = low, .launch = .named, .model = "explicit", .effort = .low },
        .{ .edit = .{ .model = .{ .set = "published" } }, .later_save = true, .model = "published", .effort = .medium },
    }) |case| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try tmp.dir.setPermissions(std.testing.io, .fromMode(0o700));
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const home = path[0..try tmp.dir.realPath(std.testing.io, &path)];
        var cancellation: client.Cancellation = .{};
        const rig = try confirmedSettingsChat(home, &cancellation, "codex", switch (case.launch) {
            .defaults => .{},
            .model => .{ .model = "explicit" },
            .named => .{ .store = home, .provider = "codex", .model = "explicit" },
        });
        defer rig.close();
        const overview = rig.overview;
        if (case.draft) _ = try rig.press("\rkeep this");
        try overview.saveDefaults(case.edit);
        if (case.later_save) {
            try overview.dispatch(.all);
            try rig.answered();
            try pin(home, "codex", "later");
        }
        _ = try rig.settle();
        try std.testing.expectEqual(AppSettings.SaveState.saved, overview.defaultsSave());
        if (!case.draft) _ = try rig.press("\r");
        const frontend = overview.app_session.?.frontend.?;
        const creation = frontend.draftCreation().?;
        try std.testing.expectEqualStrings(if (case.draft) "keep this" else "", frontend.input.composition().bytes);
        try std.testing.expectEqualStrings("codex", creation.route.connection.slice());
        try std.testing.expectEqualStrings(case.model, creation.route.model.slice());
        try std.testing.expectEqual(case.effort, creation.route.effort orelse creation.preferences.reasoning_effort);
    }
}

test "Settings publishes the next New chat without a sendable model when the saved connection is unavailable" {
    for ([_][]const u8{ "openai", "retired" }) |provider| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try tmp.dir.setPermissions(std.testing.io, .fromMode(0o700));
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const home = path[0..try tmp.dir.realPath(std.testing.io, &path)];
        var cancellation: client.Cancellation = .{};
        const rig = try confirmedSettingsChat(home, &cancellation, provider, .{});
        defer rig.close();
        const overview = rig.overview;
        try overview.saveDefaults(.{ .reasoning_effort = .{ .set = .low } });
        _ = try rig.settle();
        try std.testing.expectEqual(AppSettings.SaveState.saved, overview.defaultsSave());
        _ = try rig.press("\r");
        const frontend = overview.app_session.?.frontend.?;
        const creation = frontend.draftCreation().?;
        try std.testing.expectEqualStrings("codex", creation.route.connection.slice());
        try std.testing.expectEqualStrings("", creation.route.model.slice());
        try std.testing.expectEqual(@as(?model_capability.ReasoningEffort, .low), creation.preferences.reasoning_effort);
        _ = try rig.press("hold this\r");
        try std.testing.expectEqualStrings("hold this", frontend.input.composition().bytes);
        try std.testing.expect(frontend.submission.core.intent == null);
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
        const rig = try Rig.open(.{ .store = home, .workspace = "/work", .home = home, .directory = home, .default = .of("openai", ""), .selectors = .{ .provider = "openai" } }, fake_operations, &cancellation);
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
    try std.testing.expectEqual(@as(?upgrade_status.Run, .checking), backend.upgrade_facts(backend.context).run);
    try std.testing.expect(!overview.upgrade_job.life.started());
    try std.testing.expectEqual(@as(usize, 0), overview.commands.queued().len);
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    try overview.root.openSettings(&ctx);
    ctx.phase = .capturing;
    try overview.root.widget().captureEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.escape } });
    try std.testing.expect(!overview.upgrade_job.life.cancelling);
    try std.testing.expect(!overview.root.input.layer.settingsOpen());
    try overview.root.widget().captureEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.escape } });
    try std.testing.expect(overview.upgrade_job.life.cancelling);
    try overview.root.openSettings(&ctx);
    const page = overview.root.settings_page.widget();
    const selected = overview.state.cursor.selected;
    try app_events.send(&ctx, "x\x1b[H\x18", overview.root.widget(), page);
    try std.testing.expectEqual(selected, overview.state.cursor.selected);
    try std.testing.expect(!ctx.quit and overview.root.input.layer.settingsOpen());
    _ = try overview.event(.leave);
    try std.testing.expectError(error.UpgradeUnavailable, overview.startUpgrade());
}

test "Connections settles a confirmed built-in sign-out even when the window closes" {
    const io = std.testing.io;
    const policy = @import("codex_credential_policy.zig");
    const auth = @import("codex_auth.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var private = try tmp.dir.createDirPathOpen(io, "private", .{ .permissions = .fromMode(0o700) });
    private.close(io);
    try tmp.dir.writeFile(io, .{
        .sub_path = "private/codex.json",
        .data = "version=3\ngeneration=1\naccount_id=" ++ policy.fixture_account_id ++
            "\nfedramp=0\nid_token=" ++ policy.fixture_id_token ++ "\naccess_token=" ++ policy.fixture_access_token ++
            "\nrefresh_token=synthetic-refresh\nexpires_at=4102444800\nrefreshed_at=100\nstate=ready\n",
        .flags = .{ .permissions = .fromMode(0o600) },
    });
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    var credential_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&credential_buffer, "{s}/private/codex.json", .{home});
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = home, .directory = "/requests" }, fake_operations, &cancellation);
    defer rig.close();
    try rig.environ.put("RUI_CODEX_CREDENTIAL_FILE", path);
    const overview = rig.overview;
    const backend = overview.settingsBackend();
    try backend.sign_out.?(backend.context, .device_code);
    try std.testing.expectError(error.ConnectionSettingsBusy, backend.sign_out.?(backend.context, .browser));
    try std.testing.expect(try auth.localStatus(path, 100) != .missing);
    _ = try overview.event(.leave);
    try overview.flushSaves();
    try std.testing.expectEqual(.missing, try auth.localStatus(path, 100));
}

test "Connections keeps staged key cleanup instructions after a failed save on screen or departure" {
    for ([_]bool{ false, true }) |leaving| {
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, fake_operations, &cancellation);
        defer rig.close();
        const overview = rig.overview;
        const backend = overview.settingsBackend();
        const name = ConnectionName.parse("edge").?;
        try backend.edit_connections.?.submit(backend.context, try connection_editor.Request.capture(overview.init.gpa, name, .{ .remove = @splat(0) }));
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

test "Connections keeps a cleanup receipt for each of three saves that failed after all were queued" {
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/h", .directory = "/requests" }, fake_operations, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    const backend = overview.settingsBackend();
    for ([_][]const u8{ "edge", "core", "spare" }) |name| try backend.edit_connections.?.submit(backend.context, try connection_editor.Request.capture(overview.init.gpa, ConnectionName.parse(name).?, .{ .remove = @splat(0) }));
    for ([_][]const u8{ "/store/first key", "/store/second key", "/store/third key" }) |key_file| {
        overview.job.deinit(overview.init.gpa);
        overview.job = overview.commands.next(false).?;
        overview.answer = .{ .connection_edit = .{ .saved = null, .result = .{ .answered = .{ .failed = .{
            .cause = error.InputOutput,
            .cleanup = .{ .cause = error.AccessDenied, .key_file = try .from(key_file) },
        } } } } };
        try std.testing.expectEqual(null, try overview.deliver({}));
    }
    var bytes: [1024]u8 = undefined;
    var receipt = std.Io.Writer.fixed(&bytes);
    try overview.writeConnectionFailures(&receipt);
    try std.testing.expectEqualStrings(
        "Connection not saved (InputOutput); private key cleanup unconfirmed (AccessDenied). Remove the unreferenced staged key with: rm -f -- $'/store/first key'\n" ++
            "Connection not saved (InputOutput); private key cleanup unconfirmed (AccessDenied). Remove the unreferenced staged key with: rm -f -- $'/store/second key'\n" ++
            "Connection not saved (InputOutput); private key cleanup unconfirmed (AccessDenied). Remove the unreferenced staged key with: rm -f -- $'/store/third key'\n",
        receipt.buffered(),
    );
}

test "Settings' restart of the Host runs off the event loop, shows running until it answers, and reports a failure on departure" {
    const Fake = struct {
        var runs: usize = 0;
        fn restarted(_: *Self, _: client.Requests) anyerror!Restarted {
            runs += 1;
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
    const queued = overview.commands.queued().len;
    backend.restart_host.?(backend.context);
    try std.testing.expectEqual(queued, overview.commands.queued().len);
    Fake.runs = 0;
    try overview.dispatch(.all);
    while (overview.job != .restart or overview.worker.thread == null) {
        try std.testing.expect(overview.worker.thread != null);
        try rig.answered();
        _ = try rig.next(try overview.complete());
        try overview.dispatch(.all);
    }
    backend.restart_host.?(backend.context);
    backend.restart_host.?(backend.context);
    try std.testing.expect(overview.commands.holds(.restart));
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expectEqual(@as(usize, 2), Fake.runs);
    const shown = backend.restart_of.?(backend.context);
    try std.testing.expect(shown.view == .done);
    try std.testing.expectEqualStrings("restarted", shown.words);
    _ = try overview.event(.leave);
    overview.job = .restart;
    overview.answer = .none;
    try std.testing.expectError(error.HostRefused, overview.deliver(error.HostRefused));
    try std.testing.expect(backend.restart_of.?(backend.context).view == .done);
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

const SidebarChat = struct {
    const child: vxfw.Text = .{ .text = "Chat transcript" };
    fn open(overview: *Self, ctx: *vxfw.EventContext) !void {
        _ = try overview.event(.{ .conversation = overview.opened });
        try overview.root.openSession(ctx, .{ .widget = child.widget(), .readiness = .immediate });
        const target = overview.root.switching.?.handoff.view().visit.?;
        overview.root.visit(.{ .bound = overview.visits.bind(target, &overview.opened).? });
    }
};

test "multi-select wide sidebar takes Space and footer clicks while a chat is open" {
    const rig = try openListed();
    defer rig.close();
    const overview = rig.overview;
    overview.ops.open = SidebarChat.open;
    var before = try rig.shown(140, 30);
    defer before.deinit();
    _ = try rig.press("\r");
    var chat = try rig.shown(140, 30);
    defer chat.deinit();
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    _ = try overview.root.focusList(&ctx);
    _ = try rig.press(" ");
    try std.testing.expect(overview.state.hasMarks());
    var shown = try rig.shown(140, 30);
    defer shown.deinit();
    errdefer std.debug.print("{s}\n", .{shown.text() catch ""});
    const row = 28;
    const col: u16 = for (0..46) |x| {
        if (std.mem.eql(u8, shown.screen.readCell(@intCast(x), row).?.char.grapheme, "P")) break @intCast(x);
    } else return error.MissingPin;
    _ = try rig.click(col, row, 140, 30);
    _ = try rig.settle();
    try std.testing.expectEqual(@as(usize, 1), Seen.now.pins);
    try std.testing.expect(!overview.state.hasMarks());
}

fn sidebarControls() !void {
    const rig = try openListed();
    defer rig.close();
    rig.overview.ops.open = SidebarChat.open;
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
            return numberedScratch(dir, init.io, files);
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
                const spans = overview.app_sessions.shown_at;
                try std.testing.expectEqual(if (listed) listed_references.len + 1 else 1, spans.len);
                try std.testing.expect(spans[0].target == null);
                if (listed) {
                    try std.testing.expect(std.mem.indexOf(u8, try shown.text(), "Fix the flaky test") != null);
                    for (spans, 0..) |span, index| {
                        if (index > 0) try std.testing.expect(span.target.? == .open);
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
            const box_rows: u16 = if (draft.len == 0) 3 else 5;
            const box_left: u16 = switch (width) {
                46 => 1,
                99 => 8,
                100 => 43,
                140 => 49,
                else => unreachable,
            };
            if (!panel) try std.testing.expectEqualStrings(if (unicode) "─" else "-", shown.screen.readCell(box_left + 1, last_row + 1 - box_rows).?.char.grapheme);
            try std.testing.expectEqualStrings(if (unicode) "╰" else "+", shown.screen.readCell(box_left, last_row).?.char.grapheme);
            if (width >= Root.split_at) {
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
        const box_left: u16 = if (width == 46) 1 else 49;
        if (mode != .info) try std.testing.expectEqualStrings(if (overview.caps.unicode) "─" else "-", shown.screen.readCell(box_left + 1, row).?.char.grapheme);
        if (mode == .notice) try std.testing.expect(std.mem.indexOf(u8, try shown.line(29), "Copied 3 lines") != null);
        if (mode == .unconfirmed) try std.testing.expect(std.mem.indexOf(u8, try shown.text(), "Decision not confirmed") != null);
        if (mode == .rejected) try std.testing.expect(std.mem.indexOf(u8, try shown.text(), "Rejected") != null);
        if (width >= Root.split_at) {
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
            const box_left: u16 = 49;
            try std.testing.expectEqualStrings(if (overview.caps.unicode) "─" else "-", shown.screen.readCell(box_left + 1, row).?.char.grapheme);
        }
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
        try std.testing.expect(std.mem.indexOf(u8, try shown.line(0), "Chats  Archived") != null);
    }
}
test "relaunch departure matrix retains the recovery notice through failed and cancelled rechecks" {
    const rig = try openListed();
    defer rig.close();
    const state = &rig.overview.state;
    const installed: upgrade_status.Version = .{ .schema = 191, .patch = 1 };
    try std.testing.expect(state.upgrade.start());
    state.upgrade.stand(.{ .ended = .{ .how = .{ .upgraded = .{ .version = installed, .restarted = true } }, .outcome = .compatible } });
    _ = state.relaunchHeld(.host);
    const backend = rig.overview.settingsBackend();
    for ([_]upgrade_status.Ended{ .{ .failed = .download }, .cancelled }) |ending| {
        try std.testing.expect(state.upgrade.start());
        state.upgrade.stand(.{ .ended = .{ .how = ending, .outcome = .unchanged } });
        const shown = backend.upgrade_facts(backend.context);
        try std.testing.expectEqualDeep(ending, shown.run.?.ended.how);
        try std.testing.expectEqual(upgrade_status.Held.host, shown.relaunch_held.?);
    }
}

test "a held relaunch keeps its whole reason in the list at every width, and an unconfirmed send holds the window" {
    const rig = try openListed();
    defer rig.close();
    const overview = rig.overview;
    try std.testing.expectEqual(null, overview.relaunchHold());
    for (std.enums.values(upgrade_status.Held)) |held| {
        _ = overview.state.relaunchHeld(held);
        for ([_]u16{ 24, 40, 80, 140 }) |width| {
            var shown = try rig.shown(width, 24);
            defer shown.deinit();
            var rows: [4][]const u8 = undefined;
            for (&rows, 19..) |*row, at| row.* = std.mem.trim(u8, cardInside(try shown.line(@intCast(at))), " ");
            const joined = try std.mem.join(shown.arena.allocator(), " ", &rows);
            try std.testing.expect(std.mem.indexOf(u8, joined, held.words()) != null);
        }
    }
    const key: [36]u8 = "01234567-89ab-4cde-8012-0123456789ab".*;
    _ = try view.step(&overview.state, .{ .unconfirmed = .{ .reference = overview.state.cursor.selected.session, .recovery = .{ .saved = .{ .original = .{ .kind = .message, .key = key }, .rejected = false } } } });
    try std.testing.expectEqual(upgrade_status.Held.request, overview.relaunchHold().?);
    for ([_]u16{ 24, 40 }) |width| {
        var shown = try rig.shown(width, 24);
        defer shown.deinit();
        var joined: std.ArrayList(u8) = .empty;
        for (19..23) |at| try joined.appendSlice(shown.arena.allocator(), std.mem.trim(u8, cardInside(try shown.line(@intCast(at))), " "));
        try std.testing.expect(std.mem.endsWith(u8, joined.items, &key));
    }
    overview.kept.leaves_host = true;
    try std.testing.expectEqual(upgrade_status.Held.host, overview.relaunchHold().?);
    overview.kept.leaves_host = false;
}

test "a held relaunch stays in the sidebar beside an open chat" {
    const fixture = try EmptySessionOwner.create();
    defer fixture.destroy();
    try std.testing.expect(try fixture.rig.press("\r") == null);
    const overview = fixture.rig.overview;
    for (std.enums.values(upgrade_status.Held)) |held| {
        _ = overview.state.relaunchHeld(held);
        overview.state.notice = null;
        var shown = try fixture.rig.shown(140, 24);
        defer shown.deinit();
        var words = std.mem.tokenizeAny(u8, held.words(), " ");
        while (words.next()) |word| try std.testing.expect(std.mem.indexOf(u8, try shown.text(), word) != null);
        try std.testing.expect(std.mem.indexOf(u8, try shown.text(), "Settings") != null);
        overview.app_session.?.frontend.?.showNotice(.attention(held.words()));
        var narrow = try fixture.rig.shown(40, 24);
        defer narrow.deinit();
        const instruction = switch (held) {
            .host => "Exit Rui to see why",
            .request => "Exit Rui to check your requests",
        };
        try std.testing.expect(std.mem.indexOf(u8, try narrow.text(), instruction) != null);
    }
}

test "relaunch departure matrix preserves every screen and all unsent drafts" {
    const gpa = std.testing.allocator;
    for (std.enums.values(session_upgrade.Outcome)) |outcome| {
        for ([_]bool{ false, true }) |conversation| {
            for (std.enums.values(enum { clean, reported, host_left })) |ending_kind| {
                const host_left = ending_kind == .host_left and outcome == .compatible;
                const guidance = ending_kind == .reported or host_left;
                const relaunches = session_upgrade.relaunch(outcome, if (host_left) .host else null);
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
                        .failure = if (ending_kind == .reported) error.ConnectionRefused else null,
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
                                .compatible => if (host_left) .{ .unsupported = .of(.application_owned) } else .{ .ready = .{ .instance = @splat(1), .pid = 42, .settings_matched = true } },
                                .incompatible => .{ .client_incompatible = 42 },
                            } } }}) },
                            .store = try a.dupe(u8, "/store"),
                        },
                    };
                    overview.state.upgrade.run = overview.upgrade_job.status();
                    try overview.keepUpgrade();
                    try std.testing.expectEqual(guidance, overview.kept.guidance);
                    var ending_buffer: [upgrade_status.max_line_bytes]u8 = undefined;
                    const ending = upgrade_status.relaunchLine(overview.state.upgrade.run.?, &ending_buffer, .unicode);
                    if (outcome == .incompatible) {
                        const report = overview.kept.receipt();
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
                    if (drafted and relaunches) {
                        var failing: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = 0 });
                        overview.init.gpa = failing.allocator();
                        overview.leaveForUpgrade(&ctx, outcome);
                        overview.init.gpa = gpa;
                        try std.testing.expect(!ctx.quit);
                        try std.testing.expect(std.mem.indexOf(u8, overview.state.noticeShown().?.text(), "OutOfMemory") != null);
                        if (overview.app_session) |held| try std.testing.expectEqualStrings("open α", held.frontend.?.input.snapshot().bytes);
                    }
                    overview.leaveForUpgrade(&ctx, outcome);
                    try std.testing.expectEqual(relaunches, ctx.quit);
                    try std.testing.expectEqual(if (host_left) upgrade_status.Held.host else null, overview.state.upgradeFacts().relaunch_held);
                    const request = try overview.finishApp({});
                    try std.testing.expectEqual(relaunches, request != null);
                    if (request) |value| {
                        defer value.deinit(gpa);
                        try std.testing.expectEqualStrings("/published/build/bin/rui", value.executable);
                        try std.testing.expectEqual(guidance, value.fallback == null);
                        if (value.fallback) |fallback| {
                            if (outcome == .incompatible) try std.testing.expect(std.mem.indexOf(u8, fallback.receipt, "This client cannot safely resume Host requests") != null);
                            try std.testing.expectEqual(conversation, fallback.open != null);
                        }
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
        old.overview.kept.build = try gpa.dupe(u8, "/build");
        var ctx = old.context();
        defer ctx.cmds.deinit(gpa);
        var failing: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = 0 });
        old.overview.init.gpa = failing.allocator();
        old.overview.leaveForUpgrade(&ctx, .compatible);
        old.overview.init.gpa = gpa;
        try std.testing.expect(!ctx.quit);
        try std.testing.expect(!old.overview.images.handed);
        old.overview.leaveForUpgrade(&ctx, .compatible);
        try std.testing.expect(ctx.quit);
        const request = (try old.overview.finishApp(error.WriteFailed)).?;
        try std.testing.expect(request.fallback == null);
        defer request.deinit(gpa);
        break :parsed try handoff.decode(gpa, request.handoff, "/store");
    };
    defer parsed.deinit();
    const new = try Rig.open(options, fake_operations, &cancellation);
    new.overview.options.restoration = &parsed.value;
    new.overview.openImageStore();
    try new.overview.restoreRelaunch();
    const store = new.overview.images.store.?;
    try std.testing.expectEqualStrings(parsed.value.image_store.?.owner, &store.owner);
    {
        const draft = new.overview.session_drafts.take(gpa, "aaaaaa").?;
        defer draft.deinit(gpa);
        try std.testing.expectEqual(image.digest(), draft.images.slice()[0].digest());
        try keepImage(new.overview, other, jpeg);
    }
    const kept = try store.read(gpa, io, other.digest());
    gpa.free(kept);
    try std.testing.expectError(error.FileNotFound, store.read(gpa, io, image.digest()));
    new.close();
    var drafts = try tmp.dir.openDir(io, draft_image_store.directory_name, .{ .iterate = true });
    defer drafts.close(io);
    var entries = drafts.iterate();
    try std.testing.expect(try entries.next(io) == null);
}

test "a sweep keeps a hidden draft image until editing the recalled message discards the draft" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const fixture = try EmptySessionOwner.create();
    defer fixture.destroy();
    const rig = fixture.rig;
    const overview = rig.overview;
    overview.openImageStore();
    _ = try fixture.resumeHistoricalEmpty();
    const store = overview.images.store.?;
    const input = &fixture.frontend().input;
    const png = @embedFile("codecs/fixtures/image-input/pixel.png");
    const root = overview.root.widget();
    var ctx = rig.context();
    defer ctx.cmds.deinit(gpa);
    var result: vxfw.clipboard.Result = .{
        .generation = Root.clipboardGeneration(root).?,
        .outcome = .{ .binary = .{ .mime = "image/png", .bytes = try std.heap.page_allocator.dupe(u8, png) } },
    };
    defer if (result.takeBinary()) |bytes| std.heap.page_allocator.free(bytes);
    try root.handleEvent(&ctx, .{ .clipboard_read = &result });
    const digest = input.images()[0].digest();
    var draft = try rig.shown(90, 28);
    draft.deinit();
    try std.testing.expect(store.has(io, digest));

    const file = try fixture.tmp.dir.createFile(io, "recalled", .{ .read = true });
    defer file.close(io);
    try file.writePositionalAll(io, "newest", 0);
    const found: SessionInput.Found = .{ .at = .{ .position = 9, .end = 9 }, .length = 6 };
    input.press(true);
    try input.fill(io, file, input.land(input.nextStep().?, found).show);
    var recalled = try rig.shown(90, 28);
    recalled.deinit();
    try std.testing.expect(store.has(io, digest));
    overview.sweepImages();
    const restored = try store.read(gpa, io, digest);
    defer gpa.free(restored);
    try std.testing.expectEqualSlices(u8, png, restored);

    _ = input.typed("x");
    overview.sweepImages();
    try std.testing.expect(!store.has(io, digest));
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
    const store = overview.images.store.?;
    const held: draft_image_store.Digest = @splat(1);
    const stray: draft_image_store.Digest = @splat(2);
    try store.put(io, held, "held");
    try store.put(io, stray, "stray");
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

test "App settings Model borrow rebinds on every Overview menu replacement" {
    const rig = try openOverview();
    defer rig.close();
    const overview = rig.overview;
    try std.testing.expect(try overview.menuRead(try model_picker.testMenu(&.{.{ .provider = provider_route.nameOf(.codex), .catalog_provider = "openai", .list = .{ .live = .{ .bytes = "future-chat\ngpt-5.5\n" } } }})) == null);
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    try overview.root.openSettings(&ctx);
    const page = &overview.root.settings_page;
    try page.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.enter } });
    try std.testing.expect(page.model_choice.state.active);
    try std.testing.expectEqual(@as(?*const model_picker.Menu, &overview.models_menu), page.model_choice.menu);
    try std.testing.expect(try overview.event(.{ .models = .unanswered }) == null);
    try std.testing.expect(page.model_choice.state.active);
    try std.testing.expect(try overview.menuRead(try model_picker.testMenu(&.{.{ .provider = provider_route.nameOf(.codex), .catalog_provider = "openai", .list = .{ .live = .{ .bytes = "gpt-5.5\n" } } }})) == null);
    try page.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.enter } });
    try std.testing.expect(!page.hasChoice());
    try std.testing.expectEqual(AppSettings.SaveState.pending, overview.defaultsSave());
    try std.testing.expect(overview.root.input.layer.settingsOpen());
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
        const action = tui_keys.overview.get(key);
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
        const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = home, .directory = "/requests", .default = .of(provider, "gpt-5.5") }, fake_operations, &cancellation);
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
        try std.testing.expect(try overview.menuRead(try model_picker.testMenu(&.{
            .{ .provider = provider_route.nameOf(.codex), .catalog_provider = "openai", .list = .{ .live = .{ .bytes = "gpt-5.5\ngpt-6-luna\nfuture-chat\n" } } },
            .{ .provider = provider_route.nameOf(.openai), .catalog_provider = "openai", .list = .{ .live = .{ .bytes = "gpt-5.5\ngpt-6-luna\nfuture-chat\n" } } },
        })) == null);
        try std.testing.expect(try rig.press("kept draft") == null);
        var ctx = rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        try overview.root.openSettings(&ctx);
        const page = &overview.root.settings_page;
        try page.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.enter } });
        try std.testing.expect(page.model_choice.state.active);
        try std.testing.expectEqual(@as(?*const model_picker.Menu, &overview.models_menu), page.model_choice.menu);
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
        try std.testing.expect(overview.app_session.?.frontend.?.draftCreation().?.route.connection.eql(@import("connection_name.zig").Name.parse(provider).?));
    };
}

test "chat info Archive receives its worker answer after the ordinary ledger entry retires" {
    const Archive = struct {
        const Outcome = enum { completed, pending, failed, unknown };
        var outcome: Outcome = .completed;
        var dir: std.Io.Dir = undefined;
        var files: u8 = 0;
        fn scratch(init: std.process.Init) !std.Io.File {
            files += 1;
            return numberedScratch(dir, init.io, files);
        }
        fn archive(_: *Self, _: client.Requests, _: client.SessionArchiveInput, reply: *Reply) !void {
            reply.* = switch (outcome) {
                .completed => .{ .outcome = .completed },
                .pending => .{ .outcome = .accepted, .handle = try .from("archive-handle") },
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
        const rig = try Rig.open(.{ .store = home, .workspace = "/work", .home = home, .directory = home, .default = .of("codex", "gpt-5.5") }, ops, &cancellation);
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

test "chat info Archive runs the archive through the real Overview lender and reads back its status" {
    const Files = struct {
        var dir: std.Io.Dir = undefined;
        var count: u8 = 0;
        fn scratch(init: std.process.Init) !std.Io.File {
            count += 1;
            return numberedScratch(dir, init.io, count);
        }
    };
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const home = path[0..try tmp.dir.realPath(std.testing.io, &path)];
        Files.dir = tmp.dir;
        Files.count = 0;
        var ops = fake_operations;
        ops.open = openSession;
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = home, .workspace = "/work", .home = home, .directory = home, .default = .of("codex", "gpt-5.5") }, ops, &cancellation);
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
        frontend.line.archive_state = .active;
        const backend = frontend.app_info.backend;
        try std.testing.expectEqual(view.IntentAdmission.admitted, try backend.archive(backend.context));
        try std.testing.expectEqual(@import("chat_info.zig").SaveState.pending, frontend.infoProps(0).save);
        try std.testing.expect(try rig.settle() == null);
        try std.testing.expectEqual(@as(usize, 1), Seen.now.archives);
        try std.testing.expectEqualStrings("k7m2qx", &Seen.now.archive_session);
        try std.testing.expectEqual(@import("chat_info.zig").SaveState.saved, frontend.infoProps(0).save);
    }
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
test "App settings Connections Add uses the shared chooser and returns to Connections" {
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
            try page.widget().handleEvent(&ctx, .{ .mouse = .{ .col = 3, .row = @intCast(page.panel.fieldRow(@backingInt(AppSettings.Row.connections)).?), .button = .left, .type = .press, .mods = .{} } });
        } else {
            page.select(.connections);
            try app_events.send(&ctx, "\r", overview.root.widget(), page.widget());
        }
        try std.testing.expectEqual(AppSettings.Page.connections, page.shownPage());
        _ = try page.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 24 }, .cell_size = .{} });
        try app_events.send(&ctx, "\t", overview.root.widget(), page.widget());
        try app_events.send(&ctx, "\r", overview.root.widget(), page.widget());
        try std.testing.expectEqual(!busy, overview.root.input.layer.signInOpen());
        try std.testing.expect(overview.root.input.layer.settingsOpen());
        try std.testing.expect(!page.hasChoice());
        if (busy) {
            try std.testing.expectEqualStrings("Settings busy. Try again.", page.connection_notice.?);
            for (ctx.cmds.items) |command| try std.testing.expect(command != .request_focus);
            continue;
        }
        try std.testing.expect(overview.root.sign_in.?.eql(overview.sign_in.widget()));
        try std.testing.expect(ctx.cmds.items[ctx.cmds.items.len - 1].request_focus.eql(page.widget()));
        try std.testing.expect(!overview.signInIsFirstRun());
        try app_events.send(&ctx, "\x1b", overview.root.widget(), page.widget());
        try std.testing.expect(!overview.root.input.layer.signInOpen());
        try std.testing.expect(overview.root.input.layer.settingsOpen() and !ctx.quit);
        try std.testing.expect(ctx.cmds.items[ctx.cmds.items.len - 1].request_focus.eql(page.widget()));
    };
}

test "Sign-in completion keeps the Settings default and restores Connections focus" {
    for ([_]bool{ false, true }) |session_open| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const home = path[0..try tmp.dir.realPath(std.testing.io, &path)];
        _ = try preferences.update(home, .{ .reasoning_effort = .{ .set = .low } }, &.initFill(.configured));
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = home, .directory = "/requests", .default = .of("codex", "gpt-6-luna") }, fake_operations, &cancellation);
        defer rig.close();
        const overview = rig.overview;
        const session: vxfw.Text = .{ .text = "Retained Session" };
        if (session_open) overview.root.session = session.widget();
        var ctx = rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        try overview.root.openSettings(&ctx);
        overview.root.settings_page.select(.connections);
        try app_events.send(&ctx, "\r", overview.root.widget(), overview.root.settings_page.widget());
        try overview.root.openSignIn(&ctx);
        ctx.cmds.clearRetainingCapacity();
        var activation: SignIn.Activation = .{ .binding = .{}, .store = .{} };
        try activation.binding.provider.set("openai");
        try activation.binding.model.set(@import("product_defaults.zig").recommended_model);
        try activation.store.set("/store");
        try signedIn(overview, &ctx, activation);
        try std.testing.expectEqualStrings("codex", overview.state.default.?.provider.slice());
        try std.testing.expectEqualStrings("gpt-6-luna", overview.state.default.?.model.slice());
        try std.testing.expectEqual(AppSettings.Page.connections, overview.root.settings_page.shownPage());
        const next_creation = try preferences.load(overview.options.home);
        try std.testing.expectEqual(@as(?model_capability.ReasoningEffort, .low), next_creation.reasoning_effort);
        try std.testing.expect(!overview.root.input.layer.signInOpen() and overview.root.input.layer.settingsOpen());
        try std.testing.expect(ctx.cmds.items[ctx.cmds.items.len - 1].request_focus.eql(overview.root.settings_page.widget()));
        if (session_open) try std.testing.expect(overview.root.session.?.eql(session.widget()));
    }
}

test "Sign-in admission waits for every pending default writer and Host upgrade" {
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "", .directory = "/requests", .default = .of("codex", "gpt-6-luna") }, fake_operations, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    const Busy = enum { defaults_pending, upgrade_checking };
    for (std.enums.values(Busy)) |busy| {
        switch (busy) {
            .defaults_pending => try overview.saveDefaults(.{ .notifications = true }),
            .upgrade_checking => overview.state.upgrade = .{ .run = .checking },
        }
        try std.testing.expectError(error.DefaultsUnavailable, overview.openSignIn(&ctx));
        try std.testing.expect(!overview.root.input.layer.signInOpen());
        try std.testing.expectEqual(@as(usize, 0), ctx.cmds.items.len);
        if (overview.commands.nextSave()) |held| held.deinit(std.testing.allocator);
        overview.state.upgrade = .{};
    }
    try overview.openSignIn(&ctx);
    try std.testing.expect(overview.root.input.layer.signInOpen());
}

test "Sign-in Esc at the choice leaves unless the first-run screen has no default, and only that screen holds the overview's tick" {
    const Origin = enum { first_run, settings };
    const Nav = struct {
        var dir: std.Io.Dir = undefined;
        var files: u8 = 0;
        fn scratch(init: std.process.Init) !std.Io.File {
            files += 1;
            return numberedScratch(dir, init.io, files);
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
    const Case = struct { Origin, bool, bool };
    for ([_]Case{ .{ .first_run, false, false }, .{ .first_run, true, false }, .{ .first_run, true, true }, .{ .settings, false, false } }) |case| {
        const from, const default, const retained = case;
        errdefer std.debug.print("sign-in escape: from={s} default={} retained={}\n", .{ @tagName(from), default, retained });
        Nav.files = 0;
        var cancellation: client.Cancellation = .{};
        const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests", .default = if (default) .of("codex", "gpt-6-luna") else null, .sign_in = from == .first_run }, fake_operations, &cancellation);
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
    }
}

test "overview ignores non-selection text and never takes bulk actions from paste at either width" {
    for ([_]u16{ 46, 140 }) |width| {
        const rig = try openListed();
        defer rig.close();
        var before = try rig.shown(width, 24);
        defer before.deinit();
        const selected = rig.overview.state.cursor.selected;
        const count = rig.overview.state.order.items.len;
        const jobs = rig.overview.commands.queued().len;
        for ([_][]const u8{
            "!\"#$%&'()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\]^_`abcdefghijklmnopqrstuvwxyz{|}~",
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
        _ = try rig.press(" ");
        try std.testing.expect(rig.overview.state.marked(selected.session));
        _ = try rig.press("\x1b[200~ apxAPX\x1b[201~");
        try std.testing.expect(rig.overview.state.marked(selected.session));
        try std.testing.expectEqual(jobs, rig.overview.commands.queued().len);
        try std.testing.expectEqual(@as(usize, 0), Seen.now.pins + Seen.now.archives + Seen.now.stops);
        _ = try rig.press(" ");
        try std.testing.expect(!rig.overview.state.hasMarks());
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
            return numberedScratch(dir, init.io, files);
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
        const rig = try Rig.open(.{ .store = home, .workspace = "/work", .home = home, .directory = home, .default = .of("codex", "gpt-6-luna") }, ops, &cancellation);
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
    .f6 = &.{"\x1b[17~"},
    .escape = &.{ "\x1b", "\x1b[27u", "\x1b[27;3u", "\x1b[27;1;27~" },
    .ctrl_c = &.{ "\x03", "\x1b[99;5u", "\x1b[27;5;99~" },
    .ctrl_d = &.{ "\x04", "\x1b[100;5u", "\x1b[27;5;100~" },
    .ctrl_n = &.{ "\x0e", "\x1b[110;5u", "\x1b[27;5;110~" },
    .ctrl_r = &.{ "\x12", "\x1b[114;5u", "\x1b[27;5;114~" },
    .ctrl_s = &.{ "\x13", "\x1b[115;5u", "\x1b[27;5;115~", "\x1bs", "\x1b[115;3u", "\x1b[27;3;115~" },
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
        const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = home, .directory = "/requests", .default = .of("codex", "gpt-6-luna") }, fake_operations, &cancellation);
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
            return numberedScratch(dir, init.io, count);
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
        const rig = try Rig.open(.{ .store = home, .workspace = "/work", .home = home, .directory = home, .default = .of("codex", "gpt-5.5") }, ops, &cancellation);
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
        self.rig = try Rig.open(.{ .store = self.home(), .workspace = "/work", .home = self.home(), .directory = self.home(), .default = .of("codex", "gpt-6-luna"), .restoration = restoration }, ops, &self.cancellation);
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
        const page = FeedPolicy.request(.scan, .{ .opening = .ready, .now_ns = 0, .scan_due_ns = std.math.maxInt(i96), .at_end = true }).?;
        chat.job = .{
            .env = .{ .status_taken = session },
            .request = .{
                .read = .{ .activity = .{ .scan = .{ .page = page, .open_status = true } } },
            },
            .result = .{
                .page = page,
                .status = true,
                .work = .{ .read_version = .{ .instance = @splat(1), .generation = generation }, .work = row.work.core() },
                .line = .{ .read = .{ .revision = row.revision, .end = row.end }, .model = row.model, .provider = view.pn(.codex), .folder = row.workspace, .effort = effort },
                .hint = .absent,
                .cursor = .{ .position = row.end },
                .at_start = true,
                .at_end = true,
            },
        };
        chat.reading.opening.on(.{ .landed = .opening });
        chat.screen.feed.at_start = true;
        chat.screen.feed.at_end = true;
        try chat.reader.start(std.testing.io, &chat.job, answer);
        try self.joinRead();
        chat.app_info.refresh();
    }

    fn refresh(self: *EmptySessionOwner) !void {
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

    fn expectSelectedName(self: *EmptySessionOwner, reference: view.Reference, name: []const u8) !void {
        const overview = self.rig.overview;
        try self.expectVisible(&.{reference});
        try std.testing.expectEqual(reference, overview.state.conversing.?);
        try std.testing.expectEqual(view.lineOfReference(&overview.state, reference), view.Lines.named(&overview.state));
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
            const selected = overview.app_sessions.props.selected orelse return error.TestExpectedEqual;
            const line = (try view.Lines.at(shown.arena.allocator(), &overview.state, selected, columns, overview.caps, 0)).?;
            try std.testing.expectEqual(reference, line.target.?.open);
            var named = false;
            for (line.segments) |segment| {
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
            var request_buffer: [protocol.max_environment_bytes + 8192]u8 = undefined;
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
    current.job.request.read = .{ .permission = .{ .scan = .{ .page = (@import("feed_reads.zig").Policy(@import("feed_window.zig").Key).Cycle{}).page() } } };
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
    const Held = enum { safe, unsafe_draft, submitting };
    for ([_]u16{ 100, 140 }) |width| for ([_]bool{ false, true }) |pointer| for (std.enums.values(Held)) |held| {
        const fixture = try EmptySessionOwner.create();
        defer fixture.destroy();
        const first = try fixture.resumeHistoricalEmpty();
        const overview = fixture.rig.overview;
        const frontend = fixture.frontend();
        _ = frontend.input.append("Retained draft");
        if (held == .unsafe_draft) frontend.app_hooks.drafts = null;
        if (held == .submitting) {
            frontend.submission.core.intent = .{ .message = frontend.input.submitText("pending message") };
            frontend.submission.core.progress.state = .submitting;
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

test "historical empty Session saves a real model choice and remembers it for the next chat" {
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
    try std.testing.expectEqualStrings("gpt-5.5", EmptySessionOwner.canonical(&reference).model.slice());
}

test "relaunch failure reaches the visible chat without moving focus" {
    const fixture = try EmptySessionOwner.create();
    defer fixture.destroy();
    _ = try fixture.resumeHistoricalEmpty();
    const overview = fixture.rig.overview;
    const focus = overview.root.windowFocus();
    var ctx = fixture.rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    fixture.frontend().notice.update(.{ .show = .{ .say = .quiet("Copied"), .now_ms = overview.realMs() } });
    overview.relaunchFailed(&ctx, error.OutOfMemory);
    for ([_]u16{ 46, 140 }) |width| {
        var shown = try fixture.rig.shown(width, 30);
        defer shown.deinit();
        const text = try shown.text();
        errdefer std.debug.print("{s}\n", .{text});
        try std.testing.expect(std.mem.indexOf(u8, text, "Restart failed. Copy drafts") != null);
        try std.testing.expectEqualDeep(focus, overview.root.windowFocus());
    }
}

test "historical empty Session upgrade handoff preserves model draft and caret then hides on leave" {
    const fixture = try EmptySessionOwner.create();
    defer fixture.destroy();
    const reference = try fixture.resumeHistoricalEmpty();
    try fixture.chooseModel();
    try std.testing.expect(try fixture.rig.press("Unsent café\x1b[D\x1b[D") == null);
    const cursor = fixture.frontend().input.composition().cursor;
    fixture.rig.overview.kept.build = try std.testing.allocator.dupe(u8, "/published/build");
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

test "Overview terminal blur commits the open chat's paste before the end marker" {
    const fixture = try EmptySessionOwner.create();
    defer fixture.destroy();
    _ = try fixture.resumeHistoricalEmpty();
    const root = fixture.rig.overview.root.widget();
    const chat = fixture.frontend();
    var ctx = fixture.rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);

    try app_events.send(&ctx, "abc\x1b[D\x1b[D\x1b[200~e\u{301}", root, chat.widget());
    try std.testing.expectEqualStrings("abc", chat.input.composition().bytes);
    try app_events.send(&ctx, "\x1b[O", root, chat.widget());
    try std.testing.expectEqualStrings("ae\u{301}bc", chat.input.composition().bytes);
    try std.testing.expect(fixture.rig.overview.root.input.inPaste());
    try app_events.send(&ctx, "\x1b[I\x1b[201~\x1f!", root, chat.widget());
    try std.testing.expectEqualStrings("a!bc", chat.input.composition().bytes);
}

test "upgrade handoff settles a pending paste into a new or existing draft" {
    for ([_]bool{ false, true }) |existing| {
        const fixture = try EmptySessionOwner.create();
        defer fixture.destroy();
        if (existing) {
            _ = try fixture.resumeHistoricalEmpty();
            try std.testing.expect(try fixture.rig.press("ab\x1b[D") == null);
        } else try std.testing.expect(try fixture.rig.press("\r") == null);
        const overview = fixture.rig.overview;
        var ctx = fixture.rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        const root = overview.root.widget();
        try root.captureEvent(&ctx, .paste_start);
        try std.testing.expect(ctx.batch_paste);
        ctx.consume_event = false;
        try root.captureEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.multicodepoint, .text = "é\r\nx" } });
        try std.testing.expectEqualStrings(if (existing) "ab" else "", fixture.frontend().input.composition().bytes);
        overview.kept.build = try std.testing.allocator.dupe(u8, "/published/build");
        const request = try overview.makeRelaunch(overview.app_session);
        defer request.deinit(std.testing.allocator);
        var parsed = try handoff.decode(std.testing.allocator, request.handoff, fixture.home());
        defer parsed.deinit();
        const saved = if (existing) parsed.value.drafts[0].snapshot else parsed.value.prospect.?.snapshot;
        try std.testing.expectEqualStrings(if (existing) "aé\nxb" else "é\nx", saved.bytes);
        try std.testing.expectEqual(@as(usize, if (existing) 5 else 4), saved.cursor);
        try std.testing.expect(!fixture.frontend().input.isPasting());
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
    overview.kept.build = try std.testing.allocator.dupe(u8, "/published/build");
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

    overview.root.input.paste = .idle;
    for ([_]vxfw.Event{ enter, exit }) |input| {
        try appKey(overview, &ctx, input, .{ .under = .main, .pasted = true });
        try std.testing.expect(!ctx.quit);
        try std.testing.expectEqual(@as(usize, 0), overview.commands.queued().len);
        try std.testing.expectEqualStrings(text, overview.state.notice.?.bytes[0..overview.state.notice.?.len]);
    }

    overview.root.input.layer = .settings;
    overview.root.input.paste = .forwarding;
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
        fn read(_: client.ReadContext, _: std.mem.Allocator, _: []const u8, _: @import("skill_suggestions.zig").Scope, _: []const u8) !@import("skill_suggestions.zig").Page {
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

test "App list selection consumes the core projection through arrival, reads and departure" {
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

    _ = try fixture.resumeHistoricalEmpty();
    try std.testing.expect(view.Lines.named(&overview.state) != null);
    try Check.draw(rig);
    try fixture.readCurrent();
    try Check.draw(rig);
    try fixture.refresh();
    try Check.draw(rig);
    try fixture.leave();
    try Check.draw(rig);
}

fn sui4Pointer() !void {
    for ([_]u16{ 46, 140 }) |width| {
        const rig = try openListed();
        defer rig.close();
        _ = try view.step(&rig.overview.state, .{ .launch_size = .{ .size = .{ .width = 46, .height = 30 }, .wide = false } });
        var shown = try rig.shown(width, 30);
        defer shown.deinit();
        const row = 29;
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

test "App overview list arrows open nothing on a wide screen; Enter opens the highlighted chat" {
    const Read = struct {
        const chat: vxfw.Text = .{ .text = "Selected chat feed" };
        fn open(overview: *Self, ctx: *vxfw.EventContext) !void {
            Seen.now.conversations += 1;
            Seen.now.conversed = overview.opened;
            try overview.root.openSession(ctx, .{ .widget = chat.widget(), .readiness = .immediate });
        }
    };
    {
        const width: u16 = 140;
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
        var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = shown.arena.allocator(), .cmds = .empty };
        try overview.root.widget().handleEvent(&events, .tick);
        try overview.root.widget().handleEvent(&events, .tick);
        try std.testing.expectEqual(@as(usize, 0), Seen.now.conversations);
        try std.testing.expect(overview.root.session == null);
        try std.testing.expect(try rig.press("\r") == null);
        try std.testing.expectEqual(@as(usize, 1), Seen.now.conversations);
        try std.testing.expectEqualStrings(&last, &Seen.now.conversed);
    }
}

test "Overview Settings live memory frame uses quiet role in day and night" {
    const rig = try openListed();
    defer rig.close();
    for ([_]Caps{ .{}, .{ .background = .{ 255, 255, 255 } } }) |caps| {
        rig.overview.caps = caps;
        var before = try rig.shown(80, 24);
        defer before.deinit();
        const live: view.Memory = .{ .rui = 38 * view.mib, .tools = 120 * view.mib };
        const label = try @import("memory_text.zig").sidebar(before.arena.allocator(), live, Root.list_width - 15);
        if (rig.overview.state.memory == null) try std.testing.expect(std.mem.indexOf(u8, try before.text(), label) == null);
        _ = try rig.overview.event(.{ .memory = live });
        var shown = try rig.shown(80, 24);
        defer shown.deinit();
        const row: u16 = for (0..24) |y| {
            if (std.mem.startsWith(u8, try shown.line(@intCast(y)), "╰──── Settings ")) break @intCast(y);
        } else return error.TestExpectedSettingsRow;
        const text = try shown.line(row);
        const memory = try std.unicode.utf8CountCodepoints(text[0 .. std.mem.indexOf(u8, text, label) orelse return error.TestExpectedMemory]);
        const expected = @import("widget_style.zig").of(caps, .{ .colour = .quiet });
        for (memory..memory + label.len) |column| try std.testing.expectEqual(expected, shown.screen.readCell(@intCast(column), row).?.style);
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

test "list switch keeps the range and cursor until a chat is published" {
    const Outcome = enum { escape, unavailable, missing, keyboard, replace, redrawn, publish };
    for ([_]u16{ 80, 140 }) |width| for (std.enums.values(Outcome)) |outcome| {
        errdefer std.debug.print("width {d}, outcome {s}\n", .{ width, @tagName(outcome) });
        const cancel = outcome != .publish and outcome != .redrawn;
        const marked = outcome != .keyboard;
        const rig = try openListed();
        defer rig.close();
        const overview = rig.overview;
        overview.ops.open = openSession;
        const source = shownRow(rig, 0);
        const target = shownRow(rig, 1);
        const last = shownRow(rig, 2);
        try std.testing.expect(try rig.next(.{ .open = .{ .reference = source } }) == null);
        const chat = overview.app_session.?.frontend.?;
        chat.reading.opening.on(.{ .landed = .opening });
        chat.pace.update(.hold);
        var shown = try rig.shown(width, 30);
        defer shown.deinit();
        var ctx = rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        const root = overview.root.widget();
        try app_events.send(&ctx, "\x1b[17~", root, chat.widget());
        var listing = try rig.shown(width, 30);
        defer listing.deinit();
        const Missing = struct {
            var missing: view.Reference = undefined;
            fn confirm(_: std.process.Init, _: client.ReadContext, _: []const u8, ref: []const u8) !void {
                if (std.mem.eql(u8, ref, &missing)) return error.SessionNotFound;
            }
        };
        if (outcome == .missing) {
            Missing.missing = target;
            overview.hooks.confirm = Missing.confirm;
        }
        if (marked) {
            try app_events.mouse(&ctx, listing.surface, try listing.rowPress(&overview.app_sessions, source, .{ .ctrl = true }));
            var anchored = try rig.shown(width, 30);
            defer anchored.deinit();
            try app_events.mouse(&ctx, anchored.surface, try anchored.rowPress(&overview.app_sessions, last, .{ .shift = true }));
            var marked_list = try rig.shown(width, 30);
            defer marked_list.deinit();
            var open = try marked_list.rowPress(&overview.app_sessions, target, .{});
            try app_events.mouse(&ctx, marked_list.surface, open);
            open.type = .release;
            try app_events.mouse(&ctx, marked_list.surface, open);
        } else try app_events.send(&ctx, "\x1b[B\x1b[C", root, root);
        if (width == 140) {
            var checking = try rig.shown(width, 30);
            defer checking.deinit();
            try std.testing.expect(std.mem.indexOf(u8, try checking.text(), @import("session_notice.zig").opening_not_ready.words) == null);
        }
        if (outcome == .replace) try overview.appNext(&ctx, .{ .open = .{ .reference = last } });
        try rig.finishOpen(&ctx);
        if (outcome == .unavailable) overview.app_session.?.frontend.?.reading.opening.on(.failed);
        var pending = try rig.shown(width, 30);
        defer pending.deinit();
        const state = &overview.state;
        const cursor = if (marked) last else target;
        try std.testing.expectEqual(marked, state.marked(source) and state.marked(target) and state.marked(last));
        try std.testing.expectEqual(cursor, state.selection().session);
        try std.testing.expectEqual(view.Lines.highlighted(state, true).?, overview.app_sessions.props.selected.?);
        try std.testing.expectEqual(marked, std.mem.indexOf(u8, try pending.text(), "A Archive") != null);
        if (outcome == .escape and width == 140) {
            try app_events.mouse(&ctx, pending.surface, try pending.rowPress(&overview.app_sessions, target, .{ .shift = true }));
            try std.testing.expect(state.marked(source) and state.marked(target) and !state.marked(last));
            var shorter = try rig.shown(width, 30);
            defer shorter.deinit();
            try app_events.mouse(&ctx, shorter.surface, try shorter.rowPress(&overview.app_sessions, last, .{ .shift = true }));
            try std.testing.expect(state.marked(source) and state.marked(target) and state.marked(last));
        }
        if (cancel and outcome != .missing) {
            try app_events.send(&ctx, "\x1b", root, root);
            try rig.finishOpen(&ctx);
        }
        const opened = overview.app_session.?.frontend.?;
        try std.testing.expectEqualStrings(if (cancel) &source else &target, opened.session);
        opened.reading.opening.on(.{ .landed = .opening });
        opened.pace.update(.hold);
        if (outcome == .redrawn) {
            var first = try rig.shown(width, 30);
            first.deinit();
            try std.testing.expect(overview.root.switching == null);
        }
        var ready = try rig.shown(width, 30);
        defer ready.deinit();
        try std.testing.expect(overview.root.switching == null);
        try std.testing.expectEqual(cancel, overview.root.input.listFocused());
        try std.testing.expectEqual(cancel and marked, state.hasMarks());
        try std.testing.expectEqual(cancel and marked, std.mem.indexOf(u8, try ready.text(), "A Archive") != null);
        try std.testing.expectEqual(if (cancel) cursor else target, state.selection().session);
        if (!cancel and width == 140) {
            try app_events.mouse(&ctx, ready.surface, try ready.rowPress(&overview.app_sessions, last, .{ .shift = true }));
            try std.testing.expect(overview.root.input.listFocused());
            try std.testing.expectEqual(last, state.selection().session);
            try expectMarkedArchive(state, .{ source, target, last }, .{ false, true, true });
        }
        if (cancel and marked) {
            try app_events.mouse(&ctx, ready.surface, try ready.rowPress(&overview.app_sessions, target, .{ .shift = true }));
            try std.testing.expect(state.marked(source) and state.marked(target) and !state.marked(last));
            try overview.appNext(&ctx, .{ .open = .{ .reference = source } });
            try std.testing.expect(!state.hasMarks() and overview.root.input.draftFocused());
        }
    };
}

test "keyboard pane cancellation keeps the compact overview over the original draft" {
    const rig = try openListed();
    defer rig.close();
    const overview = rig.overview;
    overview.ops.open = openSession;
    const source = shownRow(rig, 0);
    const target = shownRow(rig, 1);
    try std.testing.expect(try rig.next(.{ .open = .{ .reference = source } }) == null);
    const chat = overview.app_session.?.frontend.?;
    chat.reading.opening.on(.{ .landed = .opening });
    chat.pace.update(.hold);
    var shown = try rig.shown(80, 30);
    defer shown.deinit();
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    const root = overview.root.widget();
    try app_events.send(&ctx, "abc\x1b[D\x1b[17~", root, chat.widget());
    var listing = try rig.shown(80, 30);
    defer listing.deinit();
    try app_events.send(&ctx, "\x1b[B\x1b[C", root, root);
    try rig.finishOpen(&ctx);
    try std.testing.expectEqualStrings(&target, overview.app_session.?.frontend.?.session);
    var pending = try rig.shown(80, 30);
    defer pending.deinit();
    try std.testing.expect(overview.root.holdingList());
    try app_events.send(&ctx, "\x1b[17~x\x1b", root, root);
    try rig.finishOpen(&ctx);
    const restored = overview.app_session.?.frontend.?;
    try std.testing.expectEqualStrings(&source, restored.session);
    restored.reading.opening.on(.{ .landed = .opening });
    restored.pace.update(.hold);
    var ready = try rig.shown(80, 30);
    defer ready.deinit();
    try std.testing.expect(overview.root.switching == null and overview.root.input.listFocused());
    try app_events.send(&ctx, "\x1b[17~", root, root);
    try std.testing.expect(overview.root.input.draftFocused());
    try std.testing.expectEqualStrings("abc", restored.input.composition().bytes);
    try std.testing.expectEqual(2, restored.input.composition().cursor);
}

test "keyboard pane travel selects the resident chat, opens the highlighted neighbor and restores each caret" {
    for ([_]u16{ 80, 140 }) |width| {
        const rig = try openListed();
        defer rig.close();
        const overview = rig.overview;
        overview.ops.open = openSession;
        const first = shownRow(rig, 0);
        const second = shownRow(rig, 1);
        try std.testing.expect(try rig.next(.{ .open = .{ .reference = first } }) == null);
        var ctx = rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        for ([_]struct { text: []const u8, enter: []const u8, move: []const u8, from: view.Reference, to: view.Reference, saved: []const u8, cursor: usize }{
            .{ .text = "abc\x1b[H", .enter = "\x1b[D", .move = "", .from = first, .to = first, .saved = "abc", .cursor = 0 },
            .{ .text = "\x1b[C", .enter = "\x1b[17~", .move = "\x1b[B", .from = first, .to = second, .saved = "", .cursor = 0 },
            .{ .text = "xyz\x1b[H", .enter = "\x1b[D", .move = "\x1b[A", .from = second, .to = first, .saved = "abc", .cursor = 1 },
            .{ .text = "", .enter = "\x1b[17~", .move = "\x1b[B", .from = first, .to = second, .saved = "xyz", .cursor = 0 },
        }) |case| {
            const chat = overview.app_session.?.frontend.?;
            chat.reading.opening.on(.{ .landed = .opening });
            chat.pace.update(.hold);
            var shown = try rig.shown(width, 30);
            defer shown.deinit();
            try app_events.send(&ctx, case.text, overview.root.widget(), chat.widget());
            try app_events.send(&ctx, case.enter, overview.root.widget(), chat.widget());
            try std.testing.expect(overview.root.input.listFocused());
            try std.testing.expectEqual(case.from, overview.state.cursor.selected.session);
            var listing = try rig.shown(width, 30);
            defer listing.deinit();
            try app_events.send(&ctx, case.move, overview.root.widget(), overview.root.widget());
            try std.testing.expectEqual(case.to, overview.state.cursor.selected.session);
            try std.testing.expectEqualStrings(&case.from, overview.app_session.?.frontend.?.session);
            try app_events.send(&ctx, "\x1b[C", overview.root.widget(), overview.root.widget());
            try rig.finishOpen(&ctx);
            const target = overview.app_session.?.frontend.?;
            try std.testing.expectEqualStrings(&case.to, target.session);
            try std.testing.expectEqualStrings(case.saved, target.input.composition().bytes);
            try std.testing.expectEqual(case.cursor, target.input.composition().cursor);
            try std.testing.expect(overview.root.input.draftFocused());
        }
    }
}

test "narrow Option switch then Left opens the list at the start of an empty or saved draft, while Esc goes back" {
    const Action = enum { escape, empty, draft };
    for ([_]struct { key: []const u8, from: usize, to: usize }{
        .{ .key = "\x1b[1;3B", .from = 0, .to = 1 },
        .{ .key = "\x1b[1;3A", .from = 1, .to = 0 },
    }) |move| for (std.enums.values(Action)) |action| {
        errdefer std.debug.print("row {d} to {d}, {s}\n", .{ move.from, move.to, @tagName(action) });
        const rig = try openListed();
        defer rig.close();
        const overview = rig.overview;
        overview.ops.open = openSession;
        const source = shownRow(rig, move.from);
        const target = shownRow(rig, move.to);
        try std.testing.expect(try rig.next(.{ .open = .{ .reference = source } }) == null);
        var ctx = rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        for ([_]view.Reference{ source, target }, 0..) |reference, step| {
            const chat = overview.app_session.?.frontend.?;
            chat.reading.opening.on(.{ .landed = .opening });
            chat.pace.update(.hold);
            var shown = try rig.shown(46, 30);
            defer shown.deinit();
            try std.testing.expect(overview.root.switching == null);
            try std.testing.expectEqualStrings(&reference, chat.session);
            try std.testing.expectEqualStrings("", chat.input.composition().bytes);
            if (step == 1 and action == .draft) {
                try app_events.send(&ctx, "x\x1b[D", overview.root.widget(), chat.widget());
                try std.testing.expectEqualStrings("x", chat.input.composition().bytes);
                try std.testing.expectEqual(0, chat.input.composition().cursor);
            }
            const keys: []const u8 = if (step == 0) move.key else if (action == .escape) "\x1b" else "\x1b[D";
            try app_events.send(&ctx, keys, overview.root.widget(), chat.widget());
            try rig.finishOpen(&ctx);
            try std.testing.expect(!ctx.quit);
        }
        if (action == .escape) {
            try std.testing.expectEqualStrings(&source, overview.app_session.?.frontend.?.session);
            continue;
        }
        try std.testing.expect(overview.root.listVisible());
        try std.testing.expect(overview.root.input.listFocused());
        try std.testing.expectEqual(target, overview.state.cursor.selected.session);
        try app_events.send(&ctx, "\x1b[C", overview.root.widget(), overview.root.widget());
        try std.testing.expect(overview.root.input.draftFocused());
        try std.testing.expectEqualStrings(&target, overview.app_session.?.frontend.?.session);
        if (action == .draft) {
            const restored = overview.app_session.?.frontend.?.input.composition();
            try std.testing.expectEqualStrings("x", restored.bytes);
            try std.testing.expectEqual(0, restored.cursor);
        }
    };
}

test "Option session navigation switches immediately and restores each sessions draft and input focus" {
    const Files = struct {
        var dir: std.Io.Dir = undefined;
        var count: u8 = 0;
        fn scratch(init: std.process.Init) !std.Io.File {
            count += 1;
            return numberedScratch(dir, init.io, count);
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
            try rig.finishOpen(&ctx);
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
    for (overview.app_sessions.shown.first..overview.app_sessions.shown.end) |at| {
        const row = &overview.state.rows.items[overview.state.order.items[at]];
        try std.testing.expect(!std.mem.eql(u8, &reference, &row.reference));
        try std.testing.expectEqual(view.Kind.working, std.meta.activeTag(row.state));
    }
    const deadline = overview.frames.due_at.?;
    try std.testing.expect(deadline >= before + 21_000 and deadline <= after + 21_000);
    try std.testing.expect(!overview.wantsFrameAt(deadline - 1));
    try std.testing.expect(overview.wantsFrameAt(deadline));
}

test "wide launch opens a focused prospective composer and Escape returns to overview" {
    const Scratch = struct {
        var dir: std.Io.Dir = undefined;
        var files: u8 = 0;
        fn scratch(init: std.process.Init) !std.Io.File {
            files += 1;
            return numberedScratch(dir, init.io, files);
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
    const rig = try Rig.open(.{ .store = home, .workspace = "/work", .home = home, .directory = home, .default = .of("codex", "gpt-6-luna") }, ops, &cancellation);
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
    try std.testing.expect(try rig.press("\x1b[D") == null);
    try std.testing.expect(overview.root.input.listFocused());
    try overview.root.focusChat(&ctx);
    try std.testing.expectEqual(true, try rig.press("\x1b") == null);
    try std.testing.expectEqual(true, overview.root.session == null);
    try std.testing.expect(overview.prospect == null and !overview.state.prospect_kept);
    try std.testing.expect(overview.root.listVisible());
    try overview.appNext(&ctx, try overview.event(.launch_poll));
    try std.testing.expectEqual(true, overview.root.session == null);
}

test "launch threshold follows split width" {
    var cancellation: client.Cancellation = .{};
    const rig = try Rig.open(.{ .store = "/store", .workspace = "/work", .home = "/home", .directory = "/requests" }, fake_operations, &cancellation);
    defer rig.close();
    _ = try view.step(&rig.overview.state, .{ .launch_start = .defaults });
    var shown = try rig.shown(Root.split_at, 30);
    defer shown.deinit();
    try std.testing.expectEqual(.waiting, rig.overview.state.launchPhase());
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
            return numberedScratch(dir, init.io, files);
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
    const rig = try Rig.open(.{ .store = home, .workspace = "/work", .home = home, .directory = home, .default = .of("codex", "gpt-6-luna") }, ops, &cancellation);
    defer rig.close();
    const overview = rig.overview;
    var animation_time_ms: u64 = 0;
    overview.frames.hold(&animation_time_ms);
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

fn pollIntoArchived(rig: *Rig) !void {
    const overview = rig.overview;
    try std.testing.expect(try overview.event(.{ .tick = test_now_s * 1000 + view.list_interval_ms }) == null);
    overview.walk.budget_ns = 0;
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
    try std.testing.expectEqualDeep(Script.old, overview.state.walk.token().?);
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
    try std.testing.expectEqualDeep(Script.archived, overview.answer.list.batch.rows.items[0].read_version);
    try std.testing.expect(try overview.complete() == null);
    try std.testing.expectEqualDeep(Script.through, overview.state.walk.token().?);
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

test "SUI-138 Archived membership respects observed Host order" {
    try archivedLaterWindowCase();
}

test "Search movement keeps the accepted confirmation running" {
    const rig = try openListed();
    defer rig.close();
    const overview = rig.overview;
    overview.ops.open = openSession;
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    defer HeldConfirmation.release.store(true, .release);
    try overview.openSearch(&ctx);
    try HeldConfirmation.begin(rig, &ctx, {});
    try std.testing.expect(try overview.searchKey(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.down } }, false));
    HeldConfirmation.release.store(true, .release);
    try rig.finishOpen(&ctx);
    try std.testing.expect(!HeldConfirmation.observed_cancel);
    try std.testing.expectEqualStrings("b4n8wd", overview.app_session.?.frontend.?.session);
}

test "Settings defers Search activation while New and Upgrade supersede it" {
    const Action = enum { settings, new, upgrade };
    for (std.enums.values(Action)) |action| for ([_]bool{ false, true }) |ready| {
        const rig = try openListed();
        defer rig.close();
        const overview = rig.overview;
        overview.state.default = view.Default.of("codex", "gpt-6-luna");
        var ctx = rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        try overview.openSearch(&ctx);
        _ = overview.searchStep(.{ .typed = .{ .text = "needle", .cursor = 6 } });
        const query_work = overview.takeSearchWork().?;
        const row: overview_search.Row = .{ .target = .{ .session = "aaaaaa".*, .position = 3, .ordinal = 1 }, .label = null, .snippet = try overview_search.Snippet.from("needle"), .archived = false };
        const page: overview_search.Page = .{ .rows = &.{row}, .next = null, .catching_up = false };
        var origin = try rig.shown(75, 28);
        defer origin.deinit();
        _ = overview.searchStep(.{ .key = .enter });
        if (ready) try std.testing.expect(overview.acceptSearchPage(query_work, page));
        switch (action) {
            .settings => try appClick(overview, &ctx, .settings),
            .new => try appClick(overview, &ctx, .new_session),
            .upgrade => try overview.startUpgrade(),
        }
        if (action == .settings) {
            var covered = try rig.shown(75, 28);
            defer covered.deinit();
            try std.testing.expect(overview.root.input.settingsOpen());
        }
        if (!ready) try std.testing.expect(overview.acceptSearchPage(query_work, page));
        try std.testing.expect(overview.takeSearchTarget() == null);
        if (action == .settings) {
            try overview.root.showMain(&ctx);
            try std.testing.expect(overview.takeSearchTarget() == null);
            var uncovered = try rig.shown(75, 28);
            defer uncovered.deinit();
            try std.testing.expectEqualDeep(row.destination(), overview.takeSearchTarget().?);
        }
        try std.testing.expect(overview.searchStep(.take_target).target == null);
    };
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
    const pending = overview.takeSearchWork().?;
    try std.testing.expectEqualStrings("needle", pending.request.start.slice());
    const first: overview_search.Row = .{ .target = .{ .session = "aaaaaa".*, .position = 3, .ordinal = 1 }, .label = null, .snippet = try overview_search.Snippet.from("needle"), .archived = false };
    const second: overview_search.Row = .{ .target = .{ .session = "bbbbbb".*, .position = 9, .ordinal = 0 }, .label = null, .snippet = try overview_search.Snippet.from("needle"), .archived = true };
    try std.testing.expect(overview.acceptSearchPage(pending, .{ .rows = &.{}, .next = try overview_search.Cursor.from("empty"), .catching_up = false }));
    try std.testing.expectEqualStrings("empty", overview.takeSearchWork().?.request.next.slice());
    try std.testing.expect(overview.acceptSearchPage(pending, .{ .rows = &.{ first, second }, .next = try overview_search.Cursor.from("more"), .catching_up = false }));
    try std.testing.expect(overview.takeSearchWork() == null);
    try std.testing.expect(try rig.press("\x1b[B") == null);
    try std.testing.expect(overview.takeSearchTarget() == null);
    try std.testing.expectEqualStrings("more", overview.takeSearchWork().?.request.next.slice());
    try std.testing.expect(try rig.press("\r") == null);
    try std.testing.expectEqualDeep(second.destination(), overview.takeSearchTarget().?);
    try std.testing.expect(try rig.press("\x1b") == null);
    try std.testing.expect(overview.search.presentation() == null);
    try std.testing.expect(overview.root.input.mainFocused());
    try std.testing.expect(overview.root.session != null);
    try std.testing.expect(try rig.press("\x13n") == null);
    const newer = overview.takeSearchWork().?;
    try std.testing.expect(newer.generation != pending.generation);
    try std.testing.expect(!overview.acceptSearchPage(pending, .{ .rows = &.{first}, .next = null, .catching_up = false }));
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

test "overview search keeps title hits compact and selects a message with its excerpt" {
    for ([_]u16{ 46, 140 }) |width| {
        const rig = try openListed();
        defer rig.close();
        const overview = rig.overview;
        overview.caps.depth = .direct;
        {
            var frame = try rig.shown(width, 24);
            defer frame.deinit();
        }
        try std.testing.expect(try rig.press("\x13schema") == null);
        const pending = overview.takeSearchWork().?;
        const name: overview_search.Row = .{ .target = .{ .session = "aaaaaa".*, .position = 7, .ordinal = 0 }, .label = try overview_search.Label.from("Schema cleanup"), .snippet = try overview_search.Snippet.from("Schema cleanup"), .highlights = .of(&.{.{ .offset = 0, .length = 6 }}), .kind = .label, .archived = false };
        const said: overview_search.Row = .{ .target = .{ .session = "bbbbbb".*, .position = 3, .ordinal = 0 }, .label = try overview_search.Label.from("Fix login"), .snippet = try overview_search.Snippet.from("check the schema"), .highlights = .of(&.{.{ .offset = 10, .length = 6 }}), .archived = false };
        try std.testing.expect(overview.acceptSearchPage(pending, .{ .rows = &.{ name, said }, .next = null, .catching_up = false }));
        var frame = try rig.shown(width, 24);
        defer frame.deinit();
        var row: u16 = 0;
        while (row < frame.screen.height and std.mem.indexOf(u8, try frame.line(row), "Schema cleanup") == null) row += 1;
        try std.testing.expect(row + 2 < frame.screen.height);
        try std.testing.expect(std.mem.indexOf(u8, try frame.line(row + 1), "Fix login") != null);
        const excerpt = try frame.line(row + 2);
        try std.testing.expect(std.mem.indexOf(u8, excerpt, "check the schema") != null);
        try std.testing.expect(std.mem.indexOf(u8, excerpt, "User ·") == null);
        const line = try frame.line(row);
        const col: u16 = @intCast(try std.unicode.utf8CountCodepoints(line[0..std.mem.indexOf(u8, line, "Schema").?]));
        try std.testing.expect(frame.screen.readCell(col, row).?.style.bold);
        try std.testing.expect(!frame.screen.readCell(col + @as(u16, "Schema ".len), row).?.style.bold);
        const tint = frame.screen.readCell(col, row).?.style.bg;
        try std.testing.expect(!std.meta.eql(tint, frame.screen.readCell(col, row + 1).?.style.bg));
        try std.testing.expect(try rig.press("\x1b[B") == null);
        var selected = try rig.shown(width, 24);
        defer selected.deinit();
        try std.testing.expectEqualDeep(tint, selected.screen.readCell(col, row + 1).?.style.bg);
        try std.testing.expectEqualDeep(tint, selected.screen.readCell(col, row + 2).?.style.bg);
        try std.testing.expect(selected.screen.readCell(col + @as(u16, "check the ".len), row + 2).?.style.bold);
        try std.testing.expect(try rig.click(col, row + 2, width, 24) == null);
        try std.testing.expectEqualDeep(said.destination(), overview.takeSearchTarget().?);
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

test "search opens and closes from the list and chat, preserving the query on repeat and the draft on return" {
    const Leave = enum { button, escape };
    const shortcuts = [_]?[]const u8{ null, "\x13", "\x1bs", "\x1b[115;3u" };
    for ([_]u16{ 46, 140 }) |width| for ([_]bool{ false, true }) |chat_open| for ([_]Leave{ .button, .escape }) |leave| for (shortcuts) |shortcut| {
        errdefer std.debug.print("width={d} chat={} shortcut={x} leave={s}\n", .{ width, chat_open, shortcut orelse "button", @tagName(leave) });
        const fixture = try EmptySessionOwner.create();
        defer fixture.destroy();
        const rig = fixture.rig;
        _ = try fixture.resumeHistoricalEmpty();
        if (chat_open) {
            try std.testing.expect(try rig.press("unsnt\x1b[D\x1b[D") == null);
        } else try fixture.leave();
        var start = try rig.shown(width, 24);
        const hidden = chat_open and width < Root.split_at;
        const button = cellOf(&start, "⌕");
        start.deinit();
        try std.testing.expectEqual(hidden, button == null);
        if (shortcut) |bytes| {
            try std.testing.expect(try rig.press(bytes) == null);
        } else if (button) |at| {
            try std.testing.expect(try rig.click(at.col, at.row, width, 24) == null);
        } else continue;
        try std.testing.expect(rig.overview.search.presentation() != null);
        try std.testing.expect(rig.overview.root.input.listFocused());
        try std.testing.expect(try rig.press("ac\x1b[D") == null);
        if (shortcut) |bytes| try std.testing.expect(try rig.press(bytes) == null);
        try std.testing.expect(try rig.press("b") == null);
        try std.testing.expectEqualStrings("abc", rig.overview.search.presentation().?.query);
        var open = try rig.shownTo(width, 24, rig.last_focus.?);
        defer open.deinit();
        const close = cellOf(&open, "✕") orelse return error.NoCloseButton;
        try std.testing.expect(open.cursor() != null);
        if (button) |at| try std.testing.expectEqual(at, close);
        switch (leave) {
            .button => try std.testing.expect(try rig.click(close.col, close.row, width, 24) == null),
            .escape => try std.testing.expect(try rig.press("\x1b") == null),
        }
        try std.testing.expect(rig.overview.search.presentation() == null);
        try std.testing.expectEqual(!chat_open, rig.overview.root.input.listFocused());
        var closed = try rig.shown(width, 24);
        defer closed.deinit();
        try std.testing.expectEqual(hidden, cellOf(&closed, "⌕") == null);
        if (chat_open) {
            try std.testing.expect(try rig.press("e") == null);
            try std.testing.expectEqualStrings("unsent", fixture.frontend().input.composition().bytes);
        }
    };
}

test "overview search never acts on the hidden roster selection" {
    const rig = try openListed();
    defer rig.close();
    const overview = rig.overview;
    {
        var frame = try rig.shown(140, 30);
        defer frame.deinit();
    }
    try std.testing.expect(try rig.press("\x13needle") == null);
    const request = overview.takeSearchWork().?;
    const row: overview_search.Row = .{ .target = .{ .session = "aaaaaa".*, .position = 3, .ordinal = 0 }, .label = null, .snippet = try overview_search.Snippet.from("needle"), .archived = false };
    try std.testing.expect(overview.acceptSearchPage(request, .{ .rows = &.{row}, .next = null, .catching_up = false }));
    const before = overview.state.cursor.selected;
    const requests = overview.state.request_count;
    try std.testing.expect(try rig.press("\x18") == null);
    try std.testing.expect(try rig.settle() == null);
    try std.testing.expectEqual(@as(usize, 0), Seen.now.stops);
    try std.testing.expectEqual(requests, overview.state.request_count);
    try std.testing.expectEqualDeep(before, overview.state.cursor.selected);
    try std.testing.expectEqualStrings("needle", overview.search.presentation().?.query);
}

test "overview search leaves focus traversal and Ctrl-C to the app" {
    const rig = try openListed();
    defer rig.close();
    {
        var frame = try rig.shown(140, 30);
        defer frame.deinit();
    }
    try std.testing.expect(try rig.press("\x13needle") == null);
    {
        var frame = try rig.shown(140, 30);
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

test "search opens a chat name or exact Activity and preserves a prospective composer" {
    for ([_]u16{ 46, 140 }) |width| for ([_]bool{ true, false }) |name| {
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
        const row: overview_search.Row = .{ .target = target, .kind = if (name) .label else .call, .label = null, .snippet = try overview_search.Snippet.from("needle"), .archived = false };
        try std.testing.expect(overview.acceptSearchPage(pending, .{ .rows = &.{row}, .next = null, .catching_up = false }));
        try std.testing.expect(try rig.press("\r") == null);
        {
            var ctx = rig.context();
            defer ctx.cmds.deinit(std.testing.allocator);
            try overview.pumpSearch(&ctx);
            try rig.finishOpen(&ctx);
            try std.testing.expect(!ctx.quit);
        }
        const opened = fixture.frontend();
        try std.testing.expect(!opened.isDraft());
        try std.testing.expectEqualStrings(&reference, opened.session);
        if (name) {
            try std.testing.expect(opened.asks.reveal == .none);
        } else {
            try std.testing.expectEqualDeep(@as(?@import("feed_window.zig").Key, .{ .position = target.position, .ordinal = target.ordinal }), opened.asks.reveal.queued);
        }
        try std.testing.expect(try rig.press("blocked") == null);
        try std.testing.expectEqualStrings("", opened.input.composition().bytes);
        opened.reading.opening.on(.{ .landed = .opening });
        if (!name) {
            try std.testing.expect(opened.asks.update(.{ .reader_idle = .{ .covered = false } }) == .reveal);
            const accepted = opened.asks.update(.{ .reveal_settled = .{ .read = opened.asks.reveal.reading, .completed = opened.asks.asked(.feed) } }).show_reveal;
            _ = opened.asks.update(.{ .installed = accepted });
        }
        var ready = try rig.shown(width, 30);
        defer ready.deinit();
        try std.testing.expect(overview.root.switching == null);
        try std.testing.expect(try rig.press("hello") == null);
        try std.testing.expectEqualStrings("hello", opened.input.composition().bytes);
        try std.testing.expect(try rig.press("\x13") == null);
        try std.testing.expect(overview.root.input.listFocused());
        try std.testing.expectEqualStrings("needle", overview.search.presentation().?.query);
        try std.testing.expectEqual(@as(usize, 1), overview.search.presentation().?.rows.len);
        try std.testing.expectEqualStrings("unsent draft", overview.prospect.?.input.snapshot.bytes);
        try std.testing.expectEqual(@as(usize, 4), overview.prospect.?.input.snapshot.cursor);
        try std.testing.expect(try rig.press("\x1b") == null);
        try std.testing.expectEqualStrings("hello", opened.input.composition().bytes);
        try std.testing.expect(try rig.press("\x15") == null);
        try fixture.leave();
        try std.testing.expect(try rig.clickNewSession(width, 30) == null);
        try std.testing.expect(try rig.settle() == null);
        try std.testing.expect(fixture.frontend().isDraft());
        try std.testing.expectEqualStrings("unsent draft", fixture.frontend().input.composition().bytes);
        try std.testing.expectEqual(@as(usize, 4), fixture.frontend().input.composition().cursor);
        try std.testing.expect(overview.prospect == null and !overview.state.prospect_kept);
    };
}

test "searching for the current chat by name returns to its input without a reveal" {
    const fixture = try EmptySessionOwner.create();
    defer fixture.destroy();
    const reference = try fixture.resumeHistoricalEmpty();
    const rig = fixture.rig;
    const overview = rig.overview;
    var shown = try rig.shown(140, 30);
    defer shown.deinit();
    try std.testing.expect(try rig.press("\x13needle") == null);
    const row: overview_search.Row = .{ .target = .{ .session = reference, .position = 5, .ordinal = 0 }, .kind = .label, .label = try overview_search.Label.from("needle"), .snippet = try overview_search.Snippet.from("needle"), .archived = false };
    const pending = overview.takeSearchWork().?;
    try std.testing.expect(overview.acceptSearchPage(pending, .{ .rows = &.{row}, .next = null, .catching_up = false }));
    try std.testing.expect(try rig.press("\r") == null);
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    try overview.pumpSearch(&ctx);
    try std.testing.expect(fixture.frontend().asks.reveal == .none);
    try std.testing.expect(try rig.press("reply") == null);
    try std.testing.expectEqualStrings("reply", fixture.frontend().input.composition().bytes);
    try std.testing.expectEqualStrings("needle", overview.search.presentation().?.query);
}

test "navigation returns to the committed composer or chat on Escape and Search before and after attachment" {
    for ([_]bool{ false, true }) |attached| for ([_]bool{ false, true }) |draft| for ([_][]const u8{ "\x1b", "\x13" }) |gesture| {
        const fixture = try EmptySessionOwner.create();
        defer fixture.destroy();
        const rig = fixture.rig;
        const overview = rig.overview;
        const source = try fixture.resumeHistoricalEmpty();
        const target = if (draft) source else try EmptySessionOwner.seedHistoricalEmpty();
        if (draft) {
            try fixture.leave();
            try std.testing.expect(try rig.clickNewSession(140, 30) == null);
            try std.testing.expect(try rig.settle() == null);
        }
        _ = fixture.frontend().input.append("unsent draft");
        fixture.frontend().input.editor().setCursor(4);
        var shown = try rig.shown(140, 30);
        defer shown.deinit();
        var ctx = rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        try overview.appNext(&ctx, .{ .open = .{ .reference = target } });
        if (attached) try rig.finishOpen(&ctx);
        try std.testing.expect(overview.root.switching != null);
        try std.testing.expectEqual(attached, overview.app_session != null);
        try std.testing.expect(try rig.press(gesture) == null);
        try std.testing.expectEqual(gesture[0] == 0x13, overview.search.presentation() != null);
        try std.testing.expect(overview.app_session != null);
        const restored = fixture.frontend();
        try std.testing.expectEqual(draft, restored.isDraft());
        if (!draft) try std.testing.expectEqualStrings(&source, restored.session);
        try std.testing.expectEqualStrings("unsent draft", restored.input.composition().bytes);
        try std.testing.expectEqual(@as(usize, 4), restored.input.composition().cursor);
    };
}

test "navigation protects the pending origin behind Settings and during bracketed paste" {
    const Origin = enum { list, chat, prospect };
    const Phase = enum { confirm, activity, reveal };
    for (std.enums.values(Origin)) |origin| for (std.enums.values(Phase)) |phase| {
        const fixture = try EmptySessionOwner.create();
        defer fixture.destroy();
        const rig = fixture.rig;
        const overview = rig.overview;
        const root = &overview.root;
        const source = try fixture.resumeHistoricalEmpty();
        const target = if (origin == .chat) try EmptySessionOwner.seedHistoricalEmpty() else source;
        if (origin != .chat) try fixture.leave();
        if (origin == .prospect) {
            try std.testing.expect(try rig.clickNewSession(140, 30) == null);
            try std.testing.expect(try rig.settle() == null);
        }
        var shown = try rig.shown(140, 30);
        defer shown.deinit();
        var ctx = rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        try overview.appNext(&ctx, .{ .open = .{ .reference = target } });
        if (phase != .confirm) try rig.finishOpen(&ctx);
        if (phase == .reveal) {
            const chat = fixture.frontend();
            chat.reading.opening.on(.{ .landed = .opening });
            chat.revealActivity(.{ .position = 17, .ordinal = 2 });
        }
        try std.testing.expect(root.switching != null);
        for ([_]u16{ 75, 140 }) |width| {
            var retained = try rig.shown(width, 30);
            defer retained.deinit();
            const visible = origin == .list or width >= Root.split_at;
            errdefer std.debug.print("origin={s} phase={s} width={d}\n", .{ @tagName(origin), @tagName(phase), width });
            try std.testing.expectEqual(visible, root.listVisible());
            _ = try overview.event(.{ .list_presence = .{ .at_ms = test_now_s * 1000, .pointer_over = true } });
            try std.testing.expectEqual(!visible, overview.state.pointerLeft(root.listVisible(), root.input.onMain()));
            overview.frames.dueAt(10);
            try std.testing.expect(!overview.wantsFrameAt(9));
            try std.testing.expectEqual(visible, overview.wantsFrameAt(10));
        }
        try overview.appNext(&ctx, .open_settings);
        try std.testing.expect(root.switching != null);
        try rig.finishOpen(&ctx);
        try std.testing.expect(root.input.settingsOpen());
        try std.testing.expect(try rig.press("\x1b") == null);
        var pending = try rig.shown(140, 30);
        defer pending.deinit();
        try std.testing.expect(root.input.onMain() and root.switching != null);
        try std.testing.expectEqualStrings(@tagName(origin), @tagName(root.switching.?.handoff.view().destination_on_cancel));
        try root.widget().captureEvent(&ctx, .paste_start);
        try std.testing.expect(root.input.inPaste());
        for ([_]vxfw.Event{
            .{ .mouse = .{ .row = 0, .col = 32, .button = .left, .type = .press, .mods = .{} } },
            .{ .key_press = .{ .codepoint = vaxis.Key.tab } },
            .{ .key_press = .{ .codepoint = 'x' } },
            .{ .key_press = .{ .codepoint = vaxis.Key.enter } },
        }) |input| {
            ctx.consume_event = false;
            try root.widget().captureEvent(&ctx, input);
            try std.testing.expect(ctx.consume_event);
        }
        const chat = fixture.frontend();
        chat.reading.opening.on(.{ .landed = .opening });
        if (phase == .reveal) {
            try std.testing.expect(chat.asks.update(.{ .reader_idle = .{ .covered = false } }) == .reveal);
            const accepted = chat.asks.update(.{ .reveal_settled = .{ .read = chat.asks.reveal.reading, .completed = chat.asks.asked(.feed) } }).show_reveal;
            _ = chat.asks.update(.{ .installed = accepted });
        }
        var held = try rig.shown(140, 30);
        defer held.deinit();
        try std.testing.expect(root.switching != null);
        try root.widget().captureEvent(&ctx, .paste_end);
        var ready = try rig.shown(140, 30);
        defer ready.deinit();
        try std.testing.expect(!root.input.inPaste() and root.switching == null);
        try std.testing.expectEqualStrings("", chat.input.composition().bytes);
        try std.testing.expect(chat.submission.core.intent == null);
    };
}

test "navigation protects a draft while a historical hit in the same chat is pending" {
    for ([_]u16{ 75, 99, 100, 140 }) |width| {
        const fixture = try EmptySessionOwner.create();
        defer fixture.destroy();
        const reference = try fixture.resumeHistoricalEmpty();
        const rig = fixture.rig;
        const overview = rig.overview;
        const chat = fixture.frontend();
        _ = chat.input.append("LEFT");
        var shown = try rig.shown(width, 28);
        defer shown.deinit();
        try std.testing.expect(try rig.press("\x13needle") == null);
        const row: overview_search.Row = .{ .target = .{ .session = reference, .position = 17, .ordinal = 0 }, .kind = .call, .label = null, .snippet = try overview_search.Snippet.from("historicalneedle"), .archived = false };
        try std.testing.expect(overview.acceptSearchPage(overview.takeSearchWork().?, .{ .rows = &.{row}, .next = null, .catching_up = false }));
        var results = try rig.shown(width, 28);
        defer results.deinit();
        try std.testing.expect(std.mem.indexOf(u8, try results.text(), "historicalneedle") != null);
        try std.testing.expect(try rig.press("\r") == null);
        var ctx = rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        try overview.pumpSearch(&ctx);
        try std.testing.expect(chat.asks.reveal == .queued);
        var held = try rig.shown(width, 28);
        defer held.deinit();
        const retained = std.mem.indexOf(u8, try held.text(), "historicalneedle") != null;
        try std.testing.expect(try rig.press("IGNORED") == null);
        try std.testing.expect(retained);
        try std.testing.expectEqualStrings("LEFT", chat.input.composition().bytes);
        try std.testing.expect(chat.asks.update(.{ .reader_idle = .{ .covered = false } }) == .reveal);
        const before_escape = chat.asks.reveal.reading;
        try std.testing.expect(try rig.press("\x1b") == null);
        try std.testing.expect(chat.asks.update(.{ .reveal_settled = .{ .read = before_escape, .completed = before_escape.request } }) == .none);
        var cancelled = try rig.shown(width, 28);
        defer cancelled.deinit();
        try std.testing.expect(overview.root.switching == null);
        try std.testing.expect(chat.asks.reveal == .none);
        try std.testing.expect(try rig.press("EDIT") == null);
        try std.testing.expectEqualStrings("needleEDIT", overview.search.presentation().?.query);
        try std.testing.expectEqualStrings("LEFT", chat.input.composition().bytes);
    }
}

test "navigation restores Search after a cold reattachment and keeps typing away from the draft" {
    for ([_]u16{ 75, 140 }) |width| for ([_]bool{ false, true }) |attached| for ([_]bool{ false, true }) |covered| {
        const fixture = try EmptySessionOwner.create();
        defer fixture.destroy();
        const rig = fixture.rig;
        const overview = rig.overview;
        const origin = try fixture.resumeHistoricalEmpty();
        const target = try EmptySessionOwner.seedHistoricalEmpty();
        _ = fixture.frontend().input.append("LEFT");
        var shown = try rig.shown(width, 28);
        defer shown.deinit();
        var ctx = rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        try overview.appNext(&ctx, .{ .open = .{ .reference = target } });
        if (attached) try rig.finishOpen(&ctx);
        try std.testing.expect(try rig.press("\x13") == null);
        const restored = fixture.frontend();
        try std.testing.expectEqualStrings(&origin, restored.session);
        if (covered) {
            try overview.appNext(&ctx, .open_settings);
            var settings = try rig.shown(width, 28);
            defer settings.deinit();
            try std.testing.expect(overview.root.input.settingsOpen());
            try std.testing.expect(try rig.press("\x1b") == null);
            try std.testing.expect(overview.root.input.onMain());
        }
        var pending = try rig.shown(width, 28);
        defer pending.deinit();
        try std.testing.expect(overview.root.listVisible());
        try std.testing.expect(try rig.press("Q") == null);
        restored.reading.opening.on(.{ .landed = .opening });
        var landed = try rig.shown(width, 28);
        defer landed.deinit();
        try std.testing.expect(overview.root.switching == null);
        try std.testing.expect(overview.root.listVisible());
        try std.testing.expect(try rig.press("UERY") == null);
        try std.testing.expectEqualStrings("QUERY", overview.search.presentation().?.query);
        try std.testing.expectEqualStrings("LEFT", restored.input.composition().bytes);
    };
}

test "navigation upgrade entry cannot expose a pending destination" {
    for ([_]bool{ false, true }) |settings| for ([_]bool{ false, true }) |reveal| {
        const fixture = try EmptySessionOwner.create();
        defer fixture.destroy();
        _ = try fixture.resumeHistoricalEmpty();
        const target = try EmptySessionOwner.seedHistoricalEmpty();
        const rig = fixture.rig;
        const overview = rig.overview;
        var shown = try rig.shown(140, 28);
        defer shown.deinit();
        var ctx = rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        try overview.appNext(&ctx, .{ .open = .{ .reference = target } });
        try rig.finishOpen(&ctx);
        const chat = fixture.frontend();
        if (reveal) {
            chat.reading.opening.on(.{ .landed = .opening });
            chat.revealActivity(.{ .position = 17, .ordinal = 0 });
        }
        try std.testing.expect(overview.root.switching != null);
        overview.state.upgrade.release = .{ .latest = .{ .newer = .{ .schema = 999, .patch = 2 } } };
        if (settings) {
            try overview.appNext(&ctx, .open_settings);
            try std.testing.expectError(error.UpgradeUnavailable, overview.startUpgrade());
        } else try appClick(overview, &ctx, .{ .update = .{ .available = overview.state.availableUpgrade(), .run = overview.state.upgradeRun() } });
        try std.testing.expect(!overview.upgrade_job.life.started());
        try std.testing.expect(!overview.state.upgrading());
        try std.testing.expect(overview.root.switching != null);
    };
}

test "multi-select exposes one clickable action row above Settings at wide and narrow sizes" {
    for ([_]u16{ 46, 140 }) |width| {
        const rig = try openListed();
        defer rig.close();
        _ = try rig.press(" \x1b[A ");
        const state = &rig.overview.state;
        try std.testing.expect(state.marked(shownRow(rig, 1)) and state.marked(shownRow(rig, 2)));
        var shown = try rig.shown(width, 30);
        defer shown.deinit();
        const row = 28;
        const line = try shown.line(row);
        errdefer std.debug.print("{s}\n", .{shown.text() catch ""});
        try std.testing.expect(std.mem.indexOf(u8, line, "A Archive") != null);
        try std.testing.expect(std.mem.indexOf(u8, line, "X Stop") != null);
        const col: u16 = for (0..width) |x| {
            if (std.mem.eql(u8, shown.screen.readCell(@intCast(x), row).?.char.grapheme, "P")) break @intCast(x);
        } else return error.MissingPin;
        _ = try rig.click(col, row, width, 30);
        _ = try rig.settle();
        try std.testing.expectEqual(@as(usize, 2), Seen.now.pins);
        try std.testing.expect(!state.hasMarks());
        try std.testing.expectEqual(@as(usize, 0), Seen.now.conversations);
    }
}

test "multi-select uses the drawn range for marks and archive requests" {
    const refs = [_]view.Reference{ "m00000".*, "m00001".*, "m00002".* };
    const Change = enum { stable, before, ctrl, between };
    for (std.enums.values(Change)) |change| {
        errdefer std.debug.print("refresh {s}\n", .{@tagName(change)});
        const rig = try Wheel.start(.{ .total = 3, .pins = 1 });
        defer rig.close();
        _ = try rig.settle();
        const overview = rig.overview;
        const state = &overview.state;
        var ctx = rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        try appClick(overview, &ctx, .{ .mark = .{ .reference = refs[0] } });
        var frame = try rig.shown(80, 18);
        defer frame.deinit();
        const mouse = try frame.rowPress(&overview.app_sessions, refs[1], .{ .shift = change != .ctrl, .ctrl = change == .ctrl });
        for (refs, 0..) |ref, i| try std.testing.expectEqual(ref, shownRow(rig, i));
        const version: view.Token = .{ .instance = @splat(1), .generation = 2 };
        var first = try Wheel.chat(0, version);
        first.pin_order = 5;
        var extra = try Wheel.chat(2, version);
        extra.pin_order = switch (change) {
            .stable => null,
            .before => 6,
            .between, .ctrl => 4,
        };
        _ = try view.testWalk(state);
        _ = try overview.event(.{ .list = .{ .page = .{ .rows = &.{ .of(&first), .of(&extra) }, .answer = .{ .delta = .changed, .since = version } } } });
        try app_events.mouse(&ctx, frame.surface, mouse);
        try std.testing.expect(ctx.consume_event);
        try expectMarkedArchive(state, refs, .{ true, change != .between, false });
    }
}

fn expectMarkedArchive(state: *view.State, refs: [3]view.Reference, expected: [3]bool) !void {
    for (refs, expected) |ref, marked| try std.testing.expectEqual(marked, state.marked(ref));
    var effects = try view.step(state, .{ .input = .{ .key = .{ .action = .bulk_archive } } });
    var archived: [refs.len]bool = @splat(false);
    while (true) {
        const request = for (effects.slice()) |effect| {
            if (effect == .archive) break effect.archive;
        } else break;
        const index = for (refs, 0..) |ref, i| {
            if (std.meta.eql(ref, request.reference)) break i;
        } else return error.UnexpectedArchive;
        try std.testing.expect(request.archived and !archived[index]);
        archived[index] = true;
        effects = try view.step(state, .{ .archive = .{ .request = request, .outcome = .completed } });
    }
    try std.testing.expectEqual(expected, archived);
}

test "multi-select anchors Shift-click at a resumed chat even when its list arrives later" {
    for ([_]bool{ false, true }) |removed| {
        errdefer std.debug.print("removed after resume {}\n", .{removed});
        const rig = try Wheel.start(.{ .total = 3, .pins = 1 });
        defer rig.close();
        const overview = rig.overview;
        const refs = [3]view.Reference{ "m00000".*, "m00001".*, "m00002".* };
        overview.ops.open = openSession;
        overview.options.open = refs[2];
        var ctx = rig.context();
        defer ctx.cmds.deinit(std.testing.allocator);
        try overview.root.widget().handleEvent(&ctx, .init);
        _ = try rig.settle();
        var first = try rig.shown(140, 30);
        defer first.deinit();
        for (refs, 0..) |ref, i| try std.testing.expectEqual(ref, shownRow(rig, i));
        if (removed) try Wheel.archive(rig, 2);
        var frame = try rig.shown(140, 30);
        defer frame.deinit();
        try app_events.mouse(&ctx, frame.surface, try frame.rowPress(&overview.app_sessions, refs[1], .{ .shift = true }));
        try expectMarkedArchive(&overview.state, refs, .{ false, true, !removed });
    }
}

test "multi-select fresh Shift-click after removal starts at the pointed row" {
    try sidebarAfterRemoval(.fresh);
}

test "multi-select stale Shift-click across removal leaves the cursor empty" {
    try sidebarAfterRemoval(.stale);
}

test "multi-select removal invalidates a Shift-click on the first frame of a new chat" {
    try sidebarAfterRemoval(.publishing);
}

test "multi-select keyboard entry and Ctrl-click retain their own targets after removal" {
    try sidebarAfterRemoval(.keyboard);
    try sidebarAfterRemoval(.ctrl);
}

fn sidebarAfterRemoval(gesture: enum { fresh, stale, publishing, keyboard, ctrl }) !void {
    const rig = try Wheel.start(.{ .total = 3 });
    defer rig.close();
    _ = try rig.settle();
    const overview = rig.overview;
    const state = &overview.state;
    overview.ops.open = SidebarChat.open;
    const refs = [3]view.Reference{ "m00000".*, "m00001".*, "m00002".* };
    var listing = try rig.shown(140, 30);
    defer listing.deinit();
    _ = try rig.next(.{ .open = .{ .reference = refs[2] } });
    if (gesture != .publishing) {
        var first = try rig.shown(140, 30);
        first.deinit();
    }
    var before = try rig.shown(140, 30);
    defer before.deinit();
    try std.testing.expect(!overview.root.input.listFocused());
    try std.testing.expectEqual(refs[2], state.selection().session);
    const mouse = try before.rowPress(&overview.app_sessions, refs[1], .{ .shift = gesture != .ctrl, .ctrl = gesture == .ctrl });
    try Wheel.archive(rig, 2);
    try std.testing.expect(state.selection() == .none);
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    switch (gesture) {
        .keyboard => try app_events.send(&ctx, "\x1b[17~", overview.root.widget(), overview.root.session.?),
        .stale, .publishing, .ctrl => try app_events.mouse(&ctx, before.surface, mouse),
        .fresh => {
            var after = try rig.shown(140, 30);
            defer after.deinit();
            try app_events.mouse(&ctx, after.surface, try after.rowPress(&overview.app_sessions, refs[1], .{ .shift = true }));
        },
    }
    try std.testing.expect(ctx.consume_event);
    try std.testing.expect(overview.root.input.listFocused());
    switch (gesture) {
        .keyboard => try std.testing.expectEqual(refs[0], state.selection().session),
        .stale, .publishing => try std.testing.expect(state.selection() == .none),
        .fresh, .ctrl => try std.testing.expectEqual(refs[1], state.selection().session),
    }
    try expectMarkedArchive(state, refs, .{ false, gesture == .fresh or gesture == .ctrl, false });
}

test "multi-select Ctrl and Shift never open or pin, and Shift needs the drawn anchor" {
    const rig = try openListed();
    defer rig.close();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx = rig.context();
    defer ctx.cmds.deinit(std.testing.allocator);
    const overview = rig.overview;
    const draw: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 46, .height = 30 }, .cell_size = .{} };
    _ = try overview.root.widget().draw(draw);
    const Gesture = enum { ctrl, stale_shift, redrawn_shift };
    for (std.enums.values(Gesture)) |gesture| {
        if (gesture == .redrawn_shift) _ = try overview.root.widget().draw(draw);
        const index: usize = if (gesture == .ctrl) 0 else 2;
        const span = overview.app_sessions.shown_at[index];
        try overview.app_sessions.widget().handleEvent(&ctx, .{ .mouse = .{ .col = 5, .row = @intCast(span.row), .button = .left, .type = .press, .mods = .{ .ctrl = index == 0, .shift = index == 2 } } });
        try overview.app_sessions.widget().handleEvent(&ctx, .{ .mouse = .{ .col = 5, .row = @intCast(span.row), .button = .left, .type = .release, .mods = .{} } });
        for (0..3) |i| try std.testing.expectEqual(i == 0 or gesture == .redrawn_shift, overview.state.marked(shownRow(rig, i)));
    }
    _ = try rig.press("\x1b");
    try std.testing.expect(!overview.state.hasMarks());
    try std.testing.expectEqual(@as(usize, 0), Seen.now.pins);
    try std.testing.expectEqual(@as(usize, 0), Seen.now.conversations);
}
