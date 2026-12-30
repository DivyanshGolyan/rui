const connection_display = @import("connection_display.zig");
const std = @import("std");
const glyphs = @import("widgets/glyphs.zig");
const Caps = @import("terminal.zig").Caps;
const provider_selection = @import("provider_selection.zig");
const provider_route = @import("provider_route.zig");
const setting_words = @import("setting_words.zig");
const connection = @import("connection.zig");
const ConnectionEditor = @import("ConnectionEditor.zig");
const connection_projection = @import("connection_settings_rows.zig");
const connection_edit_job = @import("connection_edit_job.zig");
const chatgpt_plan_login = @import("chatgpt_plan_login.zig");
const host_settings = @import("host_start.zig");
const Failure = @import("start_report.zig").Failure;
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const Panel = @import("widgets/Panel.zig");
const ModelChoice = @import("model_choice.zig");
const picker = @import("model_picker.zig");
const keys_panel = @import("keys_panel.zig");
const connections_panel = @import("connections_panel.zig");
const connections_refresh = @import("connections_refresh.zig");
const preferences = @import("preferences.zig");
const catalog = @import("model_catalog.zig");
const capability = @import("model_capability.zig");
const protocol = @import("protocol.zig");
const defaults = @import("product_defaults.zig");
const view = @import("overview_view.zig");
const widget_style = @import("widget_style.zig");
const upgrade_status = @import("upgrade_status.zig");
const Upgrade = @import("session_upgrade.zig").Upgrade;
const Self = @This();
const profile = @import("profile.zig");
const Mcp = @import("McpPanel.zig");

pub const SaveState = settings_requests.SaveState;

pub const Backend = struct {
    context: *anyopaque,
    read: *const fn (*anyopaque) anyerror!settings_read.Stored,
    save: *const fn (*anyopaque, preferences.Edit) anyerror!void,
    save_state: *const fn (*anyopaque) SaveState,
    upgrade: *const fn (*anyopaque) anyerror!void,
    upgrade_facts: *const fn (*anyopaque) Upgrade,
    check_updates: ?*const fn (*anyopaque) void = null,
    caps: *const fn (*anyopaque) Caps,
    profiling: ?struct { io: std.Io, home: []const u8 } = null,
    memory: ?*const fn (*anyopaque) ?view.Memory = null,
    models: ?*const fn (*anyopaque) ModelChoice.Snapshot = null,
    ask_models: ?*const fn (*anyopaque, view.ModelRequest) void = null,
    pick_startup_model: ?*const fn (*anyopaque, *vxfw.EventContext, connection.Name, []const u8) anyerror!void = null,
    sign_in: ?*const fn (*anyopaque, *vxfw.EventContext, @import("sign_in.zig").Entry) anyerror!void = null,
    connections: ?*const fn (*anyopaque) ?ConnectionsSnapshot = null,
    mcp: ?Mcp.Backend = null,
    ask_connections: ?*const fn (*anyopaque) void = null,
    edit_connections: ?ConnectionBackend = null,
    check_connection: ?*const fn (*anyopaque, connection.Name) void = null,
    sign_out: ?*const fn (*anyopaque, SignOutTarget) anyerror!void = null,
    check_of: ?*const fn (*anyopaque, connection.Name) ConnectionCheck = null,
    restart_host: ?*const fn (*anyopaque) void = null,
    restart_of: ?*const fn (*anyopaque) Restart = null,
    seconds: ?*const fn (*anyopaque) u64 = null,
};

pub const DetailRequest = struct { ticket: u64, target: @import("connection_form.zig").Target };
pub const DetailRead = union(enum) { found: ?host_settings.SavedConnectionDetail, failed: connection_edit_job.EditError };
pub const SignOutTarget = chatgpt_plan_login.BuiltinMethod;

fn pendingSignOut(target: SignOutTarget) []const u8 {
    return switch (target) {
        inline else => |method| comptime "Signing out of " ++ method.provider().facts().sign_in_title.?,
    };
}

fn signOutScope(target: SignOutTarget) []const u8 {
    return switch (target) {
        .device_code => "Local sign-in via device code. Shared across Stores.",
        .browser => "Local sign-in via browser. Shared across Stores.",
    };
}

pub const ConnectionUpdate = union(enum) {
    routes_changed,
    mcp: anyerror![]const u8,
    saved: ?host_settings.SavedConnections,
    detail: struct { request: DetailRequest, result: DetailRead },
    checked: struct { ticket: u64, result: anyerror!DraftCheckOutcome },
    edited: struct { kind: std.meta.Tag(host_settings.ConnectionChange), result: connection_edit_job.Result },
    signed_out: struct { target: SignOutTarget, result: anyerror!chatgpt_plan_login.Ended },
};

pub const ConnectionBackend = struct {
    file: ?ConnectionEditor.SettingsFile = null,
    allocator: std.mem.Allocator,
    detail: *const fn (*anyopaque, DetailRequest) anyerror!void,
    submit: *const fn (*anyopaque, *connection_edit_job.Request) anyerror!void,
    check: ?struct {
        submit: *const fn (*anyopaque, u64, *connection_edit_job.Request) anyerror!void,
        cancel: *const fn (*anyopaque, u64) void,
    } = null,
};

pub const DraftCheckOutcome = @import("HostLifecycle.zig").DraftCheckOutcome;

pub const RestartView = connections_cache.RestartView;
pub const Restart = struct { view: RestartView = .idle, words: []const u8 = "" };

pub const ConnectionsSnapshot = connections_cache.Snapshot;

const settings_page = @import("settings_page.zig");
const settings_requests = @import("settings_requests.zig");
const settings_read = @import("settings_read.zig");
const connections_cache = @import("connections_cache.zig");
const ConnectionCheck = @import("model_refresh_state.zig").Check;
const Note = connections_panel.Note;

pub const Row = settings_page.Row;
const row_count = std.enums.values(Row).len;

backend: ?Backend = null,
shown: settings_page.State = .{},
mcp: Mcp = .{},
connection_rows: connections_panel.Rows = .{},
connection_frames: @import("overview_frames.zig") = .{},
fetched: connections_cache.Fetched = .{},
drawn: connections_cache.Drawn = .{},
connection_notice: ?[]const u8 = null,
connection_editor: ?*ConnectionEditor = null,
connection_info: ?ConnectionInfo = null,
local_sign_out: LocalSignOut = .idle,

requests: settings_requests.Requests = .{},
connection_requests: struct {
    editing: bool = false,
    check_ticket: u64 = 0,
    check: ?u64 = null,
    detail_ticket: u64 = 0,
    detail: ?u64 = null,
    close_editor: bool = false,
} = .{},
save_target: picker.Target = undefined,
choice_revision: u64 = 0,
drawn_revision: u64 = 0,
refresh_state: connections_refresh.State = .{},
reference_list: Panel.KeyList = .{},
stored: settings_read.Stored = .{ .local = .{} },
panel: Panel = .{},
model_choice: ModelChoice = .{},
fields: [row_count]Panel.Field = undefined,
failures: std.EnumArray(Row, ?[]const u8) = .initFill(null),
effort_choices: setting_words.EffortChoices = .{},
version: []const u8 = "",
upgrade_buffer: [upgrade_status.max_line_bytes]u8 = undefined,
profile_buffer: [160]u8 = undefined,
profile_text: []const u8 = "unavailable",
profile_mode: ?profile.Mode = null,

pub fn widget(self: *Self) vxfw.Widget {
    return .{ .userdata = self, .eventHandler = event, .drawFn = draw };
}

pub const edges: @import("Dialog.zig").Edges = .{ .title = "Settings", .leave = "esc" };

fn startupModelOpen(self: *const Self) bool {
    return self.model_choice.takesTyped();
}

pub fn edgeLabels(self: *const Self) @import("Dialog.zig").Edges {
    if (self.shown.open == .mcp) return .{ .title = self.mcp.title(), .leave = "esc" };
    if (self.startupModelOpen()) return .{ .title = "Choose model", .leave = "type a model ID · esc" };
    if (self.connection_editor) |editor| return .{ .title = editor.title(), .leave = "esc" };
    if (self.connection_info) |*info| return .{ .title = if (info.confirm_sign_out != null) "Sign out?" else connection_display.title(info.target.name()), .leave = "esc" };
    return if (self.shown.connectionsOpen() and self.drawn.live != 0) .{ .title = edges.title, .leave = "tab · esc" } else edges;
}

pub const Page = enum { rows, choosing, keys, connections, mcp, editor, settings_file, connection, sign_out };

pub fn shownPage(self: *const Self) Page {
    if (self.shown.open == .mcp) return .mcp;
    if (self.connection_editor) |editor| return if (editor.file == .hidden) .editor else .settings_file;
    if (self.connection_info) |*info| return if (info.confirm_sign_out != null) .sign_out else .connection;
    if (self.shown.connectionsOpen()) return .connections;
    if (self.shown.referenceOpen()) return .keys;
    return if (self.hasChoice()) .choosing else .rows;
}

pub fn back(self: *Self) void {
    switch (self.shownPage()) {
        .rows => {},
        .choosing => self.cancelChoice(),
        .keys, .connections => self.closeReference(),
        .mcp => if (!self.mcp.back()) self.closeReference(),
        .connection => self.connection_info = null,
        .sign_out => self.connection_info.?.confirm_sign_out = null,
        .editor, .settings_file => {
            self.connection_editor.?.back();
            if (self.connection_requests.close_editor) self.closeConnectionEditor();
        },
    }
}

pub fn retireFrame(self: *Self) void {
    self.connection_frames.dueAt(null);
    self.panel.retireFrame();
    self.reference_list.retireFrame();
    self.mcp.retireFrame();
    if (self.connection_info) |*info| {
        info.panel.retireFrame();
        if (info.confirm_sign_out) |*confirm| confirm.panel.retireFrame();
    }
}

pub fn hasChoice(self: *const Self) bool {
    return self.panel.choosing() or self.model_choice.isActive();
}

pub fn cancelChoice(self: *Self) void {
    self.cancelEdit();
}

fn cancelEdit(self: *Self) void {
    self.panel.closeChoice();
    self.model_choice.cancel();
    self.closeConnectionEditor();
    self.connection_info = null;
    self.connection_requests.detail = null;
}

fn takesKey(self: *const Self, key: vaxis.Key) bool {
    if (self.shown.open == .mcp or self.connection_editor != null or self.connection_info != null) return true;
    if (@import("keypress.zig").named(key)) |name| {
        if (self.shown.referenceOpen() and (name == .page_up or name == .page_down)) return true;
        if (@import("tui_keys.zig").focus.get(name) != null) return true;
    }
    return (self.model_choice.isActive() and ModelChoice.takesKey(key)) or Panel.takesKey(key);
}

const Button = connections_cache.Button;

fn controlsOf(comptime buttons: []const Button, live: u8, out: *[buttons.len]Panel.KeyList.Control) []const Panel.KeyList.Control {
    for (buttons, out) |button, *control| control.* = .{ .label = button.label(), .id = @backingInt(button), .idle = button.bit() & live == 0 };
    return out;
}

fn liveButtons(self: *const Self) u8 {
    const backend = self.backend orelse return 0;
    var live: u8 = 0;
    if ((backend.sign_in != null or backend.edit_connections != null) and self.connection_requests.detail == null and !self.connection_requests.editing) live |= Button.add.bit();
    if (backend.restart_host != null and self.restartView() != .running) live |= Button.restart.bit();
    return live;
}

fn signIn(self: *Self, ctx: *vxfw.EventContext, entry: @import("sign_in.zig").Entry) !void {
    const backend = self.backend orelse return;
    const open = backend.sign_in orelse return;
    self.connection_notice = null;
    open(backend.context, ctx, entry) catch |err| {
        if (err != error.DefaultsUnavailable) return err;
        self.connection_notice = "Settings busy. Try again.";
    };
}

pub fn addNamed(self: *Self, choice: @import("sign_in.zig").Named) void {
    self.editorAction(.{ .add = choice });
}

pub fn credentialsChanged(self: *Self) void {
    self.readValues();
    self.refreshStep(.{ .opened = self.clock() });
}

fn pressButton(self: *Self, ctx: *vxfw.EventContext, button: Button) !void {
    if (button.bit() & self.drawn.live == 0) return;
    switch (button) {
        .add => if (self.backend.?.sign_in != null) try self.signIn(ctx, .{ .add = .{ .named = self.backend.?.edit_connections != null } }) else self.addNamed(.custom),
        .restart => self.askRestart(),
    }
}

fn openConnection(self: *Self, entry: usize) void {
    if (self.connection_requests.editing or self.connection_requests.detail != null) return;
    if (entry >= self.drawn.len) return;
    const target = self.drawn.targets[entry];
    if (self.currentRow(target) == null) return;
    if (target == .saved and target.saved.credential != .sign_in) {
        if (self.backend) |backend| if (backend.edit_connections != null) return self.editorAction(.{ .edit = target.saved });
    }
    self.connection_info = .{ .target = target };
    self.connection_info.?.panel.place(ConnectionInfo.field_count);
}

fn currentRow(self: *const Self, target: connections_cache.Target) ?connection_projection.Row {
    var entries: [connection_projection.max_rows]connection_projection.Row = undefined;
    return target.resolve(self.connectionRows(&entries));
}

fn openClicked(raw: *anyopaque, entry: usize) void {
    const self: *Self = @ptrCast(@alignCast(raw));
    self.openConnection(entry);
}

pub fn inputFacts(self: *const Self, key: ?vaxis.Key) @import("app_input.zig").Facts.Settings {
    return .{
        .nested = self.shownPage() != .rows,
        .takes_key = if (key) |pressed| self.takesKey(pressed) else false,
        .takes_paste = self.takesPaste(),
        .connection_editor = self.connection_editor != null,
    };
}

fn takesPaste(self: *const Self) bool {
    return self.shown.open == .mcp or self.model_choice.isActive() or self.connection_editor != null;
}

pub fn select(self: *Self, row: Row) void {
    self.bind();
    self.panel.select(@backingInt(row));
}

pub fn openStartupModel(self: *Self, selected: connection.Name) void {
    const backend = self.backend.?;
    self.select(.model);
    self.model_choice.openStartup(.{ .context = backend.context, .read = backend.models.? }, selected);
}

const unavailable_rows = [_]Panel.Field{.{ .label = "", .value = "unavailable: the Host cannot be read" }};

pub fn show(self: *Self) !void {
    try self.refresh();
    self.readProfile();
    if (self.backend) |backend| if (backend.check_updates) |check| check(backend.context);
}

const profile_labels = [_][]const u8{ "Off", "Timings", "Timings + memory" };

fn readProfile(self: *Self) void {
    self.profile_text = "unavailable";
    self.profile_mode = null;
    self.failures.set(.profiling, null);
    const local = (self.backend orelse return).profiling orelse return;
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&path);
    const status = profile.status(local.io, local.home, fixed.allocator()) catch return;
    const mode = status.mode();
    self.profile_mode = mode;
    const detail: []const u8 = if (mode == .off) "" else if (status.local_writer == .failed) " (recording incomplete)" else if (status.local_writer == .inactive) " (inactive here)" else switch (status.host) {
        .pending => " (Host pending)",
        .partial => " (client only)",
        .observed => " (Host observed)",
        .mixed => " (partial Host timings)",
    };
    const size = @import("byte_size.zig");
    var used: [size.max_text_bytes]u8 = undefined;
    var limit: [size.max_text_bytes]u8 = undefined;
    self.profile_text = std.fmt.bufPrint(&self.profile_buffer, "{s}{s} · {s} / {s} · rui profile status", .{
        profile_labels[@backingInt(mode)],
        detail,
        size.text(status.used_bytes, &used),
        size.text(status.limit_bytes, &limit),
    }) catch unreachable;
}

fn setProfile(self: *Self, mode: profile.Mode) void {
    const local = self.backend.?.profiling.?;
    var changes: profile.Changes = .{};
    const result = profile.setMode(local.io, local.home, mode, &changes);
    self.readProfile();
    result catch {
        if (self.profile_mode == null and (changes.timings == .committed or changes.timings == .cleanup_uncertain)) self.profile_mode = mode;
        self.profile_text = if (self.profile_mode) |saved| switch (saved) {
            .off => "Off",
            .timings => "Time",
            .timings_memory => "Both",
        } else "?";
        self.failures.set(.profiling, profile.outcome(.settings, changes));
    };
}

pub fn refresh(self: *Self) !void {
    self.cancelEdit();
    self.readValues();
}

fn readValues(self: *Self) void {
    const backend = self.backend orelse {
        self.stored.failed = true;
        self.failures.set(.model, " · settings unavailable");
        return;
    };
    const was_failed = self.stored.failed;
    self.stored = backend.read(backend.context) catch {
        self.stored.failed = true;
        self.failures.set(.model, " · couldn't read settings");
        return;
    };
    _ = self.readConnections();
    if (was_failed) self.failures.set(.model, null);
}

fn served(self: *const Self) ?*const protocol.Connections {
    return if (self.fetched.facts) |*snapshot| &snapshot.facts else null;
}

fn selection(self: *const Self) ?settings_page.Selected {
    return settings_page.selection(&self.stored.values, .init(self.stored.local, self.served()));
}

fn capabilities(self: *const Self) settings_requests.Capabilities {
    const backend = self.backend orelse return .{ .backend = false };
    return .{ .backend = true, .startup_model = backend.pick_startup_model != null, .retry_models = backend.ask_models != null };
}

pub fn modelTarget(self: *const Self) ?picker.Target {
    if (self.stored.failed) return null;
    const selected = self.selection() orelse return null;
    return .init(selected.provider, selected.model orelse return null);
}

fn permissionMode(self: *const Self) protocol.PermissionMode {
    return self.stored.values.permission_mode orelse std.meta.stringToEnum(protocol.PermissionMode, defaults.permission_mode).?;
}

fn value(self: *const Self, row: Row, selected: ?settings_page.Selected) []const u8 {
    if (row == .keys or row == .memory or row == .connections or row == .mcp) return "";
    if (row == .version) return self.version;
    if (row == .profiling) return self.profile_text;
    if (self.stored.failed) return "unavailable";
    return switch (row) {
        .model => if (selected) |choice| choice.model orelse "Choose a model" else "Choose a connection",
        .effort => setting_words.effort(if (selected) |choice| choice.effort else self.stored.values.reasoning_effort),
        .permissions => setting_words.permission(self.permissionMode()),
        .notifications => "",
        .version, .memory, .profiling, .keys, .connections, .mcp => unreachable,
    };
}

fn tail(self: *Self, row: Row, facts: Upgrade, window: upgrade_status.Window) ?[]const u8 {
    if (self.requests.saving == row) return " · saving";
    if (self.failures.get(row)) |failure| return failure;
    if (row != .version) return null;
    return upgrade_status.versionTail(window, facts.run, facts.release, &self.upgrade_buffer);
}

fn bind(self: *Self) void {
    self.bindWidth(upgrade_status.max_line_bytes);
}

fn bindWidth(self: *Self, columns: usize) void {
    _ = self.model_choice.validate();
    const custom_choice = if (self.model_choice.isActive()) self.model_choice.field(@backingInt(Row.model)) else null;
    const startup_choice = self.startupModelOpen();
    const facts: Upgrade = if (self.backend) |backend| backend.upgrade_facts(backend.context) else .{};
    const caps = if (self.backend) |b| b.caps(b.context) else Caps{};
    const window: upgrade_status.Window = .{ .running = self.version, .relaunch_held = facts.relaunch_held != null, .columns = columns, .unicode = caps.unicode, .width = caps.width };
    const selected = self.selection();
    for (std.enums.values(Row)) |row| self.fields[@backingInt(row)] = .{
        .label = switch (row) {
            .model => "Model",
            .effort => "Effort",
            .permissions => "Permissions",
            .notifications => "Notifications",
            .connections => "Connections",
            .mcp => Mcp.heading,
            .version => "Version",
            .memory => "Memory",
            .profiling => if (self.failures.get(.profiling) != null) "Profiling error" else "Profiling",
            .keys => "Keys",
        },
        .value = self.value(row, selected),
        .toggle = if (row == .notifications and !self.stored.failed) self.stored.values.notifications else null,
        .tail = self.tail(row, facts, window),
        .selectable = row != .memory,
        .visible = row != .memory and (!startup_choice or row == .model) and (row != .profiling or (self.backend != null and self.backend.?.profiling != null)),
    };
    const look: @import("Dialog.zig").Look = .of(caps);
    self.model_choice.present(.{
        .unicode = caps.unicode,
        .show_more = true,
        .userdata = self,
        .on_pick = pickModel,
        .ground = look.ground,
        .selection = look.selection,
        .hover_style = look.hover,
        .quiet = look.quiet,
    });
    self.panel.present(.{
        .title = if (startup_choice) self.model_choice.pickProvider().slice() else "Rui",
        .status = if (startup_choice) null else if (facts.relaunch_held) |held| held.words() else null,
        .top_rule = false,
        .unicode = caps.unicode,
        .fields = &self.fields,
        .custom_choice = custom_choice,
        .userdata = self,
        .on_activate = activate,
        .on_pick = pick,
        .style = .{
            .ground = look.ground,
            .selection = look.selection,
            .hover = look.hover,
            .title = look.title,
            .quiet = look.quiet,
        },
    });
}

fn activate(raw: *anyopaque, ctx: *vxfw.EventContext, index: usize) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    const row: Row = @fromBackingInt(@intCast(index));
    if (row == .memory) return;
    if (row == .profiling) {
        self.readProfile();
        if (self.profile_mode) |mode| self.panel.openChoice(&profile_labels, @backingInt(mode));
        return ctx.consumeAndRedraw();
    }
    if (row == .mcp) {
        self.openMcp();
        return ctx.consumeAndRedraw();
    }
    if (row == .keys or row == .connections) {
        if (row == .connections) {
            self.drawn.len = 0;
            self.drawn.live = 0;
            _ = self.readConnections();
            self.refreshStep(.{ .opened = self.clock() });
        }
        self.shown.update(.{ .opened = if (row == .keys) .keys else .connections });
        self.reference_list = .{};
        ctx.consumeAndRedraw();
        return;
    }
    switch (self.requests.view(self.capabilities()).activate(row)) {
        .unavailable => {
            self.failures.set(row, " · settings unavailable");
            return;
        },
        .busy => return,
        .local => unreachable,
        .upgrade => {
            const backend = self.backend.?;
            self.failures.set(row, null);
            backend.upgrade(backend.context) catch {
                self.failures.set(.version, " · couldn't start upgrade");
            };
        },
        .read => {
            self.failures.set(row, null);
            try self.refresh();
            if (self.stored.failed) {
                self.failures.set(row, " · couldn't read settings");
                return;
            }
            self.choice_revision = self.stored.values.revision();
        },
    }
    switch (row) {
        .model => {
            const backend = self.backend.?;
            const selected = self.selection();
            const model = settings_page.currentModel(selected);
            const provider = switch (settings_page.openModel(selected, self.served(), self.stored.values.provider.len != 0)) {
                .open => |name| name,
                .sign_in_unavailable => return self.failures.set(.model, " · sign-in unavailable"),
                .models_unavailable => return self.failures.set(.model, " · models unavailable"),
            };
            if (backend.models) |models|
                self.model_choice.openSource(.{ .context = backend.context, .read = models }, provider, model)
            else
                self.model_choice.open(null, provider, model);
            if (!self.model_choice.isActive()) self.failures.set(.model, " · models unavailable");
        },
        .effort => self.showEfforts(),
        .permissions => self.panel.openChoice(&setting_words.permission_labels, setting_words.permissionChoice(self.permissionMode())),
        .notifications => {
            const drawn: ?settings_requests.Toggle = if (self.panel.drawnToggle(index)) |enabled| .{ .enabled = enabled, .revision = self.drawn_revision } else null;
            try self.applyDefaults(ctx, .{ .choose = .toggle(drawn, .{ .enabled = self.stored.values.notifications, .revision = self.choice_revision }) });
        },
        .version, .memory, .profiling, .keys, .connections, .mcp => {},
    }
    ctx.redraw = true;
}

fn showEfforts(self: *Self) void {
    const backend = self.backend orelse return;
    const models: ModelChoice.Snapshot = if (backend.models) |read| read(backend.context) else .{};
    const selected = self.selection();
    const provider = if (selected) |choice| choice.provider else null;
    const model = settings_page.currentModel(selected);
    if (self.effort_choices.replace(.of(self.stored.values.reasoning_effort, model, models.effortRead(provider, model), null)) or !self.panel.choosing()) {
        self.choice_revision = self.stored.values.revision();
        self.panel.openChoice(self.effort_choices.slice(), self.effort_choices.current);
    }
}

fn pick(raw: *anyopaque, ctx: *vxfw.EventContext, field: usize, choice: usize) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    const row: Row = @fromBackingInt(@intCast(field));
    if (row == .profiling) {
        self.setProfile(@fromBackingInt(@intCast(choice)));
        return ctx.consumeAndRedraw();
    }
    const edit: settings_requests.Edit = switch (row) {
        .effort => switch (self.effort_choices.pick(choice)) {
            .retry => |drawn| return self.applyDefaults(ctx, .{ .retry = drawn }),
            .choose => |level| .{ .effort = level },
            .new_session => unreachable,
        },
        .permissions => .{ .permissions = setting_words.permissionAt(choice) },
        .model, .notifications, .version, .memory, .profiling, .keys, .connections, .mcp => unreachable,
    };
    try self.applyDefaults(ctx, .{ .choose = .{ .revision = self.choice_revision, .edit = edit } });
}

fn pickModel(raw: *anyopaque, ctx: *vxfw.EventContext, id: []const u8) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    const target = picker.Target.init(self.model_choice.pickProvider().*, id).?;
    _ = self.readConnections();
    try self.applyDefaults(ctx, .modelPicked(target, self.model_choice.pickedForStartup(), self.choice_revision));
}

fn preferenceEdit(self: *Self, edit: settings_requests.Edit) preferences.Edit {
    return switch (edit) {
        .model => |target| blk: {
            self.save_target = target;
            break :blk .{ .provider = .{ .set = self.save_target.provider.slice() }, .model = .{ .set = self.save_target.model.slice() } };
        },
        .effort => |level| .{ .reasoning_effort = if (level) |effort| .{ .set = effort } else .clear },
        .permissions => |mode| .{ .permission_mode = .{ .set = mode } },
        .notifications => |enabled| .{ .notifications = enabled },
    };
}

fn observeSave(self: *const Self, ticket: u64) settings_requests.Event {
    const backend = self.backend.?;
    return .{ .observed = .{ .ticket = ticket, .state = backend.save_state(backend.context), .startup_open = self.startupModelOpen() } };
}

fn applyDefaults(self: *Self, ctx: *vxfw.EventContext, input: settings_requests.Event) !void {
    var next = input;
    while (true) {
        const effect = self.requests.update(next, self.capabilities(), self.served());
        switch (effect) {
            .none => return,
            .unavailable => |row| {
                self.failures.set(row, " · settings unavailable");
                return ctx.consumeAndRedraw();
            },
            .removed => {
                self.failures.set(.model, " · connection no longer served");
                return ctx.consumeAndRedraw();
            },
            .startup_model => |*target| {
                const backend = self.backend.?;
                return backend.pick_startup_model.?(backend.context, ctx, target.provider, target.model.slice());
            },
            .retry => |lookup| {
                const backend = self.backend.?;
                if (lookup) |drawn| backend.ask_models.?(backend.context, .{ .retry = drawn });
                return self.showEfforts();
            },
            .write => |*write| {
                const backend = self.backend.?;
                ctx.redraw = true;
                backend.save(backend.context, self.preferenceEdit(write.edit)) catch {
                    next = .{ .rejected = write.origin.ticket };
                    continue;
                };
                next = self.observeSave(write.origin.ticket);
            },
            .refresh => |reload| {
                if (!reload.keep_startup) self.cancelEdit();
                self.readValues();
                next = .{ .refreshed = .{ .ticket = reload.origin.ticket, .failed = self.stored.failed } };
            },
            .result => |result| {
                self.failures.set(result.origin.row, if (result.failure) |failure| switch (failure) {
                    .write => " · couldn't save",
                    .read => " · couldn't read settings",
                } else null);
                return;
            },
        }
    }
}

fn readNotes(self: *const Self, facts: []const protocol.ConnectionFact, into: *[connection.max_served]Note) []const Note {
    const backend = self.backend orelse return &.{};
    const count = @min(facts.len, connection.max_served);
    for (facts[0..count], into[0..count]) |fact, *note| {
        const name = connection.Name.parse(fact.name.slice());
        note.* = .{ .check = if (name) |parsed| if (backend.check_of) |check_of| check_of(backend.context, parsed) else .idle else .idle };
    }
    return into[0..count];
}

fn askRestart(self: *Self) void {
    self.readValues();
    const backend = self.backend orelse return;
    const restart = backend.restart_host orelse return;
    restart(backend.context);
}

fn restartView(self: *const Self) RestartView {
    const backend = self.backend orelse return .idle;
    const of = backend.restart_of orelse return .idle;
    return of(backend.context).view;
}

fn hostLine(self: *const Self) connections_panel.Host {
    const backend = self.backend orelse return .none;
    const of = backend.restart_of orelse return .none;
    const found = of(backend.context);
    return switch (found.view) {
        .idle => .none,
        .running => .running,
        .done => .{ .done = found.words },
    };
}

fn readConnections(self: *Self) bool {
    const backend = self.backend orelse return false;
    const read = backend.connections orelse return false;
    const next = read(backend.context);
    defer self.fetched.facts = next;
    const previous = if (self.fetched.facts) |*snapshot| snapshot else return next != null;
    const held = if (next) |*snapshot| snapshot else return true;
    return !previous.sameRoutes(held) or (self.shown.connectionsOpen() and connections_refresh.redraw(previous.now, held.now));
}

pub fn deadline(self: *const Self, now_s: u64) ?u64 {
    if (self.shown.open == .mcp) return self.mcp.refresh().deadline();
    if (!self.shown.connectionsOpen()) return null;
    const backend = self.backend orelse return null;
    if (backend.ask_connections == null) return null;
    return self.refresh_state.deadline(now_s);
}

fn refreshStep(self: *Self, step_event: connections_refresh.Event) void {
    const next = connections_refresh.step(self.refresh_state, step_event);
    self.refresh_state = next.state;
    if (!next.ask) return;
    const backend = self.backend orelse return;
    if (backend.ask_connections) |ask| ask(backend.context);
}

fn clock(self: *const Self) u64 {
    const backend = self.backend orelse return 0;
    return if (backend.seconds) |seconds| seconds(backend.context) else 0;
}

pub fn openMcp(self: *Self) void {
    self.select(.mcp);
    self.shown.update(.{ .opened = .mcp });
    self.mcp.open(if (self.backend) |backend| backend.mcp else null);
}

pub fn closeReference(self: *Self) void {
    self.connection_frames.dueAt(null);
    if (self.shown.open == .mcp) self.mcp.close();
    self.shown.update(.closed);
    self.connection_info = null;
    self.connection_requests.detail = null;
    self.closeConnectionEditor();
}

fn sameSavedConnections(a: *const host_settings.SavedConnections, b: *const host_settings.SavedConnections, loaded: []const protocol.ConnectionFact) bool {
    if (a.slice().len != b.slice().len) return false;
    for (a.slice(), b.slice()) |left, right| {
        if (!left.name.eql(right.name) or !std.mem.eql(u8, &left.revision, &right.revision)) return false;
    }
    for (loaded) |fact| if (a.isRetired(fact.name) != b.isRetired(fact.name)) return false;
    return true;
}

pub fn updateConnections(self: *Self, update: ConnectionUpdate) void {
    const changed = switch (update) {
        .routes_changed => changed: {
            self.readValues();
            break :changed true;
        },
        .mcp => |reply| return self.mcp.receive(reply),
        .saved => |saved| self.showSavedConnections(saved),
        .detail => |detail| changed: {
            if (self.connection_requests.detail != detail.request.ticket) break :changed false;
            self.connection_requests.detail = null;
            self.connectionDetail(detail.request, detail.result);
            break :changed true;
        },
        .checked => |check| self.connectionDraftChecked(check.ticket, check.result),
        .signed_out => |signed_out| self.connectionSignedOut(signed_out.target, signed_out.result),
        .edited => |edit| changed: {
            self.connectionEdited(edit.kind, edit.result);
            break :changed true;
        },
    };
    self.fetched.changed = self.fetched.changed or changed;
}

fn showSavedConnections(self: *Self, saved: ?host_settings.SavedConnections) bool {
    const loaded = if (self.fetched.facts) |*snapshot| snapshot.facts.slice() else &.{};
    const changed = if (saved) |*next| if (self.fetched.saved) |*prior| !sameSavedConnections(next, prior, loaded) else true else self.fetched.saved != null;
    const unreadable = saved == null;
    const availability_changed = self.fetched.saved_unreadable != unreadable;
    self.fetched.saved = saved;
    self.fetched.saved_unreadable = unreadable;
    return changed or availability_changed;
}

fn connectionDetail(self: *Self, request: DetailRequest, result: DetailRead) void {
    switch (result) {
        .failed => self.connection_notice = "Could not read the connection.",
        .found => |maybe| {
            const detail = maybe orelse {
                self.connection_notice = "Connection was removed. Refreshing list.";
                return;
            };
            if (!detail.name.eql(request.target.name) or detail.credential == .sign_in or !std.mem.eql(u8, &detail.revision, &request.target.revision)) {
                self.connection_notice = "Connection changed. Reopen it to edit.";
                return;
            }
            const base_url = @FieldType(@FieldType(@import("connection_form.zig").Screen, "edit"), "base_url").from(detail.base_url) catch {
                self.connection_notice = "Could not open the saved base URL.";
                return;
            };
            self.openConnectionEditor(.{ .edit = .{
                .target = request.target,
                .base_url = base_url,
                .endpoints = detail.endpoints,
                .catalog_provider = detail.catalog_provider,
                .keyless = detail.credential == .keyless,
                .fallback = detail.fallback,
                .rules = detail.rules,
            } });
        },
    }
}

fn connectionEdited(self: *Self, kind: std.meta.Tag(host_settings.ConnectionChange), result: connection_edit_job.Result) void {
    self.connection_requests.editing = false;
    self.connection_notice = switch (result) {
        .answered => |answer| switch (answer) {
            .committed => switch (kind) {
                .add, .anthropic, .standard_openai => "Connection saved.",
                .edit => "Changes saved.",
                .remove => "Removal saved. Chats stay readable.",
            },
            .unchanged => "No changes to save.",
            .conflict => if (kind == .anthropic) "Name taken. Reopen Add connection to try again." else if (kind == .add) "That name is taken. Change the name and save again." else "Connection changed. Reopen it to edit.",
            .reserved => if (kind == .anthropic) "Name reserved. Reopen Add connection to try again." else "That name is taken. Change the name and save again.",
            .failed => "Could not save. Exit Rui for private key cleanup instructions.",
            .unconfirmed => "Save could not be confirmed. Review settings.",
        },
        .failed => "Could not save the connection.",
        .unconfirmed => "Save could not be confirmed. Review settings.",
    };
    if (result == .answered and result.answered == .committed) {
        if (kind == .remove) self.connection_info = null;
        self.askRestart();
    }
    const form = self.connection_editor orelse return;
    const refusal: ?Failure = switch (result) {
        .failed => |failure| if (failure.refusal) |refusal| refusal else .init(.settings_invalid, if (failure.cause == error.InvalidApiKey) "API key must be nonempty visible ASCII within the Host's key limit." else self.connection_notice.?),
        .answered => |answer| if (kind == .add and (answer == .conflict or answer == .reserved)) .init(.settings_invalid, self.connection_notice.?) else null,
        .unconfirmed => null,
    };
    if (result == .answered and (result.answered == .committed or result.answered == .unchanged) and form.committed()) return;
    if (refusal) |failure| form.reject(failure) else self.closeConnectionEditor();
}

fn openConnectionEditor(self: *Self, screen: @import("connection_form.zig").Screen) void {
    const backend = self.backend.?;
    const edit = backend.edit_connections.?;
    const caps = backend.caps(backend.context);
    std.debug.assert(self.connection_editor == null);
    self.connection_editor = ConnectionEditor.create(edit.allocator, screen, .{
        .context = self,
        .submit = submitConnection,
        .file = edit.file,
        .cancel = cancelConnection,
        .free = freeConnectionName,
        .check = if (edit.check != null) .{ .submit = submitConnectionCheck, .cancel = cancelConnectionCheck } else null,
    }, .{ .style = keys_panel.panel(caps).style, .failure = widget_style.of(caps, .{ .colour = .failure }), .unicode = caps.unicode }) catch {
        self.connection_notice = "Could not open the connection editor.";
        return;
    };
    self.connection_notice = null;
}

pub fn openingFile(self: *const Self) bool {
    const form = self.connection_editor orelse return false;
    return form.fileEdit() != null;
}

pub fn editFile(self: *Self) void {
    const config = self.connection_editor.?.fileEdit().?.config;
    const before = settingsDigest(config);
    self.fileEdited(before, runEditor(config) catch "Could not open the settings editor.");
}

fn fileEdited(self: *Self, before: ?u64, notice: ?[]const u8) void {
    const after = settingsDigest(self.connection_editor.?.fileEdit().?.config);
    self.reloadFile(notice);
    if (before == null or before != after) self.askRestart();
}

fn settingsDigest(config: ConnectionEditor.SettingsFile) ?u64 {
    const gpa = config.init.gpa;
    const path = host_settings.savedPath(config.init, gpa, config.store) catch return null;
    defer gpa.free(path);
    const bytes = std.Io.Dir.cwd().readFileAlloc(config.init.io, path, gpa, .unlimited) catch return null;
    defer @import("secret_value.zig").wipeAndFree(gpa, bytes, .of(u8), @returnAddress());
    return std.hash.Wyhash.hash(0, bytes);
}

fn reloadFile(self: *Self, notice: ?[]const u8) void {
    const form = self.connection_editor.?;
    const edit = form.fileEdit().?;
    const config = edit.config;
    const name = edit.name;
    form.showFile(notice);
    var failure: Failure = undefined;
    const saved = host_settings.inspectSavedConnections(config.init, config.store, &failure) catch return self.unloadedFile("Could not reload Host settings.");
    self.updateConnections(.{ .saved = saved });
    for (saved.slice()) |item| {
        if (!item.name.eql(name)) continue;
        var detail = host_settings.inspectSavedConnection(config.init, config.store, name, config.init.gpa, &failure) catch return self.unloadedFile("Could not reload the connection.");
        defer if (detail) |*read| read.deinit(config.init.gpa);
        self.closeConnectionEditor();
        self.connectionDetail(.{ .ticket = 0, .target = .{ .name = item.name, .label = item.label, .revision = item.revision } }, .{ .found = detail });
        if (self.connection_editor) |fresh| fresh.showFile(notice);
        return;
    }
    self.unloadedFile("Connection removed from Host settings.");
}

fn unloadedFile(self: *Self, words: []const u8) void {
    self.closeConnectionEditor();
    self.connection_notice = words;
}

fn runEditor(config: ConnectionEditor.SettingsFile) !?[]const u8 {
    const io = config.init.io;
    const executable = try @import("self_executable.zig").path(io);
    var child = try std.process.spawn(io, .{ .argv = &.{ executable, "host", "settings", "--edit", "--store", config.store } });
    defer child.kill(io);
    return if ((try child.wait(io)).success()) null else "The settings editor exited with an error.";
}

fn freeConnectionName(raw: *anyopaque, name: connection.Name) bool {
    const self: *Self = @ptrCast(@alignCast(raw));
    const saved = if (self.fetched.saved) |*snapshot| snapshot else return true;
    return saved.admitsNew(name);
}

fn closeConnectionEditor(self: *Self) void {
    if (self.connection_editor) |editor| editor.destroy(self.backend.?.edit_connections.?.allocator);
    self.connection_editor = null;
    self.connection_requests.close_editor = false;
}

fn submitConnection(raw: *anyopaque, request: *connection_edit_job.Request) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    const backend = self.backend.?;
    try backend.edit_connections.?.submit(backend.context, request);
    self.connection_requests.editing = true;
}

fn submitConnectionCheck(raw: *anyopaque, request: *connection_edit_job.Request) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    const backend = self.backend.?;
    const ticket = self.connection_requests.check_ticket +% 1;
    try backend.edit_connections.?.check.?.submit(backend.context, ticket, request);
    self.connection_requests.check_ticket = ticket;
    self.connection_requests.check = ticket;
}

fn cancelConnectionCheck(raw: *anyopaque) void {
    const self: *Self = @ptrCast(@alignCast(raw));
    const ticket = self.connection_requests.check orelse return;
    self.connection_requests.check = null;
    const backend = self.backend.?;
    backend.edit_connections.?.check.?.cancel(backend.context, ticket);
}

fn connectionDraftChecked(self: *Self, ticket: u64, result: anyerror!DraftCheckOutcome) bool {
    if (self.connection_requests.check != ticket) return false;
    self.connection_requests.check = null;
    const form = self.connection_editor orelse return false;
    if (result) |answer| {
        if (answer == .observed and answer.observed.count != 0) {
            form.observed(answer.observed);
            return true;
        }
    } else |_| {}
    form.checked(draftCheckWords(result));
    return true;
}

fn draftCheckWords(result: anyerror!DraftCheckOutcome) ?[]const u8 {
    const answer = result catch |err| return switch (err) {
        error.Cancelled => null,
        error.UnsupportedConnectionCheckScope, error.UnsupportedHostConfiguration => "Test needs a local Host with matching launch settings.",
        error.ConnectionSuperseded, error.ConnectionCheckScopeChanged => "Connection settings changed. Reopen the form to test again.",
        error.InvalidApiKey => "Enter a valid API key.",
        error.SettingsInvalid => "Review the connection settings and try again.",
        error.Timeout => "Connection test timed out. Try again.",
        else => "Could not test this connection. Try again.",
    };
    const observed = switch (answer) {
        .invalid => return "Review the connection settings and try again.",
        .credential_unavailable => return "Could not obtain a key from the selected source.",
        .observed => |observed| observed,
    };
    return @import("connection_form.zig").Check.listingWords(observed.listing);
}

fn cancelConnection(raw: *anyopaque) void {
    const self: *Self = @ptrCast(@alignCast(raw));
    self.connection_requests.close_editor = true;
}

const EditorAction = union(enum) { add: @import("sign_in.zig").Named, edit: host_settings.SavedConnection };

fn editorAction(self: *Self, action: EditorAction) void {
    const backend = self.backend orelse return;
    const edit = backend.edit_connections orelse return;
    if (self.connection_requests.editing or self.connection_requests.detail != null) return;
    if (action == .add) return self.openConnectionEditor(switch (action.add) {
        .custom => .add,
        .anthropic => .anthropic,
    });
    const saved = action.edit;
    const target: @import("connection_form.zig").Target = .{ .name = saved.name, .label = saved.label, .revision = saved.revision };
    self.connection_requests.detail_ticket +%= 1;
    const request: DetailRequest = .{ .ticket = self.connection_requests.detail_ticket, .target = target };
    edit.detail(backend.context, request) catch {
        self.connection_notice = "Could not open the connection editor.";
        return;
    };
    self.connection_requests.detail = request.ticket;
    self.connection_notice = null;
}

const SignOutStatus = chatgpt_plan_login.Ended.Status;

fn signOutWords(status: SignOutStatus, comptime name: []const u8) []const u8 {
    return switch (status) {
        .cleared => name ++ " cleared locally.",
        .absent => name ++ " was already signed out locally.",
        .unconfirmed => name ++ " revocation unconfirmed. Local sign-in cleared. Disconnect Rui in ChatGPT settings to end it there.",
        .unlocated => name ++ " local sign-in path unavailable.",
        .failed => name ++ " local sign-out failed. Try again.",
    };
}

const LocalSignOut = union(enum) {
    idle,
    pending: SignOutTarget,
    settled: Settlement,

    const Settlement = struct { target: SignOutTarget, status: SignOutStatus };
    const Event = union(enum) { requested: SignOutTarget, completed: Settlement };

    fn apply(self: *LocalSignOut, change: Event) bool {
        self.* = switch (change) {
            .requested => |target| if (self.* == .pending) return false else .{ .pending = target },
            .completed => |finished| if (self.* != .pending or self.pending != finished.target) return false else .{ .settled = finished },
        };
        return true;
    }

    fn note(target: SignOutTarget, status: SignOutStatus) []const u8 {
        return switch (target) {
            inline else => |method| signOutWords(status, method.provider().facts().sign_in_title.?),
        };
    }

    fn forRow(self: LocalSignOut, target: SignOutTarget) ?[]const u8 {
        return switch (self) {
            .idle => null,
            .pending => |pending| if (pending == target) pendingSignOut(target) else null,
            .settled => |settled| if (settled.target == target) note(target, settled.status) else null,
        };
    }
};

fn connectionSignedOut(self: *Self, target: SignOutTarget, result: anyerror!chatgpt_plan_login.Ended) bool {
    const status: SignOutStatus = if (result) |ended| ended.status() else |_| .failed;
    if (!self.local_sign_out.apply(.{ .completed = .{ .target = target, .status = status } })) return false;
    self.connection_notice = LocalSignOut.note(target, status);
    switch (status) {
        .cleared, .absent, .unconfirmed => self.credentialsChanged(),
        .failed, .unlocated => {},
    }
    return true;
}

const ConnectionInfo = struct {
    target: connections_cache.Target,
    confirm_sign_out: ?struct { target: SignOutTarget, panel: Panel = .{} } = null,
    panel: Panel = .{},
    fields: [field_count]Panel.Field = undefined,
    lines: [5][connections_panel.max_line]u8 = undefined,
    names: [2][@import("duration_text.zig").max_two_bytes]u8 = undefined,

    const field_count = 7;
    const Clocks = [field_count]?connections_panel.Line;

    fn nextClockFrame(info: *const ConnectionInfo, clocks: *const Clocks, width: u16) ?u64 {
        const room = Panel.valueEnd(width) -| info.panel.props.field_value_column;
        var earliest: ?u64 = null;
        for (clocks, 0..) |maybe, index| {
            const line = maybe orelse continue;
            const ms = line.next_ms orelse continue;
            if (line.clock_start >= room or info.panel.fieldRow(index) == null) continue;
            earliest = @min(earliest orelse ms, ms);
        }
        return earliest;
    }
};

fn infoActivate(raw: *anyopaque, ctx: *vxfw.EventContext, index: usize) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    const info = if (self.connection_info) |*opened| opened else return;
    const row = self.currentRow(info.target) orelse return;
    const action = index -| info.fields.len;
    if (info.target.signOut() != null and self.backend.?.sign_in != null and action == 1) {
        const target = self.offeredSignOut(info) orelse return;
        if (self.local_sign_out != .pending) try self.signIn(ctx, .{ .again = if (target == .browser) .browser else .device });
        return;
    }
    switch (action) {
        0 => if (row.loaded != null) if (self.backend) |backend| if (backend.check_connection) |check| check(backend.context, info.target.name().*),
        1, 2 => if (info.target.signOut() != null) {
            if (self.local_sign_out != .pending) {
                if (self.offeredSignOut(info)) |target| info.confirm_sign_out = .{ .target = target };
            }
        } else if (self.removable(info)) |saved| self.openConnectionEditor(.{ .remove = .{ .name = saved.name, .label = saved.label, .revision = saved.revision } }),
        else => {},
    }
}

fn confirmSignOut(raw: *anyopaque, _: *vxfw.EventContext, index: usize) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    const info = if (self.connection_info) |*opened| opened else return;
    const target = if (info.confirm_sign_out) |*confirm| confirm.target else return;
    info.confirm_sign_out = null;
    if (index != 1 or self.currentRow(info.target) == null or self.offeredSignOut(info) != target) return;
    const backend = self.backend orelse return;
    const submit = backend.sign_out orelse return;
    if (!self.local_sign_out.apply(.{ .requested = target })) return;
    submit(backend.context, target) catch |err| {
        _ = self.connectionSignedOut(target, err);
    };
}

fn drawSignOut(self: *Self, ctx: vxfw.DrawContext, panel: *Panel, target: SignOutTarget) std.mem.Allocator.Error!vxfw.Surface {
    const caps = self.backend.?.caps(self.backend.?.context);
    panel.present(.{
        .show_title = false,
        .top_rule = false,
        .action_gap = 1,
        .status = signOutScope(target),
        .unicode = caps.unicode,
        .style = keys_panel.panel(caps).style,
        .actions = &.{ "Cancel", "Sign out" },
        .on_activate = confirmSignOut,
        .userdata = self,
    });
    var surface = try panel.widget().draw(ctx);
    surface.widget = self.widget();
    return surface;
}

fn offeredSignOut(self: *const Self, info: *const ConnectionInfo) ?SignOutTarget {
    const target = info.target.signOut() orelse return null;
    const backend = self.backend orelse return null;
    if (backend.sign_out == null) return null;
    if (self.fetched.saved == null) return null;
    return target;
}

fn removable(self: *const Self, info: *const ConnectionInfo) ?host_settings.SavedConnection {
    const backend = self.backend orelse return null;
    if (backend.edit_connections == null or self.connection_requests.editing or self.connection_requests.detail != null or self.connection_editor != null) return null;
    return if (info.target == .saved) info.target.saved else null;
}

fn drawInfo(self: *Self, ctx: vxfw.DrawContext, info: *ConnectionInfo) std.mem.Allocator.Error!vxfw.Surface {
    const caps = if (self.backend) |backend| backend.caps(backend.context) else Caps{};
    const row = self.currentRow(info.target);
    const fact = if (row) |current| current.loaded else null;
    const check: ConnectionCheck = if (self.backend) |backend| if (backend.check_of) |check_of| check_of(backend.context, info.target.name().*) else .idle else .idle;
    const reading = if (fact) |found| found.usage else null;
    info.fields = .{
        .{ .label = "Kind", .value = if (fact) |found| found.label.slice() else "Unavailable", .selectable = false },
        .{ .label = "Account", .value = if (fact) |found| if (found.account) |*account| account.slice() else "" else "", .visible = fact != null and fact.?.account != null, .selectable = false },
        .{ .label = "", .value = "", .visible = false, .selectable = false },
        .{ .label = "", .value = "", .visible = false, .selectable = false },
        .{ .label = "", .value = "", .visible = false, .selectable = false },
        .{ .label = "", .value = "", .visible = false, .selectable = false },
        .{ .label = "Updated", .value = "", .visible = false, .selectable = false },
    };
    var clocks: ConnectionInfo.Clocks = @splat(null);
    if (reading) |shown| {
        const now = self.clock();
        var at: usize = 0;
        inline for (.{ shown.primary, shown.secondary }) |maybe| if (maybe) |window| {
            info.fields[2 + 2 * at] = .{ .label = connections_panel.windowName(&info.names[at], window), .value = connections_panel.windowLine(&info.lines[2 * at], window, caps.unicode), .selectable = false };
            if (connections_panel.resetLine(&info.lines[2 * at + 1], window, now)) |reset| {
                info.fields[3 + 2 * at] = .{ .label = "", .value = reset.text, .selectable = false };
                clocks[3 + 2 * at] = reset;
            }
            at += 1;
        };
        if (at > 0) {
            const updated = connections_panel.updatedLine(&info.lines[4], shown, now);
            info.fields[6].value = updated.text;
            clocks[6] = updated;
            info.fields[6].visible = true;
        }
    }
    const can_check = fact != null and self.backend != null and self.backend.?.check_connection != null and check != .checking;
    const offers_sign_out = row != null and self.offeredSignOut(info) != null;
    const again = offers_sign_out and self.backend.?.sign_in != null;
    const check_note = connections_panel.checkText(check, caps.unicode);
    const sign_out_note = if (info.target.signOut()) |target| self.local_sign_out.forRow(target) else null;
    const status = if (check_note != null and sign_out_note != null)
        try std.fmt.allocPrint(ctx.arena, "{s}\n{s}", .{ check_note.?, sign_out_note.? })
    else
        check_note orelse sign_out_note orelse self.connection_notice orelse "";
    const needs_room = for (info.fields) |field| {
        if (field.visible and ctx.stringWidth(field.value) > Panel.valueWidth(ctx.max.width.?)) break true;
    } else false;
    info.panel.present(.{
        .field_value_column = if (needs_room) 3 + "Account".len + 1 else Panel.value_column,
        .show_title = false,
        .top_rule = false,
        .action_gap = 1,
        .status = status,
        .unicode = caps.unicode,
        .style = keys_panel.panel(caps).style,
        .fields = &info.fields,
        .actions = if (again) &.{ "Check", "Sign in again", "Sign out" } else if (offers_sign_out) &.{ "Check", "Sign out" } else if (row != null and self.removable(info) != null) &.{ "Check", "Remove" } else &.{"Check"},
        .apart_last_action = true,
        .stacked_actions = again and ctx.max.width.? < 48,
        .idle_actions = (if (can_check) @as(u8, 0) else 1) | (if (offers_sign_out and self.local_sign_out == .pending) @as(u8, if (again) 6 else 2) else 0),
        .userdata = self,
        .on_activate = infoActivate,
    });
    var surface = try info.panel.widget().draw(ctx);
    self.connection_frames.dueAt(info.nextClockFrame(&clocks, surface.size.width));
    surface.widget = self.widget();
    return surface;
}

fn clickButton(raw: *anyopaque, ctx: *vxfw.EventContext, id: usize) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    try self.pressButton(ctx, @fromBackingInt(@intCast(id)));
}

fn event(raw: *anyopaque, ctx: *vxfw.EventContext, input: vxfw.Event) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (input != .tick and self.shown.open == .mcp) return self.mcp.event(ctx, input);
    if (self.model_choice.isActive() and !self.model_choice.validate()) {
        ctx.consumeAndRedraw();
        return;
    }
    if (input == .tick) {
        if (self.openingFile()) {
            ctx.quit = true;
            return;
        }
        if (self.shown.open == .mcp) self.mcp.refreshDue(ctx, self.clock());
        if (self.fetched.changed) {
            self.fetched.changed = false;
            ctx.redraw = true;
        }
        if (self.requests.view(self.capabilities()).pending) |origin| {
            if (self.backend != null) try self.applyDefaults(ctx, self.observeSave(origin.ticket));
            ctx.redraw = true;
        }
        if (self.readConnections()) ctx.redraw = true;
        if (self.shown.connectionsOpen()) {
            const now = self.clock();
            if (self.connection_frames.takeDue(now *| std.time.ms_per_s)) ctx.redraw = true;
            self.refreshStep(.{ .tick = now });
            if (!std.meta.eql(self.restartView(), self.drawn.restart)) ctx.redraw = true;
            if (self.fetched.facts) |snapshot| {
                var now_notes: [connection.max_served]Note = @splat(.{});
                const read = self.readNotes(snapshot.facts.slice(), &now_notes);
                for (read, self.drawn.notes[0..read.len]) |had, shown| {
                    if (!std.meta.eql(had, shown)) ctx.redraw = true;
                }
            }
        }
        return;
    }
    if (self.connection_editor) |editor| {
        editor.widget().handleEvent(ctx, input) catch {
            editor.reject(.init(.settings_invalid, "Could not queue the connection save. Try again."));
            return ctx.consumeAndRedraw();
        };
        if (self.connection_requests.close_editor) self.closeConnectionEditor();
        return;
    }
    if (self.connection_info) |*info| {
        const panel = if (info.confirm_sign_out) |*confirm| &confirm.panel else &info.panel;
        if (input == .key_press) if (@import("keypress.zig").named(input.key_press)) |name| {
            if (@import("tui_keys.zig").focus.get(name)) |direction| return panel.traverse(ctx, direction == .previous, @import("app_input.zig").tabNextValue);
        };
        try panel.widget().handleEvent(ctx, input);
        if (input == .key_press) ctx.consumeEvent();
        return;
    }
    if (self.shown.referenceOpen()) {
        if (self.shown.connectionsOpen() and input == .key_press) {
            const key = input.key_press;
            if (@import("keypress.zig").named(key)) |name| if (@import("tui_keys.zig").focus.get(name)) |direction| {
                self.shown.update(.{ .tabbed = .{ .reverse = direction == .previous, .count = std.enums.values(Button).len, .live = self.drawn.live } });
                return ctx.consumeAndRedraw();
            };
            if (@import("keypress.zig").isEnter(key)) {
                if (self.shown.button) |at| try self.pressButton(ctx, @fromBackingInt(@intCast(at))) else self.openConnection(self.shown.pickedEntry());
                return ctx.consumeAndRedraw();
            }
        }
        return self.reference_list.widget().handleEvent(ctx, input);
    }
    self.bind();
    if (!self.model_choice.isActive() and input == .key_press) {
        if (@import("keypress.zig").named(input.key_press)) |name| if (@import("tui_keys.zig").focus.get(name)) |direction| {
            return self.panel.traverse(ctx, direction == .previous, @import("app_input.zig").tabNextValue);
        };
    }
    try self.panel.widget().handleEvent(ctx, input);
}

fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *Self = @ptrCast(@alignCast(raw));
    switch (self.shownPage()) {
        .mcp => {
            self.retireFrame();
            const caps = if (self.backend) |b| b.caps(b.context) else Caps{};
            var surface = try self.mcp.draw(ctx, caps);
            surface.widget = self.widget();
            return surface;
        },
        .keys, .connections => {
            self.connection_frames.dueAt(null);
            self.panel.retireFrame();
            return self.drawReference(ctx);
        },
        else => self.retireFrame(),
    }
    if (self.connection_editor) |editor| {
        var surface = try editor.widget().draw(ctx);
        surface.widget = self.widget();
        return surface;
    }
    if (self.connection_info) |*info| {
        if (info.confirm_sign_out) |*confirm| return self.drawSignOut(ctx, &confirm.panel, confirm.target);
        return self.drawInfo(ctx, info);
    }
    const size = ctx.max.size();
    self.bindWidth(Panel.valueWidth(size.width));
    if (self.panel.listCursor(@backingInt(Row.effort)) != null) self.showEfforts();
    if (size.width == 0 or size.height == 0) return .empty(self.widget());
    const memory = if (self.backend) |backend| (if (backend.memory) |read| read(backend.context) else null) else null;
    const text = try @import("memory_text.zig").fit(ctx.arena, memory, self.panel.props.unicode, Panel.valueWidth(size.width));
    self.fields[@backingInt(Row.memory)].value = text;
    self.fields[@backingInt(Row.memory)].visible = text.len != 0 and !self.startupModelOpen();
    const surface = try self.panel.widget().draw(ctx);
    self.drawn_revision = self.stored.values.revision();
    const children = try ctx.arena.alloc(vxfw.SubSurface, 1);
    children[0] = .{ .origin = .{ .row = 0, .col = 0 }, .surface = surface };
    return .{ .widget = self.widget(), .size = surface.size, .buffer = &.{}, .children = children, .cursor = surface.cursor };
}

fn pickable(self: *Self) Panel.KeyList.Picked {
    return .{ .selected = self.shown.pickedEntry(), .on_pick = .{ .userdata = self, .picked = picked }, .on_open = if (self.shown.connectionsOpen()) .{ .userdata = self, .picked = openClicked } else null };
}

fn picked(raw: *anyopaque, entry: usize) void {
    const self: *Self = @ptrCast(@alignCast(raw));
    self.shown.update(.{ .picked = entry });
}

fn connectionRows(self: *const Self, entries: *[connection_projection.max_rows]connection_projection.Row) []const connection_projection.Row {
    const loaded = if (self.fetched.facts) |*snapshot| snapshot.facts.slice() else &.{};
    const saved = if (self.fetched.saved) |*snapshot| snapshot else null;
    return connection_projection.join(entries, saved, loaded);
}

fn drawReference(self: *Self, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const caps = if (self.backend) |backend| backend.caps(backend.context) else Caps{};
    const keys = keys_panel.panel(caps);
    if (!self.shown.connectionsOpen()) {
        self.reference_list.present(keys, self.pickable());
        var surface = try self.reference_list.widget().draw(ctx);
        surface.widget = self.widget();
        return surface;
    }
    const loaded = if (self.fetched.facts) |*snapshot| snapshot.facts.slice() else &.{};
    var entries: [connection_projection.max_rows]connection_projection.Row = undefined;
    const list = self.connectionRows(&entries);
    self.drawn.len = list.len;
    for (list, 0..) |row, index| self.drawn.targets[index] = .from(row);
    const live = self.liveButtons();
    self.drawn.live = live;
    const fields = if (list.len != 0 or self.fetched.facts != null or self.fetched.saved != null)
        self.connection_rows.build(list, self.readNotes(loaded, &self.drawn.notes), self.clock(), caps.unicode, ctx)
    else
        self.connection_rows.placeholder(&unavailable_rows);
    self.drawn.restart = self.restartView();
    const backend = self.backend;
    const offers_add = backend != null and (backend.?.sign_in != null or backend.?.edit_connections != null);
    const offers_restart = backend != null and backend.?.restart_host != null;
    const notice = if (self.connection_requests.detail != null)
        glyphs.text(caps.unicode, "Reading saved connection…")
    else if (self.connection_requests.editing)
        glyphs.text(caps.unicode, "Saving to Host settings…")
    else if (self.local_sign_out == .pending)
        pendingSignOut(self.local_sign_out.pending)
    else
        self.connection_notice orelse if (self.fetched.saved_unreadable) @as(?[]const u8, "Saved connections are unavailable.") else null;
    const shown_notice = notice orelse if (offers_add or offers_restart) @as(?[]const u8, "") else null;
    const all = self.connection_rows.withTail(fields, .{
        .add = offers_add,
        .restart = offers_restart,
        .host = self.hostLine(),
        .notice = shown_notice,
    }, caps.unicode);
    var add: [1]Panel.KeyList.Control = undefined;
    var restart: [1]Panel.KeyList.Control = undefined;
    var rows: [2]Panel.KeyList.ButtonRow = undefined;
    var count: usize = 0;
    if (self.connection_rows.add_row) |row| {
        rows[count] = .{ .row = row, .col = 1, .controls = controlsOf(&.{.add}, live, &add) };
        count += 1;
    }
    if (self.connection_rows.restart_row) |row| {
        rows[count] = .{ .row = row, .col = 1, .controls = controlsOf(&.{.restart}, live, &restart), .through = row + 1 };
        count += 1;
    }
    self.reference_list.present(.{
        .fields = all,
        .blocks = self.connection_rows.blocks(),
        .single_column = true,
        .style = keys.style,
        .strong = keys.strong,
        .attention = @import("widget_style.zig").of(caps, .{ .colour = .attention }),
        .buttons = if (count > 0) .{ .rows = rows[0..count], .focused = self.shown.button, .userdata = self, .pressed = clickButton } else null,
        .pin_last = shown_notice != null,
    }, self.pickable());
    var surface = try self.reference_list.widget().draw(ctx);
    if (surface.size.height != 0 and surface.size.width != 0) self.connection_frames.dueAt(self.connection_rows.nextClockFrame(&self.reference_list));
    surface.widget = self.widget();
    return surface;
}

const Fixture = struct {
    unicode: bool = true,
    background: ?view.Rgb = null,
    memory_value: ?view.Memory = null,
    read_calls: usize = 0,
    save_calls: usize = 0,
    values: preferences.Values = .{},
    save_status: SaveState = .idle,
    fail_read: bool = false,
    fail_save: bool = false,
    home: ?[]const u8 = null,
    upgrades: usize = 0,
    snapshot: ?ConnectionsSnapshot = null,
    connection_reads: usize = 0,
    connection_asks: usize = 0,
    checked: [4]?connection.Name = @splat(null),
    checked_count: usize = 0,
    sign_out_calls: usize = 0,
    sign_in_entry: ?@import("sign_in.zig").Entry = null,
    sign_out_target: ?SignOutTarget = null,
    fail_sign_out: bool = false,
    check_shown: ConnectionCheck = .idle,
    restarts: usize = 0,
    restart_shown: Restart = .{},
    requested_detail: ?DetailRequest = null,
    removed: ?struct { name: connection.Name, revision: host_settings.SavedRevision } = null,
    clock: u64 = 0,
    last_edit: ?preferences.Edit = null,
    model_menu: ?*const picker.Menu = null,
    startup_provider: ?connection.Name = null,
    startup_model: protocol.Bounded(capability.max_model_bytes) = .{},
    status: ?upgrade_status.Run = .{ .ended = .{ .how = .{ .up_to_date = .{ .schema = 60, .patch = 0 } }, .outcome = .unchanged } },
    release_shown: upgrade_status.Release = .{},
    update_asks: usize = 0,

    fn backend(self: *Fixture) Backend {
        return .{ .context = self, .read = read, .save = saveEdit, .save_state = saveState, .upgrade = upgrade, .upgrade_facts = upgradeFacts, .caps = caps, .memory = memory, .connections = connections, .ask_connections = askConnections, .check_connection = checkConnection, .check_of = checkOf, .restart_host = restartHost, .restart_of = restartOf, .seconds = seconds };
    }
    fn checkUpdates(raw: *anyopaque) void {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        self.update_asks += 1;
    }
    fn requestDetail(raw: *anyopaque, request: DetailRequest) !void {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        self.requested_detail = request;
    }
    fn removeConnection(raw: *anyopaque, request: *connection_edit_job.Request) !void {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        const change = request.change.?;
        if (change != .remove) return error.UnexpectedConnectionEdit;
        self.removed = .{ .name = request.name, .revision = change.remove };
        request.destroy(std.testing.allocator);
    }
    fn connections(raw: *anyopaque) ?ConnectionsSnapshot {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        self.connection_reads += 1;
        return self.snapshot;
    }
    fn askConnections(raw: *anyopaque) void {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        self.connection_asks += 1;
    }
    fn startSignIn(raw: *anyopaque, _: *vxfw.EventContext, entry: @import("sign_in.zig").Entry) !void {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        self.sign_in_entry = entry;
    }
    fn signOut(raw: *anyopaque, target: SignOutTarget) !void {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        self.sign_out_calls += 1;
        self.sign_out_target = target;
        if (self.fail_sign_out) return error.Busy;
    }
    fn checkConnection(raw: *anyopaque, name: connection.Name) void {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        if (self.checked_count < self.checked.len) self.checked[self.checked_count] = name;
        self.checked_count += 1;
    }
    fn restartHost(raw: *anyopaque) void {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        self.restarts += 1;
    }
    fn restartOf(raw: *anyopaque) Restart {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        return self.restart_shown;
    }
    fn checkOf(raw: *anyopaque, name: connection.Name) ConnectionCheck {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        return if (self.checked_count > 0 and self.checked[self.checked_count - 1].?.eql(name)) self.check_shown else .idle;
    }
    fn seconds(raw: *anyopaque) u64 {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        return self.clock;
    }
    fn read(raw: *anyopaque) !settings_read.Stored {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        self.read_calls += 1;
        if (self.fail_read) return error.AccessDenied;
        var local: provider_selection.Readinesses = .initFill(.missing);
        local.set(provider_route.nameOf(.codex), .configured);
        return .{ .values = self.values, .local = local };
    }
    fn saveEdit(raw: *anyopaque, edit: preferences.Edit) !void {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        self.save_calls += 1;
        if (self.fail_save) return error.AccessDenied;
        self.last_edit = edit;
        if (self.home) |home| {
            self.values = try preferences.update(home, edit, &.initFill(.configured));
            self.save_status = .saved;
        } else self.save_status = .pending;
    }
    fn readModels(raw: *anyopaque) ModelChoice.Snapshot {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        return .{ .menu = self.model_menu };
    }
    fn pickStartupModel(raw: *anyopaque, _: *vxfw.EventContext, provider_name: connection.Name, id: []const u8) !void {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        self.startup_provider = provider_name;
        try self.startup_model.set(id);
    }
    fn saveState(raw: *anyopaque) SaveState {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        return self.save_status;
    }
    fn upgrade(raw: *anyopaque) !void {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        self.upgrades += 1;
        self.status = .checking;
    }
    fn upgradeFacts(raw: *anyopaque) Upgrade {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        return .{ .run = self.status, .release = self.release_shown };
    }
    fn memory(raw: *anyopaque) ?view.Memory {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        return self.memory_value;
    }
    fn caps(raw: *anyopaque) Caps {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        return .{ .unicode = self.unicode, .background = self.background };
    }
};

fn press(page: *Self, ctx: *vxfw.EventContext, codepoint: u21) !void {
    try page.widget().handleEvent(ctx, .{ .key_press = .{ .codepoint = codepoint } });
}

fn escape(page: *Self) bool {
    const app_input = @import("app_input.zig");
    var state: app_input.State = .{ .layer = .settings };
    const effects = app_input.step(&state, .{ .settings = page.inputFacts(.{ .codepoint = vaxis.Key.escape }) }, .{ .key = .{ .intent = .escape } });
    if (effects.page == .back) page.back();
    return state.layer.settingsOpen();
}

fn tabTo(page: *Self, ctx: *vxfw.EventContext, button: Button) !void {
    for (0..2 * std.enums.values(Button).len + 2) |_| {
        if (page.shown.button == @as(?usize, @backingInt(button))) return;
        try press(page, ctx, vaxis.Key.tab);
    }
    return error.ButtonNotReached;
}

fn pageText(page: *Self, arena: std.mem.Allocator, width: u16, height: u16) ![]const u8 {
    return renderPageText(page, arena, width, height, .{});
}

fn renderPageText(page: *Self, arena: std.mem.Allocator, width: u16, height: u16, min: vxfw.Size) ![]const u8 {
    const surface = try page.widget().draw(.{ .arena = arena, .cell_arena = arena, .min = min, .max = .{ .width = width, .height = height }, .cell_size = .{} });
    var screen = try vaxis.Screen.init(arena, .{ .cols = width, .rows = height, .x_pixel = 0, .y_pixel = 0 });
    try surface.render(.{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = width, .height = height, .screen = &screen }, page.widget());
    var text: std.Io.Writer.Allocating = .init(arena);
    for (0..height) |row| {
        for (0..width) |col| try text.writer.writeAll(screen.readCell(@intCast(col), @intCast(row)).?.char.grapheme);
        try text.writer.writeByte('\n');
    }
    return text.written();
}

test "App settings choices submit typed edits and show saved values after the backend answers" {
    var fixture: Fixture = .{};
    var page: Self = .{ .backend = fixture.backend() };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    try page.refresh();
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expect(page.hasChoice());
    try press(&page, &ctx, vaxis.Key.down);
    const chosen_model = page.model_choice.menu.entries[page.model_choice.state.focus.selected().?].id;
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expect(!page.hasChoice());
    const model_edit = fixture.last_edit.?;
    try std.testing.expectEqualStrings("codex", model_edit.provider.set);
    try std.testing.expectEqualStrings(chosen_model, model_edit.model.set);
    try std.testing.expectEqual(.keep, model_edit.store);
    try std.testing.expectEqual(.keep, model_edit.reasoning_effort);
    try std.testing.expectEqual(@as(?bool, null), model_edit.notifications);
    try std.testing.expectEqual(@as(?Row, .model), page.requests.saving);
    page.bind();
    try std.testing.expectEqualStrings(" · saving", page.fields[@backingInt(Row.model)].tail.?);
    try fixture.values.model.set(chosen_model);
    try fixture.values.provider.set("codex");
    try page.widget().handleEvent(&ctx, .tick);
    try std.testing.expectEqual(@as(?Row, .model), page.requests.saving);
    try std.testing.expectEqualStrings(defaults.recommended_model, page.selection().?.model.?);
    try std.testing.expectEqualStrings("codex", fixture.last_edit.?.provider.set);
    try std.testing.expectEqualStrings(chosen_model, fixture.last_edit.?.model.set);
    fixture.save_status = .saved;
    try page.widget().handleEvent(&ctx, .tick);
    try std.testing.expectEqualStrings(chosen_model, page.selection().?.model.?);
    try std.testing.expectEqual(@as(?[]const u8, null), page.failures.get(.model));

    page.select(.effort);
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expectEqualStrings("model default", page.effort_choices.slice()[0]);
    for (page.effort_choices.slice()[1..]) |text| try std.testing.expect(capability.admitsReasoningEffort(capability.default_facts, null, page.selection().?.model.?, std.meta.stringToEnum(catalog.ReasoningEffort, text).?));
    try std.testing.expect(page.effort_choices.slice().len > 1);
    const chosen_effort = page.effort_choices.pick(1).choose.?;
    page.panel.cursor.point(1);
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expectEqual(chosen_effort, fixture.last_edit.?.reasoning_effort.set);
    try std.testing.expectEqual(@as(?catalog.ReasoningEffort, null), page.stored.values.reasoning_effort);
    fixture.values.reasoning_effort = chosen_effort;
    fixture.save_status = .saved;
    try page.widget().handleEvent(&ctx, .tick);
    try std.testing.expectEqual(chosen_effort, page.stored.values.reasoning_effort.?);
    try press(&page, &ctx, vaxis.Key.enter);
    page.panel.cursor.point(0);
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expectEqual(.clear, fixture.last_edit.?.reasoning_effort);
    try std.testing.expectEqual(.keep, fixture.last_edit.?.provider);
    try std.testing.expectEqual(.keep, fixture.last_edit.?.model);
    fixture.values.reasoning_effort = null;
    fixture.save_status = .saved;
    try page.widget().handleEvent(&ctx, .tick);

    page.select(.notifications);
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expectEqual(@as(?bool, false), fixture.last_edit.?.notifications);
    try std.testing.expect(page.stored.values.notifications);
    fixture.values.notifications = false;
    fixture.save_status = .saved;
    try page.widget().handleEvent(&ctx, .tick);
    try std.testing.expect(!page.stored.values.notifications);

    try std.testing.expectEqual(4, fixture.save_calls);
    try std.testing.expectEqual(9, fixture.read_calls);
    try std.testing.expectEqual(0, fixture.connection_asks);

    page.select(.version);
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expectEqual(@as(usize, 1), fixture.upgrades);
    page.bind();
    try std.testing.expectEqualStrings(" · checking for updates…", page.fields[@backingInt(Row.version)].tail.?);
}

test "App settings Enter and click toggle Notifications from a complete displayed value or a fresh read" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = path[0..try tmp.dir.realPath(std.testing.io, &path)];
    const Change = enum { none, saved, refreshed };
    const Frame = struct { width: u16, visible: bool, failure: bool = false };
    for ([_]bool{ true, false }) |initial| for ([_]Frame{
        .{ .width = 80, .visible = true },
        .{ .width = 21, .visible = false },
        .{ .width = 22, .visible = false },
        .{ .width = 23, .visible = initial },
        .{ .width = 24, .visible = true },
        .{ .width = 30, .visible = false, .failure = true },
        .{ .width = 40, .visible = true, .failure = true },
    }) |frame| for (std.enums.values(Change)) |change| for ([_]bool{ false, true }) |click| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        var fixture: Fixture = .{ .home = home, .values = .{ .notifications = initial } };
        var page: Self = .{ .backend = fixture.backend() };
        try page.show();
        if (!click) page.select(.notifications);
        if (frame.failure) page.failures.set(.notifications, " · couldn't save");
        const before = try pageText(&page, ctx.alloc, frame.width, 20);
        try std.testing.expect(std.mem.indexOf(u8, before, "Notifications") != null);
        const complete = if (initial) "Notifications   on" else "Notifications   off";
        try std.testing.expectEqual(frame.visible, std.mem.indexOf(u8, before, complete) != null);

        fixture.values = try preferences.update(home, .{
            .notifications = if (change == .none) initial else !initial,
            .permission_mode = .{ .set = .ask },
        }, &.initFill(.configured));
        const expected = if (frame.visible) !initial else !fixture.values.notifications;
        if (change == .refreshed) try page.refresh();
        if (click) {
            const row = page.panel.fieldRow(@backingInt(Row.notifications)).?;
            try page.widget().handleEvent(&ctx, .{ .mouse = .{ .row = @intCast(row), .col = 1, .button = .left, .type = .press, .mods = .{} } });
        } else try press(&page, &ctx, vaxis.Key.enter);

        try std.testing.expectEqualDeep(preferences.Edit{ .notifications = expected }, fixture.last_edit.?);
        const saved = try preferences.load(home);
        try std.testing.expectEqual(expected, saved.notifications);
        try std.testing.expectEqual(protocol.PermissionMode.ask, saved.permission_mode.?);
        const after = try pageText(&page, ctx.alloc, 80, 20);
        try std.testing.expect(std.mem.indexOf(u8, after, if (expected) "Notifications   on" else "Notifications   off") != null);
    };
}

test "App settings failures stay on the field and can recover" {
    var fixture: Fixture = .{};
    var page: Self = .{ .backend = fixture.backend() };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    try page.refresh();
    page.select(.notifications);
    fixture.fail_save = true;
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expectEqualStrings(" · couldn't save", page.failures.get(.notifications).?);
    try std.testing.expect(page.stored.values.notifications);
    fixture.fail_save = false;
    try press(&page, &ctx, vaxis.Key.enter);
    fixture.values.notifications = false;
    fixture.save_status = .failed;
    try page.widget().handleEvent(&ctx, .tick);
    try std.testing.expect(page.failures.get(.notifications) != null);
    try std.testing.expectEqualStrings(" · couldn't save", page.failures.get(.notifications).?);
    try std.testing.expect(!page.stored.values.notifications);
    try std.testing.expectEqual(@as(?Row, null), page.requests.saving);
    page.bind();
    try std.testing.expectEqualStrings(" · couldn't save", page.fields[@backingInt(Row.notifications)].tail.?);
    try page.widget().handleEvent(&ctx, .tick);
    try std.testing.expectEqualStrings(" · couldn't save", page.failures.get(.notifications).?);
    try press(&page, &ctx, vaxis.Key.enter);
    fixture.values.notifications = true;
    fixture.save_status = .saved;
    try page.widget().handleEvent(&ctx, .tick);
    try std.testing.expectEqual(@as(?[]const u8, null), page.failures.get(.notifications));
    fixture.fail_read = true;
    try page.refresh();
    try std.testing.expect(page.stored.failed);
    fixture.fail_read = false;
    try page.refresh();
    try std.testing.expect(!page.stored.failed);
}

test "App settings completion uses the backend outcome and reports read failures on the edited row" {
    for ([_]SaveState{ .saved, .failed }) |state| {
        for ([_]bool{ false, true }) |fail_read| {
            var fixture: Fixture = .{};
            var page: Self = .{ .backend = fixture.backend() };
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
            try page.refresh();
            page.select(.notifications);
            try press(&page, &ctx, vaxis.Key.enter);
            try std.testing.expectEqual(@as(?Row, .notifications), page.requests.saving);
            fixture.save_status = state;
            fixture.fail_read = fail_read;
            try page.widget().handleEvent(&ctx, .tick);
            try std.testing.expectEqual(@as(?Row, null), page.requests.saving);
            try page.widget().handleEvent(&ctx, .tick);
            try std.testing.expectEqual(1, fixture.save_calls);
            try std.testing.expectEqual(3, fixture.read_calls);
            try std.testing.expectEqual(0, fixture.connection_asks);
            try std.testing.expectEqual(fail_read, page.stored.failed);
            try std.testing.expect(page.stored.values.notifications);
            const failure: ?[]const u8 = if (state == .failed) " · couldn't save" else if (fail_read) " · couldn't read settings" else null;
            if (failure) |text| {
                try std.testing.expectEqualStrings(text, page.failures.get(.notifications).?);
                page.bind();
                try std.testing.expectEqualStrings(text, page.fields[@backingInt(Row.notifications)].tail.?);
            } else {
                try std.testing.expectEqual(@as(?[]const u8, null), page.failures.get(.notifications));
            }
        }
    }
}

test "App settings refuses a removed connection on model save before the next tick" {
    var fixture: Fixture = .{ .snapshot = .{
        .facts = protocol.connectionsOfRoutes(.{ .codex = .chatgpt_device, .openai = .unserved, .chatgpt = .unserved }),
        .now = 1,
    } };
    try fixture.values.provider.set("codex");
    var page: Self = .{ .backend = fixture.backend() };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    try page.refresh();
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expect(page.hasChoice());
    fixture.snapshot.?.facts = protocol.connectionsOfRoutes(.{ .codex = .unserved, .openai = .endpoint, .chatgpt = .unserved });
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expect(fixture.last_edit == null);
    const text = try pageText(&page, ctx.alloc, 100, 20);
    try std.testing.expect(std.mem.indexOf(u8, text, "Choose a connection") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "connection no longer served") != null);
}

test "startup model choice needs an edit or another row after a Settings tick loses a browsed ID" {
    const provider_name = connection.Name.parse("openai").?;
    const offers = [_]picker.Offer{.{ .provider = provider_name }};
    const before: picker.Menu = .{ .entries = &.{.{ .id = "old-a", .offers = &offers }} };
    const after: picker.Menu = .{ .entries = &.{.{ .id = "old-b", .offers = &offers }} };
    const overflow: [capability.max_model_bytes]u8 = @splat('v');
    const insert: vxfw.Event = .{ .key_press = .{ .codepoint = 'x', .text = "x" } };
    const unchanged = [_][]const vxfw.Event{
        &.{.{ .key_press = .{ .codepoint = 'u', .mods = .{ .alt = true } } }},
        &.{.{ .key_press = .{ .codepoint = vaxis.Key.right } }},
        &.{ .{ .key_press = .{ .codepoint = vaxis.Key.left } }, .{ .key_press = .{ .codepoint = vaxis.Key.right } } },
        &.{ .paste_start, .paste_end },
        &.{ .paste_start, insert, .{ .key_press = .{ .codepoint = 'v', .text = &overflow } }, .paste_end },
    };
    const Recovery = enum { edit, paste, select };
    for (unchanged) |events| for (std.enums.values(Recovery)) |recovery| {
        var fixture: Fixture = .{ .model_menu = &before };
        var backend = fixture.backend();
        backend.models = Fixture.readModels;
        backend.pick_startup_model = Fixture.pickStartupModel;
        var page: Self = .{ .backend = backend };
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        try page.refresh();
        page.openStartupModel(provider_name);
        _ = try pageText(&page, ctx.alloc, 72, 20);
        try page.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = 'o', .text = "old" } });
        _ = try pageText(&page, ctx.alloc, 72, 20);
        try press(&page, &ctx, vaxis.Key.tab);
        fixture.model_menu = &after;
        try page.widget().handleEvent(&ctx, .tick);
        _ = try pageText(&page, ctx.alloc, 72, 20);
        for (events) |input| try page.widget().handleEvent(&ctx, input);
        _ = try pageText(&page, ctx.alloc, 72, 20);
        try press(&page, &ctx, vaxis.Key.enter);
        try std.testing.expectEqualStrings("", fixture.startup_model.slice());
        try std.testing.expectEqualStrings("Choose model", page.edgeLabels().title);
        switch (recovery) {
            .edit => try page.widget().handleEvent(&ctx, insert),
            .paste => {
                try page.widget().handleEvent(&ctx, .paste_start);
                try page.widget().handleEvent(&ctx, insert);
                try page.widget().handleEvent(&ctx, .paste_end);
            },
            .select => try press(&page, &ctx, vaxis.Key.down),
        }
        try press(&page, &ctx, vaxis.Key.enter);
        try std.testing.expectEqualStrings(if (recovery == .select) "old-b" else "oldx", fixture.startup_model.slice());
    };
}

test "startup model choice survives a pending Settings save until a model edit succeeds" {
    const name = connection.Name.parse("openai").?;
    const menu: picker.Menu = .{ .entries = &.{.{
        .id = "local-offered",
        .offers = &.{.{ .provider = name }},
    }} };
    for ([_]Row{ .notifications, .model }) |row| for ([_]SaveState{ .saved, .failed }) |answer| for ([_]bool{ false, true }) |pick_row| {
        var fixture: Fixture = .{ .model_menu = &menu };
        try fixture.values.provider.set(name.slice());
        var backend = fixture.backend();
        backend.models = Fixture.readModels;
        backend.pick_startup_model = Fixture.pickStartupModel;
        var page: Self = .{ .backend = backend };
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        const draw_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 72, .height = 20 }, .cell_size = .{} };
        try page.refresh();
        page.select(row);
        try press(&page, &ctx, vaxis.Key.enter);
        if (row == .model) try press(&page, &ctx, vaxis.Key.enter);
        try std.testing.expectEqual(SaveState.pending, fixture.save_status);

        try page.refresh();
        page.openStartupModel(name);
        _ = try page.widget().draw(draw_ctx);
        for ("local") |char| try page.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = char, .text = &.{char} } });
        if (pick_row) try press(&page, &ctx, vaxis.Key.down);
        try page.widget().handleEvent(&ctx, .tick);
        try std.testing.expectEqualStrings("Choose model", page.edgeLabels().title);
        try std.testing.expectEqual(@as(?connection.Name, null), fixture.startup_provider);

        if (answer == .saved) switch (row) {
            .notifications => fixture.values.notifications = fixture.last_edit.?.notifications.?,
            .model => try fixture.values.model.set(fixture.last_edit.?.model.set),
            else => unreachable,
        };
        fixture.save_status = answer;
        try page.widget().handleEvent(&ctx, .tick);
        _ = try page.widget().draw(draw_ctx);
        if (row == .model and answer == .saved) {
            try std.testing.expectEqualStrings("Settings", page.edgeLabels().title);
            try std.testing.expectEqualStrings("local-offered", page.selection().?.model.?);
            try std.testing.expectEqual(@as(?connection.Name, null), fixture.startup_provider);
        } else {
            try std.testing.expectEqualStrings("Choose model", page.edgeLabels().title);
            try press(&page, &ctx, vaxis.Key.enter);
            try std.testing.expect(name.eql(fixture.startup_provider.?));
            try std.testing.expectEqualStrings(if (pick_row) "local-offered" else "local", fixture.startup_model.slice());
        }
        try std.testing.expectEqual(@as(?Row, null), page.requests.saving);
        if (answer == .failed) try std.testing.expectEqualStrings(" · couldn't save", page.failures.get(row).?);
    };
}

test "App settings and nested Keys share Composer input lines and preserve the draft" {
    var fixture: Fixture = .{};
    var page: Self = .{ .backend = fixture.backend() };
    try page.refresh();
    var bytes = "retained draft".*;
    var editor: @import("DraftEditor.zig") = .initText(&bytes, &bytes, 4);
    var input: @import("InputArea.zig") = .{
        .composer = .{ .editor = &editor, .caret = false },
        .panel = .{ .full = page.widget() },
        .status = null,
    };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]vxfw.Size{ .{ .width = 140, .height = 40 }, .{ .width = 46, .height = 30 } }) |size| {
        for ([_]bool{ false, true }) |keys| {
            page.shown = .{ .open = if (keys) .keys else null };
            const shown = try input.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = size.width, .height = size.height }, .cell_size = .{} });
            const composer = shown.children[0].surface;
            try std.testing.expect(composer.widget.eql(input.composer.widget()));
            try std.testing.expectEqual(@as(i17, 1), composer.children[0].origin.row);
            try std.testing.expectEqual(@as(i17, 2), composer.children[0].origin.col);
            try std.testing.expect(composer.children[0].surface.widget.eql(page.widget()));
            try std.testing.expectEqualStrings("╭", composer.readCell(0, 0).char.grapheme);
            try std.testing.expectEqualStrings("─", composer.readCell(1, 0).char.grapheme);
            try std.testing.expectEqualStrings("╰", composer.readCell(0, composer.size.height - 1).char.grapheme);
            try std.testing.expectEqualStrings("─", composer.readCell(1, composer.size.height - 1).char.grapheme);
            try std.testing.expectEqualStrings("r", composer.readCell(2, composer.size.height - 2).char.grapheme);
            try std.testing.expectEqualStrings("retained draft", editor.text());
            try std.testing.expectEqual(@as(usize, 4), editor.cursor());
        }
    }
}

test "opening Settings asks for an update check, and the Version row says what the release read found" {
    var fixture: Fixture = .{ .status = null };
    var backend = fixture.backend();
    backend.check_updates = Fixture.checkUpdates;
    var page: Self = .{ .backend = backend, .version = "0.60.0" };
    try page.show();
    try std.testing.expectEqual(@as(usize, 1), fixture.update_asks);
    try page.refresh();
    try std.testing.expectEqual(@as(usize, 1), fixture.update_asks);
    const cases = [_]struct { upgrade_status.Release, ?[]const u8 }{
        .{ .{}, null },
        .{ .{ .reading = true }, " · checking for updates…" },
        .{ .{ .latest = .current }, " · up to date" },
        .{ .{ .latest = .{ .newer = .{ .schema = 61, .patch = 0 } } }, " · update to 0.61.0" },
        .{ .{ .latest = .failed }, " · couldn't check for updates" },
    };
    for (cases) |case| {
        fixture.release_shown = case[0];
        page.bind();
        const shown = page.fields[@backingInt(Row.version)].tail;
        if (case[1]) |words| try std.testing.expectEqualStrings(words, shown.?) else try std.testing.expectEqual(null, shown);
    }
}

test "Settings Version distinguishes the running client from a different installed version" {
    const installed: upgrade_status.Version = .{ .schema = 191, .patch = 0 };
    var fixture: Fixture = .{};
    var page: Self = .{ .backend = fixture.backend(), .version = "0.190.10000" };
    const cases = [_]struct { upgrade_status.Ended, upgrade_status.Outcome, []const u8 }{
        .{ .{ .up_to_date = installed }, .compatible, " running · 0.191.0 installed · reopen" },
        .{ .{ .upgraded = .{ .version = installed, .restarted = true } }, .compatible, " running · upgraded to 0.191.0 · reopen" },
        .{ .{ .superseded = installed }, .compatible, " running · 0.191.0 installed · reopen" },
        .{ .{ .incompatible = installed }, .incompatible, " · 0.191.0 installed · restart needed" },
    };
    for (cases) |case| {
        fixture.status = .{ .ended = .{ .how = case[0], .outcome = case[1] } };
        try std.testing.expectEqualStrings("0.190.10000", page.value(.version, null));
        page.bind();
        try std.testing.expectEqualStrings(case[2], page.fields[@backingInt(Row.version)].tail.?);
    }
}

test "Settings Version distinguishes both releases in a narrow panel" {
    const installed: upgrade_status.Version = .{ .schema = 191, .patch = 10001 };
    var fixture: Fixture = .{};
    var page: Self = .{ .backend = fixture.backend(), .version = "0.190.10000" };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]bool{ false, true }) |unicode| for ([_]upgrade_status.Ended{
        .{ .up_to_date = installed },
        .{ .upgraded = .{ .version = installed, .restarted = true } },
        .{ .superseded = installed },
        .{ .incompatible = installed },
    }) |ending| {
        fixture.unicode = unicode;
        fixture.status = .{ .ended = .{ .how = ending, .outcome = if (ending == .incompatible) .incompatible else .compatible } };
        const surface = try page.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 46, .height = 20 }, .cell_size = .{} });
        const body = surface.children[0].surface;
        var text: std.Io.Writer.Allocating = .init(arena.allocator());
        for (0..body.size.height) |y| {
            for (0..body.size.width) |x| try text.writer.writeAll(body.readCell(@intCast(x), @intCast(y)).char.grapheme);
            try text.writer.writeByte('\n');
        }
        try std.testing.expect(std.mem.indexOf(u8, text.written(), "Version         0.190.10000") != null);
        try std.testing.expect(std.mem.indexOf(u8, text.written(), if (ending == .incompatible) "restart" else "0.191.10001") != null);
        _ = arena.reset(.retain_capacity);
    };
}

test "App settings page text and ground at 99x20 and 46x20" {
    var fixture: Fixture = .{};
    const release_version = "0.60.0";
    var page: Self = .{ .backend = fixture.backend(), .version = release_version };
    try page.refresh();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]u16{ 99, 46 }) |width| {
        const surface = try page.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 20 }, .cell_size = .{} });
        var screen = try vaxis.Screen.init(arena.allocator(), .{ .cols = width, .rows = 20, .x_pixel = 0, .y_pixel = 0 });
        try surface.render(.{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = width, .height = 20, .screen = &screen }, page.widget());
        var dump: std.Io.Writer.Allocating = .init(arena.allocator());
        for (0..20) |row| {
            var line: std.Io.Writer.Allocating = .init(arena.allocator());
            for (0..width) |col| try line.writer.writeAll(screen.readCell(@intCast(col), @intCast(row)).?.char.grapheme);
            try dump.writer.writeAll(std.mem.trimEnd(u8, line.written(), " "));
            try dump.writer.writeByte('\n');
        }
        const text = dump.written();
        const model_row = try std.fmt.allocPrint(arena.allocator(), "   Model           {s}", .{defaults.recommended_model});
        try std.testing.expect(std.mem.indexOf(u8, text, model_row) != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "   Effort          low") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "   Permissions     run without asking") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "   Notifications   on") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "   Sign-in") == null);
        try std.testing.expect(std.ascii.findIgnoreCase(text, "codex") == null);
        try std.testing.expect(std.mem.indexOf(u8, text, "   Version         0.60.0 · up to date") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "Rui") != null);
        const ground = widget_style.of(.{}, .{});
        try std.testing.expectEqual(ground.bg, screen.readCell(0, surface.size.height - 1).?.style.bg);
        try std.testing.expectEqual(widget_style.of(.{}, .{ .background = .selection }).bg, screen.readCell(0, 1).?.style.bg);
    }
}

test "App settings model and effort choices reflect saved values without assuming a provider" {
    var fixture: Fixture = .{};
    try fixture.values.provider.set("openai");
    var page: Self = .{ .backend = fixture.backend() };
    try page.refresh();
    page.bind();
    try std.testing.expectEqualStrings("Choose a model", page.fields[@backingInt(Row.model)].value);
    try std.testing.expectEqual(null, page.modelTarget());
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    page.select(.model);
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expect(page.hasChoice());
    page.cancelChoice();
    try fixture.values.provider.set("legacy");
    try page.refresh();
    page.bind();
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expect(!page.hasChoice());
    try std.testing.expectEqualStrings(" · models unavailable", page.failures.get(.model).?);
    for (capability.default_facts) |entry| if (!entry.efforts.contains(.max)) {
        try fixture.values.model.set(entry.id);
        break;
    };
    fixture.values.reasoning_effort = .max;
    page.select(.effort);
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expectEqualStrings("max", page.effort_choices.slice()[page.panel.cursor.choice.?.list.current.one.?]);
    page.cancelChoice();
    try fixture.values.provider.set("openai");
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expectEqual(@as(?usize, null), page.panel.cursor.choice.?.list.current.one);
    page.cancelChoice();
}

test "App settings Effort takes the revision of the last displayed choice list across a route refresh" {
    for ([_]bool{ false, true }) |changed| {
        var fixture: Fixture = .{ .values = .{ .defaults_revision = 71 } };
        var page: Self = .{ .backend = fixture.backend() };
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        try page.refresh();
        page.select(.effort);
        try press(&page, &ctx, vaxis.Key.enter);
        _ = try pageText(&page, ctx.alloc, 100, 30);
        fixture.values.defaults_revision = 72;
        if (changed) fixture.values.reasoning_effort = .high;
        page.updateConnections(.routes_changed);
        _ = try pageText(&page, ctx.alloc, 100, 30);
        try press(&page, &ctx, vaxis.Key.enter);
        const effort = fixture.last_edit.?.reasoning_effort;
        if (changed) try std.testing.expectEqual(.high, effort.set) else try std.testing.expectEqual(.clear, effort);
        try std.testing.expectEqual(@as(u64, if (changed) 72 else 71), page.requests.view(page.capabilities()).pending.?.revision);
    }
}

test "App settings refresh invalidates choices tied to the old saved snapshot" {
    var fixture: Fixture = .{};
    var page: Self = .{ .backend = fixture.backend() };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    try page.refresh();
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expect(page.hasChoice());
    try fixture.values.provider.set("legacy");
    try page.refresh();
    try std.testing.expect(!page.hasChoice());
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expect(!page.hasChoice());
    try fixture.values.provider.set("codex");
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expect(page.hasChoice());
    fixture.fail_read = true;
    try page.refresh();
    try std.testing.expect(!page.hasChoice());
    try std.testing.expect(page.stored.failed);
    try std.testing.expectEqual(@as(?preferences.Edit, null), fixture.last_edit);
}

test "App settings Permissions choices save both modes and display the saved words" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = home_buffer[0..try tmp.dir.realPath(std.testing.io, &home_buffer)];
    var fixture: Fixture = .{ .home = home };
    var page: Self = .{ .backend = fixture.backend() };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    try page.refresh();
    page.bind();
    try std.testing.expectEqualStrings("Permissions", page.fields[@backingInt(Row.permissions)].label);
    try std.testing.expectEqualStrings(setting_words.permission(std.meta.stringToEnum(protocol.PermissionMode, defaults.permission_mode).?), page.fields[@backingInt(Row.permissions)].value);
    page.select(.permissions);
    for ([_]protocol.PermissionMode{ .ask, .bypass }) |mode| {
        try press(&page, &ctx, vaxis.Key.enter);
        try std.testing.expect(page.hasChoice());
        try std.testing.expectEqual(@as(?usize, if (page.permissionMode() == .bypass) 0 else 1), page.panel.cursor.choice.?.list.current.one);
        try std.testing.expectEqualStrings("run without asking", page.panel.cursor.choice.?.list.labels[0]);
        try std.testing.expectEqualStrings("ask first", page.panel.cursor.choice.?.list.labels[1]);
        page.panel.cursor.point(if (mode == .bypass) 0 else 1);
        try press(&page, &ctx, vaxis.Key.enter);
        try std.testing.expect(!page.hasChoice());
        try std.testing.expectEqual(mode, fixture.last_edit.?.permission_mode.set);
        try std.testing.expectEqual(.keep, fixture.last_edit.?.model);
        try std.testing.expectEqual(.keep, fixture.last_edit.?.reasoning_effort);
        try std.testing.expectEqual(mode, (try preferences.load(home)).permission_mode.?);
        page.bind();
        try std.testing.expectEqualStrings(if (mode == .bypass) "run without asking" else "ask first", page.fields[@backingInt(Row.permissions)].value);
        try std.testing.expectEqual(@as(?Row, null), page.requests.saving);
    }
}

test "App settings Model shares the provider list at full width and preserves matches on filtering" {
    const List = struct {
        const entries = [_]picker.Entry{
            .{ .id = "future-chat", .offers = &.{.{ .provider = provider_route.nameOf(.codex) }} },
            .{ .id = "api-only", .offers = &.{.{ .provider = provider_route.nameOf(.openai) }} },
            .{ .id = "text-embedding-3-small", .offers = &.{.{ .provider = provider_route.nameOf(.codex), .known = true, .catalogued = true, .chat = false }} },
        };
        const menu: picker.Menu = .{ .entries = &entries };
        fn models(_: *anyopaque) ModelChoice.Snapshot {
            return .{ .menu = &menu };
        }
    };
    var fixture: Fixture = .{};
    var backend = fixture.backend();
    backend.models = List.models;
    var page: Self = .{ .backend = backend };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    try page.refresh();
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expect(page.hasChoice());
    for ([_]u16{ 99, 46 }) |width| {
        const drawn = try page.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 20 }, .cell_size = .{} });
        const parts = drawn.children[0].surface.children;
        const choice = parts[parts.len - 1];
        try std.testing.expectEqual(@as(i17, 0), choice.origin.col);
        try std.testing.expectEqual(width, choice.surface.size.width);
        try std.testing.expectEqual(@as(u16, 1), choice.surface.size.height);
        try std.testing.expectEqualStrings(" ", choice.surface.readCell(2, 0).char.grapheme);
        try std.testing.expectEqual(@as(usize, 1), page.model_choice.hits.len);
        try std.testing.expectEqual(@as(u16, 19), drawn.cursor.?.col);
        try std.testing.expectEqual(@as(u16, 1), drawn.cursor.?.row);
        try std.testing.expectEqualStrings("E", drawn.children[0].surface.readCell(3, 3).char.grapheme);
        try std.testing.expectEqualStrings(" ", drawn.children[0].surface.readCell(19, 1).char.grapheme);
    }
    try page.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = 'f', .text = "future" } });
    try page.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = 'z', .text = "zzzz" } });
    try std.testing.expect(page.model_choice.state.no_match);
    try std.testing.expectEqualStrings("future", page.model_choice.editor.text());
    for ([_]u16{ 99, 46 }) |width| {
        const drawn = try page.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 20 }, .cell_size = .{} });
        var screen = try vaxis.Screen.init(arena.allocator(), .{ .cols = width, .rows = 20, .x_pixel = 0, .y_pixel = 0 });
        try drawn.render(.{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = width, .height = 20, .screen = &screen }, page.widget());
        try std.testing.expect(screen.cursor_vis);
        try std.testing.expectEqual(@as(u16, 25), screen.cursor.col);
        try std.testing.expectEqual(@as(u16, 1), screen.cursor.row);
        try std.testing.expectEqualStrings("f", screen.readCell(19, 1).?.char.grapheme);
    }
    page.cancelChoice();
    try std.testing.expectEqual(@as(?preferences.Edit, null), fixture.last_edit);
    fixture.values.defaults_revision = 71;
    try press(&page, &ctx, vaxis.Key.enter);
    fixture.values.defaults_revision = 72;
    try fixture.values.provider.set("openai");
    page.updateConnections(.routes_changed);
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expectEqualStrings("future-chat", fixture.last_edit.?.model.set);
    try std.testing.expectEqualStrings("codex", fixture.last_edit.?.provider.set);
    try std.testing.expectEqual(71, page.requests.view(page.capabilities()).pending.?.revision);
}

test "App settings shared ASCII capability reaches the panel and model choice tails" {
    const Check = struct {
        fn ascii(surface: vxfw.Surface) !void {
            for (surface.buffer) |cell| for (cell.char.grapheme) |byte| try std.testing.expect(byte < 0x80);
            for (surface.children) |child| try ascii(child.surface);
        }
    };
    var fixture: Fixture = .{ .unicode = false };
    var page: Self = .{ .backend = fixture.backend(), .version = "unreleased" };
    try page.refresh();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    for ([_]u16{ 46, 99 }) |width| {
        for (0..4) |state| {
            page.cancelChoice();
            if (state == 1) {
                page.select(.permissions);
                try press(&page, &ctx, vaxis.Key.enter);
            } else if (state >= 2) {
                page.select(.model);
                try press(&page, &ctx, vaxis.Key.enter);
                page.model_choice.state.no_match = state == 3;
            }
            fixture.status = .checking;
            page.failures.set(.notifications, " · couldn't save");
            const surface = try page.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 20 }, .cell_size = .{} });
            try Check.ascii(surface);
            try std.testing.expect(!page.panel.props.unicode and !page.model_choice.props.unicode);
        }
    }
}

test "App settings mouse hover and click use the same field choices as Enter" {
    for ([_]protocol.PermissionMode{ .ask, .bypass }) |initial| {
        var fixture: Fixture = .{ .values = .{ .permission_mode = initial } };
        var page: Self = .{ .backend = fixture.backend() };
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const draw_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 60, .height = 12 }, .cell_size = .{} };
        var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        try page.refresh();
        _ = try page.widget().draw(draw_ctx);
        try page.widget().handleEvent(&events, .mouse_enter);
        const permissions_row = 1 + @backingInt(Row.permissions);
        var mouse: vaxis.Mouse = .{ .col = 1, .row = permissions_row, .button = .none, .type = .motion, .mods = .{} };
        try page.widget().handleEvent(&events, .{ .mouse = mouse });
        var surface = try page.widget().draw(draw_ctx);
        try std.testing.expectEqual(page.panel.style().hover.bg, surface.children[0].surface.readCell(1, permissions_row).style.bg);
        try std.testing.expectEqual(page.panel.style().selection.bg, surface.children[0].surface.readCell(1, 1).style.bg);
        try std.testing.expectEqual(@as(usize, 0), page.panel.cursor.selected);
        try std.testing.expectEqual(@as(?preferences.Edit, null), fixture.last_edit);
        try page.widget().handleEvent(&events, .mouse_leave);
        surface = try page.widget().draw(draw_ctx);
        try std.testing.expectEqual(page.panel.style().ground.bg, surface.children[0].surface.readCell(1, permissions_row).style.bg);
        mouse.button = .left;
        mouse.type = .press;
        try page.widget().handleEvent(&events, .{ .mouse = mouse });
        try std.testing.expectEqual(@as(usize, @backingInt(Row.permissions)), page.panel.cursor.choice.?.field);
        const selected = page.panel.cursor.choice.?.selected;
        const next: protocol.PermissionMode = if (initial == .ask) .bypass else .ask;
        const choice_row: u16 = permissions_row + 1 + @as(u16, if (next == .bypass) 0 else 1);
        _ = try page.widget().draw(draw_ctx);
        mouse.row = @intCast(choice_row);
        mouse.button = .none;
        mouse.type = .motion;
        try page.widget().handleEvent(&events, .mouse_enter);
        try page.widget().handleEvent(&events, .{ .mouse = mouse });
        surface = try page.widget().draw(draw_ctx);
        try std.testing.expectEqual(page.panel.style().hover.bg, surface.children[0].surface.readCell(1, choice_row).style.bg);
        try std.testing.expectEqual(selected, page.panel.cursor.choice.?.selected);
        mouse.button = .left;
        mouse.type = .press;
        try page.widget().handleEvent(&events, .{ .mouse = mouse });
        try std.testing.expectEqual(next, fixture.last_edit.?.permission_mode.set);
        try std.testing.expect(!page.hasChoice());
        try page.widget().handleEvent(&events, .mouse_leave);
    }
}

test "App settings: a second click on a row whose list is open closes it without an edit, and a third opens it again" {
    var fixture: Fixture = .{ .values = .{ .permission_mode = .ask } };
    var page: Self = .{ .backend = fixture.backend() };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const draw_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 60, .height = 12 }, .cell_size = .{} };
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    try page.refresh();
    const click: vxfw.Event = .{ .mouse = .{ .col = 1, .row = 1 + @backingInt(Row.permissions), .button = .left, .type = .press, .mods = .{} } };
    for ([_]bool{ true, false, true }) |open| {
        _ = try page.widget().draw(draw_ctx);
        try page.widget().handleEvent(&events, click);
        try std.testing.expectEqual(open, page.hasChoice());
        try std.testing.expectEqual(@as(usize, @backingInt(Row.permissions)), page.panel.cursor.selected);
    }
    try std.testing.expectEqual(@as(?preferences.Edit, null), fixture.last_edit);
}

test "App settings Profiling applies explicit choices locally without saving chat defaults" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = path[0..try tmp.dir.realPath(std.testing.io, &path)];
    var fixture: Fixture = .{};
    var backend = fixture.backend();
    backend.profiling = .{ .io = std.testing.io, .home = home };
    var page: Self = .{ .backend = backend };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    try page.show();
    page.select(.profiling);
    try std.testing.expect(std.mem.startsWith(u8, page.value(.profiling, null), "Off ·"));
    var changes: profile.Changes = .{};
    try profile.setMode(std.testing.io, home, .timings_memory, &changes);
    const modes = [_]profile.Mode{ .timings_memory, .timings, .off, .timings, .timings_memory };
    for (modes[0 .. modes.len - 1], modes[1..]) |before, after| {
        try press(&page, &ctx, vaxis.Key.enter);
        const choice = page.panel.cursor.choice.?;
        try std.testing.expectEqual(@as(usize, @backingInt(before)), choice.selected);
        try std.testing.expectEqualStrings("Off", choice.list.labels[0]);
        try std.testing.expectEqualStrings("Timings", choice.list.labels[1]);
        try std.testing.expectEqualStrings("Timings + memory", choice.list.labels[2]);
        try std.testing.expect(std.mem.startsWith(u8, page.value(.profiling, null), choice.list.labels[choice.selected]));
        try press(&page, &ctx, if (@backingInt(after) > @backingInt(before)) vaxis.Key.down else vaxis.Key.up);
        try press(&page, &ctx, vaxis.Key.enter);
        try std.testing.expect(!page.hasChoice());
        try std.testing.expectEqual(after, (try profile.status(std.testing.io, home, arena.allocator())).mode());
        const prefix: []const u8 = switch (after) {
            .off => "Off ·",
            .timings => "Timings (",
            .timings_memory => "Timings + memory (",
        };
        try std.testing.expect(std.mem.startsWith(u8, page.value(.profiling, null), prefix));
        try std.testing.expectEqual(0, fixture.save_calls);
    }
}

test "App settings Profiling shows the committed disable and stops the local writer when memory is refused" {
    if (!@import("os").supported) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = path[0..try tmp.dir.realPath(io, &path)];
    var fixture: Fixture = .{};
    var backend = fixture.backend();
    backend.profiling = .{ .io = io, .home = home };
    var page: Self = .{ .backend = backend };
    try profile.start(io, home);
    defer profile.stop();
    page.setProfile(.timings_memory);
    try std.testing.expect(profile.enabled());
    const side = try tmp.dir.openFile(io, ".rui-profile/memory.bin", .{ .mode = .read_write });
    defer side.close(io);
    try side.setPermissions(io, .fromMode(0o640));
    page.setProfile(.off);
    try std.testing.expect(!profile.enabled());
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_]u16{ 46, 80 }) |width| {
        const rendered = try pageText(&page, arena.allocator(), width, 20);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "Profiling error Off Time saved Mem same") != null);
    }
    try side.setPermissions(io, .fromMode(0o600));
    page.readProfile();
    try std.testing.expectEqual(profile.Mode.off, page.profile_mode.?);
    try std.testing.expectEqual(0, fixture.save_calls);
}

test "App settings Keys, Connections and MCP servers are last and Keys opens by Enter or click without a backend" {
    try std.testing.expectEqual(row_count - 3, @as(usize, @backingInt(Row.keys)));
    try std.testing.expectEqual(row_count - 2, @as(usize, @backingInt(Row.connections)));
    try std.testing.expectEqual(row_count - 1, @as(usize, @backingInt(Row.mcp)));
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]u16{ 140, 46 }) |width| for ([_]bool{ false, true }) |click| {
        var page: Self = .{};
        try page.refresh();
        page.bind();
        try std.testing.expectEqualStrings("Keys", page.fields[@backingInt(Row.keys)].label);
        try std.testing.expectEqualStrings("", page.fields[@backingInt(Row.keys)].value);
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        if (click) {
            _ = try page.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 20 }, .cell_size = .{} });
            try page.widget().handleEvent(&ctx, .{ .mouse = .{ .button = .left, .type = .press, .row = @intCast(page.panel.fieldRow(@backingInt(Row.keys)).?), .col = 4, .mods = .{} } });
        } else {
            page.select(.keys);
            try press(&page, &ctx, vaxis.Key.enter);
        }
        try std.testing.expect(page.shown.referenceOpen());
        try std.testing.expect(ctx.consume_event);
        const drawn = try page.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 20 }, .cell_size = .{} });
        try std.testing.expectEqualStrings("e", drawn.readCell(1, 0).char.grapheme);
        try std.testing.expect(drawn.widget.eql(page.widget()));
        try press(&page, &ctx, vaxis.Key.enter);
        try std.testing.expect(page.shown.referenceOpen());
        try std.testing.expect(page.requests.saving == null);
    };
}

test "App settings Memory fits the drawable value width at every boundary" {
    var fixture: Fixture = .{ .memory_value = .{ .rui = 38 * view.mib, .tools = 120 * view.mib } };
    var page: Self = .{ .backend = fixture.backend(), .version = "unreleased" };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try page.refresh();
    for ([_]struct { width: u16, expected: ?[]const u8 }{
        .{ .width = 46, .expected = "Memory          rui 38 MB · tools 120 MB" },
        .{ .width = 45, .expected = "Memory          rui 38 MB · tools 120 MB" },
        .{ .width = 44, .expected = "Memory          rui 38 MB" },
        .{ .width = 43, .expected = "Memory          rui 38 MB" },
        .{ .width = 40, .expected = "Memory          rui 38 MB" },
        .{ .width = 30, .expected = "Memory          rui 38 MB" },
        .{ .width = 29, .expected = null },
        .{ .width = 19, .expected = null },
        .{ .width = 1, .expected = null },
    }) |case| {
        const surface = try page.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = case.width, .height = 20 }, .cell_size = .{} });
        const body = surface.children[0].surface;
        var text: std.Io.Writer.Allocating = .init(arena.allocator());
        for (0..body.size.height) |y| {
            for (0..body.size.width) |x| try text.writer.writeAll(body.readCell(@intCast(x), @intCast(y)).char.grapheme);
            try text.writer.writeByte('\n');
        }
        var line: ?[]const u8 = null;
        var lines = std.mem.splitScalar(u8, text.written(), '\n');
        while (lines.next()) |each| if (std.mem.indexOf(u8, each, "Memory") != null) {
            line = std.mem.trim(u8, each, " ");
        };
        if (case.expected) |expected| try std.testing.expectEqualStrings(expected, line.?) else try std.testing.expectEqual(null, line);
        try std.testing.expectEqual(case.expected != null, page.fields[@backingInt(Row.memory)].visible);
        _ = arena.reset(.retain_capacity);
    }
}

test "App settings live Memory is optional read-only and independent of saved preferences" {
    const Case = struct { memory: ?view.Memory, expected: ?[]const u8 };
    var fixture: Fixture = .{};
    var page: Self = .{ .backend = fixture.backend(), .version = "unreleased" };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]bool{ false, true }) |unicode| for ([_]bool{ false, true }) |fail_read| for ([_]u16{ 46, 99 }) |width| {
        fixture.unicode = unicode;
        fixture.fail_read = fail_read;
        try page.refresh();
        const reads = fixture.read_calls;
        for ([_]Case{
            .{ .memory = null, .expected = null },
            .{ .memory = .{ .rui = 38 * view.mib, .tools = null }, .expected = "Memory          rui 38 MB" },
            .{ .memory = .{ .rui = 38 * view.mib, .tools = 120 * view.mib }, .expected = if (unicode) "Memory          rui 38 MB · tools 120 MB" else "Memory          rui 38 MB - tools 120 MB" },
            .{ .memory = .{ .rui = 1024 * view.mib, .tools = null }, .expected = "Memory          rui 1.0 GB" },
            .{ .memory = null, .expected = null },
        }) |case| {
            fixture.memory_value = case.memory;
            const surface = try page.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 20 }, .cell_size = .{} });
            const body = surface.children[0].surface;
            var text: std.Io.Writer.Allocating = .init(arena.allocator());
            for (0..body.size.height) |y| {
                for (0..body.size.width) |x| try text.writer.writeAll(body.readCell(@intCast(x), @intCast(y)).char.grapheme);
                try text.writer.writeByte('\n');
            }
            if (case.expected) |expected| {
                try std.testing.expect(std.mem.indexOf(u8, text.written(), expected) != null);
            } else try std.testing.expect(std.mem.indexOf(u8, text.written(), "Memory") == null);
            try std.testing.expectEqual(case.memory != null, page.fields[@backingInt(Row.memory)].visible);
            try std.testing.expect(!page.fields[@backingInt(Row.memory)].selectable);
            try std.testing.expect(std.mem.indexOf(u8, text.written(), "Version         unreleased") != null);
            var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
            page.select(.version);
            try press(&page, &ctx, vaxis.Key.down);
            try std.testing.expectEqual(@as(usize, @backingInt(Row.keys)), page.panel.cursor.selected);
            try press(&page, &ctx, vaxis.Key.up);
            try std.testing.expectEqual(@as(usize, @backingInt(Row.version)), page.panel.cursor.selected);
            try std.testing.expectEqual(reads, fixture.read_calls);
            try std.testing.expectEqual(@as(usize, 0), fixture.save_calls);
            _ = arena.reset(.retain_capacity);
        }
    };
}

test "Tab wraps only drawn selectable targets and inline choices" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    const fields = [_]Panel.Field{
        .{ .label = "one", .value = "1" },
        .{ .label = "hidden", .value = "2", .visible = false },
        .{ .label = "fact", .value = "3", .selectable = false },
        .{ .label = "four", .value = "4" },
    };
    var panel: Panel = .{ .props = .{ .title = "Settings", .fields = &fields, .actions = &.{"Done"} } };
    const draw_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 40, .height = 10 }, .cell_size = .{} };
    _ = try panel.widget().draw(draw_ctx);
    try panel.traverse(&ctx, false, @import("app_input.zig").tabNextValue);
    try std.testing.expectEqual(@as(usize, 3), panel.cursor.selected);
    try panel.traverse(&ctx, false, @import("app_input.zig").tabNextValue);
    try std.testing.expectEqual(@as(usize, 4), panel.cursor.selected);
    try panel.traverse(&ctx, false, @import("app_input.zig").tabNextValue);
    try std.testing.expectEqual(@as(usize, 0), panel.cursor.selected);
    try panel.traverse(&ctx, true, @import("app_input.zig").tabNextValue);
    try std.testing.expectEqual(@as(usize, 4), panel.cursor.selected);
    panel.cursor.selected = 0;
    panel.openChoice(&.{ "yes", "no" }, 0);
    _ = try panel.widget().draw(draw_ctx);
    try panel.traverse(&ctx, true, @import("app_input.zig").tabNextValue);
    try std.testing.expectEqual(@as(usize, 1), panel.cursor.choice.?.selected);
    try std.testing.expectEqual(@as(usize, 0), panel.cursor.selected);
    _ = try panel.widget().draw(draw_ctx.withConstraints(.{}, .{ .width = 0, .height = 0 }));
    try panel.traverse(&ctx, false, @import("app_input.zig").tabNextValue);
    try std.testing.expectEqual(@as(usize, 1), panel.cursor.choice.?.selected);
}

test "Keys scrolls every shortcut within the retained draft viewport" {
    for ([_]u16{ 46, 140 }) |width| for ([_]u16{ 12, 20 }) |height| for ([_][]const u8{ "", "one\ntwo\nthree\nfour\nfive\nsix" }) |draft| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var page: Self = .{ .shown = .{ .open = .keys } };
        var storage: [128]u8 = undefined;
        var editor: @import("DraftEditor.zig") = .initText(&storage, draft, draft.len);
        var input: @import("InputArea.zig") = .{
            .composer = .{ .editor = &editor, .caret = false },
            .panel = .{ .full = page.widget() },
            .status = null,
        };
        const draw_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = height }, .cell_size = .{} };
        var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        var seen: [keys_panel.fields.len]bool = undefined;
        @memset(&seen, false);
        while (true) {
            const shown = try input.widget().draw(draw_ctx);
            const surface = shown.children[0].surface.children[0].surface;
            try std.testing.expect(page.reference_list.viewport_height > 0);
            const columns: usize = if (page.reference_list.total_rows == keys_panel.fields.len) 1 else 2;
            for (0..page.reference_list.viewport_height) |row| {
                var line: std.Io.Writer.Allocating = .init(arena.allocator());
                for (0..surface.size.width) |col| try line.writer.writeAll(surface.readCell(@intCast(col), @intCast(row)).char.grapheme);
                for (0..columns) |column| {
                    const index = (page.reference_list.row_offset + row) * columns + column;
                    if (index >= keys_panel.fields.len) continue;
                    const meaning = keys_panel.fields[index].value;
                    const first_word = meaning[0 .. std.mem.indexOfScalar(u8, meaning, ' ') orelse meaning.len];
                    try std.testing.expect(std.mem.indexOf(u8, line.written(), keys_panel.fields[index].label) != null);
                    try std.testing.expect(std.mem.indexOf(u8, line.written(), if (width == 140) meaning else first_word) != null);
                    seen[index] = true;
                }
            }
            try std.testing.expectEqualStrings(draft, editor.text());
            try std.testing.expectEqual(draft.len, editor.cursor());
            if (page.reference_list.row_offset == page.reference_list.total_rows -| page.reference_list.viewport_height) break;
            try press(&page, &events, vaxis.Key.down);
            try std.testing.expect(events.consume_event);
        }
        for (seen) |visible| try std.testing.expect(visible);
        const bottom = page.reference_list.row_offset;
        try press(&page, &events, vaxis.Key.down);
        try std.testing.expectEqual(bottom, page.reference_list.row_offset);
        try press(&page, &events, vaxis.Key.page_up);
        try std.testing.expectEqual(bottom -| page.reference_list.viewport_height, page.reference_list.row_offset);
        try press(&page, &events, vaxis.Key.page_down);
        try std.testing.expectEqual(bottom, page.reference_list.row_offset);
        try press(&page, &events, vaxis.Key.up);
        try std.testing.expectEqual(bottom -| 1, page.reference_list.row_offset);
        try press(&page, &events, vaxis.Key.page_up);
        while (page.reference_list.row_offset != 0) try press(&page, &events, vaxis.Key.page_up);
        try press(&page, &events, vaxis.Key.up);
        try std.testing.expectEqual(@as(usize, 0), page.reference_list.row_offset);
        try std.testing.expectEqualStrings(draft, editor.text());
        try std.testing.expectEqual(draft.len, editor.cursor());
    };
}

test "Keys reclamps on resize and starts at the top when reopened" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var page: Self = .{};
    try page.refresh();
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    page.select(.keys);
    try press(&page, &events, vaxis.Key.enter);
    try std.testing.expect(page.shown.referenceOpen());
    const narrow: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 46, .height = 4 }, .cell_size = .{} };
    const wide: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 140, .height = 4 }, .cell_size = .{} };
    const tall: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 140, .height = 20 }, .cell_size = .{} };
    _ = try page.widget().draw(narrow);
    while (page.reference_list.row_offset < page.reference_list.total_rows -| page.reference_list.viewport_height) try press(&page, &events, vaxis.Key.page_down);
    const narrow_bottom = page.reference_list.row_offset;
    try std.testing.expect(narrow_bottom > 0);
    _ = try page.widget().draw(wide);
    try std.testing.expect(page.reference_list.total_rows -| page.reference_list.viewport_height < narrow_bottom);
    try std.testing.expectEqual(page.reference_list.total_rows -| page.reference_list.viewport_height, page.reference_list.row_offset);
    _ = try page.widget().draw(tall);
    try std.testing.expectEqual(@as(usize, 0), page.reference_list.row_offset);
    _ = try page.widget().draw(narrow);
    try press(&page, &events, vaxis.Key.down);
    try std.testing.expectEqual(@as(usize, 1), page.reference_list.row_offset);
    page.shown = .{};
    page.select(.keys);
    try press(&page, &events, vaxis.Key.enter);
    try std.testing.expect(page.shown.referenceOpen());
    try std.testing.expectEqual(@as(usize, 0), page.reference_list.row_offset);
}

test "Connections draws only when a visible clock changes with the same snapshot" {
    const start = 1_800_000_000;
    var snapshot: ConnectionsSnapshot = .{ .facts = .{}, .now = start };
    snapshot.facts.len = 1;
    snapshot.facts.items[0] = .{ .name = connection.Name.parse("work").?, .label = provider_route.Label.parse("ChatGPT").?, .route = .chatgpt_plan, .usage = .{
        .observed_at = start - 58,
        .primary = .{ .used_percent = 100, .minutes = 300, .reset_at = start + 7_503 },
        .secondary = .{ .used_percent = 100, .minutes = 10080, .reset_at = start + 3_602 },
    } };
    const Case = enum { list, detail, reset, detail_clipped, clipped, narrow, retired, checking };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("{s}\n", .{@tagName(case)});
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = a, .cmds = .empty };
        var fixture: Fixture = .{ .snapshot = snapshot, .clock = start };
        if (case == .reset) fixture.snapshot.?.facts.items[0].usage.?.observed_at = start;
        var page: Self = .{ .backend = fixture.backend() };
        page.select(.connections);
        try press(&page, &ctx, vaxis.Key.enter);
        const list = try pageText(&page, a, 80, 20);
        try std.testing.expect(std.mem.indexOf(u8, list, "back in 2h 5m") != null);
        switch (case) {
            .list => {},
            .detail, .reset, .detail_clipped => {
                try press(&page, &ctx, vaxis.Key.enter);
                const detail = try pageText(&page, a, 80, if (case == .detail_clipped) 1 else 20);
                try std.testing.expectEqual(case != .detail_clipped, std.mem.indexOf(u8, detail, "just now") != null);
            },
            .clipped => _ = try pageText(&page, a, 34, 1),
            .narrow => _ = try pageText(&page, a, 12, 20),
            .retired => page.retireFrame(),
            .checking => {
                Fixture.checkConnection(&fixture, snapshot.facts.items[0].name);
                fixture.check_shown = .checking;
                const checking = try pageText(&page, a, 80, 20);
                try std.testing.expect(std.mem.indexOf(u8, checking, "checking access") != null);
            },
        }
        for (1..5) |delta| {
            fixture.clock = start + delta;
            ctx.redraw = false;
            try page.widget().handleEvent(&ctx, .tick);
            const due = switch (case) {
                .list => delta == 4,
                .detail => delta >= 2,
                .reset => delta >= 3,
                else => false,
            };
            try std.testing.expectEqual(due, ctx.redraw);
            if (!due) continue;
            ctx.redraw = false;
            try page.widget().handleEvent(&ctx, .tick);
            try std.testing.expect(!ctx.redraw);
            const text = try pageText(&page, a, 80, 20);
            const want = if (case == .list) "back in 2h 4m" else switch (delta) {
                2 => "1m ago",
                3 => "resets in 59m 59s",
                else => if (case == .reset) "resets in 59m 58s" else "1m 2s ago",
            };
            try std.testing.expect(std.mem.indexOf(u8, text, want) != null);
        }
        try std.testing.expectEqual(@as(usize, 1), fixture.connection_asks);
    }
}

test "SUI-193 an open Connections reference asks its owner for a newer reading once its own is five seconds old, and the other screens never do" {
    const start: u64 = 1_800_000_000;
    var snapshot: ConnectionsSnapshot = .{ .facts = .{}, .now = start };
    snapshot.facts.items[0] = .{ .name = connection.Name.parse("work").?, .label = provider_route.Label.parse("ChatGPT").?, .route = .chatgpt_plan, .usage = .{ .observed_at = start - 60, .primary = .{ .used_percent = 10, .minutes = 10080, .reset_at = start + 86400 }, .secondary = null } };
    snapshot.facts.len = 1;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    var fixture: Fixture = .{ .snapshot = snapshot, .clock = start };
    var page: Self = .{ .backend = fixture.backend() };
    try page.refresh();
    page.bind();
    try page.widget().handleEvent(&ctx, .tick);
    page.select(.keys);
    try press(&page, &ctx, vaxis.Key.enter);
    fixture.clock += 60;
    try page.widget().handleEvent(&ctx, .tick);
    try std.testing.expectEqual(@as(usize, 0), fixture.connection_asks);
    page.shown = .{};
    page.select(.connections);
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expectEqual(@as(usize, 1), fixture.connection_asks);
    for ([_]struct { u64, usize }{ .{ 4, 1 }, .{ 1, 2 }, .{ 4, 2 }, .{ 1, 3 } }) |step| {
        fixture.clock += step[0];
        try page.widget().handleEvent(&ctx, .tick);
        try std.testing.expectEqual(step[1], fixture.connection_asks);
    }
    fixture.snapshot.?.facts.items[0].usage.?.primary.?.used_percent = 90;
    fixture.snapshot.?.now += 5;
    ctx.redraw = false;
    try page.widget().handleEvent(&ctx, .tick);
    try std.testing.expect(ctx.redraw);
    try std.testing.expectEqual(@as(f64, 90), page.fetched.facts.?.facts.items[0].usage.?.primary.?.used_percent);
    fixture.snapshot = null;
    try page.widget().handleEvent(&ctx, .tick);
    try std.testing.expect(page.fetched.facts == null);
}

test "Settings panel frame preserves focus through Keys and a clipped draw" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = a, .cmds = .empty };
    var page: Self = .{};
    try page.refresh();
    for ([_]bool{ false, true }) |open_keys| {
        _ = try pageText(&page, a, 46, 30);
        page.select(.keys);
        if (open_keys) {
            try press(&page, &ctx, vaxis.Key.enter);
            _ = try pageText(&page, a, 46, 30);
            page.back();
        } else {
            _ = try page.widget().draw(.{ .arena = a, .cell_arena = a, .min = .{}, .max = .{ .width = 46, .height = 0 }, .cell_size = .{} });
        }
        try press(&page, &ctx, vaxis.Key.tab);
        try std.testing.expectEqual(@as(usize, @backingInt(Row.keys)), page.panel.selectedIndex());
        _ = try pageText(&page, a, 46, 30);
        try press(&page, &ctx, vaxis.Key.tab);
        try std.testing.expectEqual(@as(usize, @backingInt(Row.connections)), page.panel.selectedIndex());
    }
}

test "Connections panel frame accepts mouse input only for the visible list" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = a, .cmds = .empty };
    var fixture: Fixture = .{};
    var page: Self = .{ .backend = fixture.backend() };
    page.select(.connections);
    try press(&page, &ctx, vaxis.Key.enter);
    var saved: host_settings.SavedConnections = .{ .len = 1 };
    saved.entries[0] = .{ .name = connection.Name.parse("work").?, .label = try .from("Work"), .revision = @splat(1), .credential = .sign_in };
    page.updateConnections(.{ .saved = saved });
    const click: vxfw.Event = .{ .mouse = .{ .button = .left, .type = .press, .row = 0, .col = 2, .mods = .{} } };
    for ([_]bool{ true, false }) |from_settings| {
        _ = try pageText(&page, a, 46, 30);
        if (from_settings) {
            page.back();
            _ = try pageText(&page, a, 46, 30);
            page.select(.connections);
            try press(&page, &ctx, vaxis.Key.enter);
        } else {
            try page.widget().handleEvent(&ctx, click);
            try std.testing.expectEqual(Page.connection, page.shownPage());
            _ = try pageText(&page, a, 46, 30);
            page.back();
        }
        try page.widget().handleEvent(&ctx, click);
        try std.testing.expectEqual(Page.connections, page.shownPage());
        _ = try pageText(&page, a, 46, 30);
        try page.widget().handleEvent(&ctx, click);
        try std.testing.expectEqual(Page.connection, page.shownPage());
        page.back();
    }
}

test "a connection only the saved file lists opens its own dialog too, with Check idle when the Host cannot check it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = a, .cmds = .empty };
    for ([_]@FieldType(host_settings.SavedConnection, "credential"){ .sign_in, .keyless }) |credential| {
        var fixture: Fixture = .{};
        var page: Self = .{ .backend = fixture.backend() };
        defer page.closeReference();
        page.select(.connections);
        try press(&page, &ctx, vaxis.Key.enter);
        var snapshot: host_settings.SavedConnections = .{ .len = 1 };
        snapshot.entries[0] = .{ .name = connection.Name.parse("later").?, .label = try .from("Later"), .revision = @splat(1), .credential = credential };
        page.updateConnections(.{ .saved = snapshot });
        _ = try pageText(&page, a, 46, 30);
        try press(&page, &ctx, vaxis.Key.enter);
        try std.testing.expectEqual(Page.connection, page.shownPage());
        try std.testing.expectEqualStrings("later", page.edgeLabels().title);
        _ = try pageText(&page, a, 46, 30);
        try std.testing.expect(page.connection_info.?.panel.props.idle_actions & 1 != 0);
        try std.testing.expect(escape(&page));
        try std.testing.expectEqual(Page.connections, page.shownPage());
    }
}

test "SUI-251 Enter opens the selected connection in its own dialog, whose Check checks that connection alone and shows what it found, and Esc goes back to the list" {
    const now: u64 = 1_800_000_000;
    var snapshot: ConnectionsSnapshot = .{ .facts = .{}, .now = now };
    snapshot.facts.items[0] = .{ .name = connection.Name.parse("work").?, .label = provider_route.Label.parse("API key").?, .route = .key_file };
    snapshot.facts.items[1] = .{ .name = connection.Name.parse("home").?, .label = provider_route.Label.parse("ChatGPT").?, .route = .chatgpt_plan };
    snapshot.facts.len = 2;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var fixture: Fixture = .{ .snapshot = snapshot };
    var page: Self = .{ .backend = fixture.backend() };
    try page.refresh();
    page.bind();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    page.select(.connections);
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expect(page.shown.referenceOpen());
    const list = try pageText(&page, arena.allocator(), 40, 20);
    try std.testing.expect(std.mem.indexOf(u8, list, "Check") == null);
    try std.testing.expect(!page.takesKey(.{ .codepoint = 'c' }));
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expectEqual(Page.connection, page.shownPage());
    try std.testing.expectEqualStrings("work", page.edgeLabels().title);
    const opened = try pageText(&page, arena.allocator(), 40, 20);
    try std.testing.expect(std.mem.indexOf(u8, opened, "API key") != null and std.mem.indexOf(u8, opened, "Check") != null);
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expectEqual(@as(usize, 1), fixture.checked_count);
    try std.testing.expect(fixture.checked[0].?.eql(connection.Name.parse("work").?));
    fixture.check_shown = .{ .done = .{ .failed = .unauthorized } };
    try std.testing.expect(std.mem.indexOf(u8, try pageText(&page, arena.allocator(), 40, 20), "key or sign-in rejected") != null);
    try std.testing.expect(escape(&page));
    try std.testing.expectEqual(Page.connections, page.shownPage());
    try press(&page, &ctx, vaxis.Key.down);
    _ = try pageText(&page, arena.allocator(), 40, 20);
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expectEqualStrings("home", page.edgeLabels().title);
    _ = try pageText(&page, arena.allocator(), 40, 20);
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expect(fixture.checked[1].?.eql(connection.Name.parse("home").?));
    try std.testing.expect(std.mem.indexOf(u8, try pageText(&page, arena.allocator(), 40, 20), "Close") == null);
    try std.testing.expect(escape(&page));
    try std.testing.expectEqual(Page.connections, page.shownPage());
    try std.testing.expectEqual(@as(usize, 2), fixture.checked_count);
}

test "SUI-255 Restart Host restarts the Host from the open Connections reference, shows the Host's line under every connection, and redraws when it changes" {
    const now: u64 = 1_800_000_000;
    var snapshot: ConnectionsSnapshot = .{ .facts = .{}, .now = now };
    snapshot.facts.items[0] = .{ .name = connection.Name.parse("work").?, .label = provider_route.Label.parse("API key").?, .route = .key_file };
    snapshot.facts.len = 1;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var fixture: Fixture = .{ .snapshot = snapshot };
    var page: Self = .{ .backend = fixture.backend() };
    try page.refresh();
    page.bind();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    page.select(.connections);
    try press(&page, &ctx, vaxis.Key.enter);
    _ = try pageText(&page, arena.allocator(), 44, 20);
    try std.testing.expect(!page.takesKey(.{ .codepoint = 'r' }));
    try std.testing.expectEqualStrings("tab · esc", page.edgeLabels().leave);
    try tabTo(&page, &ctx, .restart);
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expectEqual(@as(usize, 1), fixture.restarts);
    const Shown = struct { view: RestartView, words: []const u8, line: []const u8 };
    const shown = [_]Shown{
        .{ .view = .running, .words = "", .line = "restarting the Host…" },
        .{ .view = .{ .done = .restarted }, .words = "restarted", .line = "\n restarted" },
        .{ .view = .{ .done = .failed }, .words = "stop failed", .line = "\n stop failed" },
    };
    for ([_]bool{ true, false }) |readable| for (shown) |case| {
        fixture.snapshot = if (readable) snapshot else null;
        page.fetched.facts = fixture.snapshot;
        fixture.restart_shown = .{ .view = case.view, .words = case.words };
        ctx.redraw = false;
        try page.widget().handleEvent(&ctx, .tick);
        try std.testing.expect(ctx.redraw);
        const text = try pageText(&page, arena.allocator(), 44, 20);
        try std.testing.expect(std.mem.indexOf(u8, text, case.line) != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "the Host cannot be read") != null or readable);
        ctx.redraw = false;
        try page.widget().handleEvent(&ctx, .tick);
        try std.testing.expect(!ctx.redraw);
    };
}

test "SUI-183 App settings Connections opens a read-only reference of each served connection and its usage" {
    const now: u64 = 1_800_000_000;
    var snapshot: ConnectionsSnapshot = .{ .facts = .{}, .now = now };
    snapshot.facts.items[0] = .{ .name = connection.Name.parse("work").?, .label = provider_route.Label.parse("ChatGPT (device code)").?, .route = .chatgpt_device, .usage = .{ .observed_at = now - 120, .primary = .{ .used_percent = 40, .minutes = 10080, .reset_at = now + 86400 }, .secondary = null } };
    snapshot.facts.items[1] = .{ .name = connection.Name.parse("home").?, .label = provider_route.Label.parse("ChatGPT").?, .route = .chatgpt_plan };
    snapshot.facts.len = 2;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]?ConnectionsSnapshot{ snapshot, null }) |read| {
        var fixture: Fixture = .{ .snapshot = read, .clock = now };
        var page: Self = .{ .backend = fixture.backend() };
        try page.refresh();
        page.bind();
        try std.testing.expectEqualStrings("Connections", page.fields[@backingInt(Row.connections)].label);
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        page.select(.connections);
        try press(&page, &ctx, vaxis.Key.enter);
        try std.testing.expect(page.shown.referenceOpen());
        const text = try pageText(&page, arena.allocator(), 40, 20);
        if (read != null) {
            try std.testing.expect(std.mem.indexOf(u8, text, "work") != null);
            try std.testing.expect(std.mem.indexOf(u8, text, "7d 40%") != null);
            try std.testing.expect(std.mem.indexOf(u8, text, "no usage") == null);
        } else try std.testing.expect(std.mem.indexOf(u8, text, "the Host cannot be read") != null);
        try press(&page, &ctx, vaxis.Key.enter);
        try std.testing.expect(page.shown.referenceOpen());
        if (read != null) {
            const opened = try pageText(&page, arena.allocator(), 72, 20);
            try std.testing.expect(std.mem.indexOf(u8, opened, "40% used") != null);
            try std.testing.expect(std.mem.indexOf(u8, opened, "resets in 1d") != null);
            try std.testing.expect(std.mem.indexOf(u8, opened, "2m ago") != null);
            const narrow = try pageText(&page, arena.allocator(), 46, 30);
            try std.testing.expect(std.mem.indexOf(u8, narrow, "40% used") != null);
            const compact = try pageText(&page, arena.allocator(), 34, 30);
            try std.testing.expect(std.mem.indexOf(u8, compact, "ChatGPT (device code)") != null);
        }
        try std.testing.expectEqual(@as(usize, 0), fixture.save_calls);
    }
}

test "Connections Settings actions use the drawn saved revision across a refreshed list" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = a, .cmds = .empty };
    const frame: vxfw.DrawContext = .{ .arena = a, .cell_arena = a, .min = .{}, .max = .{ .width = 46, .height = 30 }, .cell_size = .{} };
    var fixture: Fixture = .{};
    var backend = fixture.backend();
    backend.edit_connections = .{ .allocator = std.testing.allocator, .detail = Fixture.requestDetail, .submit = Fixture.removeConnection };
    var page: Self = .{ .backend = backend };
    defer page.closeReference();
    page.select(.connections);
    try press(&page, &events, vaxis.Key.enter);
    const saved: host_settings.SavedConnection = .{ .name = connection.Name.parse("edge").?, .label = try .from("Gateway"), .revision = @splat(42), .credential = .keyless };
    var snapshot: host_settings.SavedConnections = .{ .len = 1 };
    snapshot.entries[0] = saved;
    page.updateConnections(.{ .saved = snapshot });
    _ = try page.widget().draw(frame);
    try press(&page, &events, vaxis.Key.enter);
    const request = fixture.requested_detail.?;
    try std.testing.expectEqualDeep(saved.revision, request.target.revision);
    page.closeReference();
    page.updateConnections(.{ .detail = .{ .request = request, .result = .{ .found = .{
        .name = saved.name,
        .label = saved.label.slice(),
        .base_url = "http://localhost:8700/v1",
        .revision = saved.revision,
        .credential = .keyless,
    } } } });
    try std.testing.expectEqual(null, page.connection_editor);

    page.select(.connections);
    try press(&page, &events, vaxis.Key.enter);
    _ = try page.widget().draw(frame);
    try press(&page, &events, vaxis.Key.enter);
    const stale = fixture.requested_detail.?;
    page.updateConnections(.{ .detail = .{ .request = stale, .result = .{ .found = .{
        .name = connection.Name.parse("other").?,
        .label = saved.label.slice(),
        .base_url = "http://localhost:8700/v1",
        .revision = saved.revision,
        .credential = .keyless,
    } } } });
    try std.testing.expectEqual(null, page.connection_editor);
    _ = try page.widget().draw(frame);
    try press(&page, &events, vaxis.Key.enter);
    const second = fixture.requested_detail.?;
    page.updateConnections(.{ .detail = .{ .request = second, .result = .{ .found = .{
        .name = saved.name,
        .label = saved.label.slice(),
        .base_url = "http://localhost:8700/v1",
        .revision = saved.revision,
        .credential = .keyless,
    } } } });
    const editor = page.connection_editor.?;
    snapshot.entries[0].revision = @splat(43);
    page.updateConnections(.{ .saved = snapshot });
    try std.testing.expect(std.mem.indexOf(u8, try pageText(&page, a, 46, 30), "Remove") != null);
    editor.panel.place(editor.fields.len + editor.panel.props.actions.len - 1);
    try press(&page, &events, vaxis.Key.enter);
    try std.testing.expectEqual(null, fixture.removed);
    _ = try page.widget().draw(frame);
    try press(&page, &events, vaxis.Key.tab);
    _ = try page.widget().draw(frame);
    try press(&page, &events, vaxis.Key.enter);
    try std.testing.expectEqualDeep(saved.revision, fixture.removed.?.revision);
    try std.testing.expect(fixture.removed.?.name.eql(saved.name));
}

test "a signed-in connection's own dialog offers Remove, which asks first and removes the drawn revision; Esc on the question goes back to the dialog" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = a, .cmds = .empty };
    const frame: vxfw.DrawContext = .{ .arena = a, .cell_arena = a, .min = .{}, .max = .{ .width = 46, .height = 30 }, .cell_size = .{} };
    var fixture: Fixture = .{ .snapshot = .{
        .facts = protocol.connectionsOfRoutes(.{ .codex = .chatgpt_device, .chatgpt = .unserved, .openai = .key_file }),
        .now = 100,
    } };
    var backend = fixture.backend();
    backend.edit_connections = .{ .allocator = std.testing.allocator, .detail = Fixture.requestDetail, .submit = Fixture.removeConnection };
    var page: Self = .{ .backend = backend };
    defer page.closeReference();
    page.select(.connections);
    try press(&page, &events, vaxis.Key.enter);
    const saved: host_settings.SavedConnection = .{ .name = connection.Name.parse("codex").?, .label = try .from("ChatGPT"), .revision = @splat(7), .credential = .sign_in };
    var snapshot: host_settings.SavedConnections = .{ .len = 1 };
    snapshot.entries[0] = saved;
    page.updateConnections(.{ .saved = snapshot });
    _ = try page.widget().draw(frame);
    const facts = &fixture.snapshot.?.facts;
    std.mem.swap(protocol.ConnectionFact, &facts.items[0], &facts.items[1]);
    fixture.snapshot.?.now += 1;
    try page.widget().handleEvent(&events, .tick);
    try press(&page, &events, vaxis.Key.enter);
    try std.testing.expectEqual(Page.connection, page.shownPage());
    try std.testing.expectEqualStrings(connection_display.title(&saved.name), page.edgeLabels().title);
    const opened = try pageText(&page, a, 46, 30);
    try std.testing.expect(std.mem.indexOf(u8, opened, "Remove") != null and std.mem.indexOf(u8, opened, "Close") == null);
    const info = &page.connection_info.?;
    info.panel.place(info.fields.len + 1);
    try press(&page, &events, vaxis.Key.enter);
    try std.testing.expectEqualStrings("Remove connection?", page.edgeLabels().title);
    try std.testing.expect(escape(&page));
    try std.testing.expectEqual(Page.connection, page.shownPage());
    _ = try page.widget().draw(frame);
    try press(&page, &events, vaxis.Key.enter);
    try std.testing.expectEqualStrings("Remove connection?", page.edgeLabels().title);
    try std.testing.expectEqual(null, fixture.removed);
    _ = try page.widget().draw(frame);
    try press(&page, &events, vaxis.Key.tab);
    _ = try page.widget().draw(frame);
    try press(&page, &events, vaxis.Key.enter);
    try std.testing.expectEqualDeep(saved.revision, fixture.removed.?.revision);
    try std.testing.expect(fixture.removed.?.name.eql(saved.name));
}

test "Esc closes only Settings' top page and goes back exactly one level from every other page, through the app's key router" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = a, .cmds = .empty };
    const frame: vxfw.DrawContext = .{ .arena = a, .cell_arena = a, .min = .{}, .max = .{ .width = 46, .height = 30 }, .cell_size = .{} };
    var fixture: Fixture = .{};
    var backend = fixture.backend();
    backend.edit_connections = .{ .allocator = std.testing.allocator, .detail = Fixture.requestDetail, .submit = Fixture.removeConnection };
    var page: Self = .{ .backend = backend };
    defer page.closeReference();
    var left: std.EnumSet(Page) = .{};
    const Walk = struct {
        fn back(on: *Self, ctx: *vxfw.EventContext, seen: *std.EnumSet(Page), to: Page) !void {
            _ = try on.widget().draw(.{ .arena = ctx.alloc, .cell_arena = ctx.alloc, .min = .{}, .max = .{ .width = 46, .height = 30 }, .cell_size = .{} });
            seen.insert(on.shownPage());
            try std.testing.expect(escape(on));
            try std.testing.expectEqual(to, on.shownPage());
        }
    };

    try std.testing.expect(!escape(&page));
    left.insert(.rows);
    page.select(.permissions);
    try press(&page, &events, vaxis.Key.enter);
    try std.testing.expectEqual(Page.choosing, page.shownPage());
    try Walk.back(&page, &events, &left, .rows);
    page.select(.mcp);
    try press(&page, &events, vaxis.Key.enter);
    try std.testing.expectEqual(Page.mcp, page.shownPage());
    try Walk.back(&page, &events, &left, .rows);
    page.select(.keys);
    try press(&page, &events, vaxis.Key.enter);
    try Walk.back(&page, &events, &left, .rows);

    const edge: host_settings.SavedConnection = .{ .name = connection.Name.parse("edge").?, .label = try .from("Gateway"), .revision = @splat(42), .credential = .keyless };
    const chatgpt: host_settings.SavedConnection = .{ .name = connection.Name.parse("chatgpt").?, .label = try .from("ChatGPT"), .revision = @splat(7), .credential = .sign_in };
    var snapshot: host_settings.SavedConnections = .{ .len = 2 };
    snapshot.entries[0] = chatgpt;
    snapshot.entries[1] = edge;
    page.select(.connections);
    try press(&page, &events, vaxis.Key.enter);
    page.updateConnections(.{ .saved = snapshot });
    try Walk.back(&page, &events, &left, .rows);
    page.select(.connections);
    try press(&page, &events, vaxis.Key.enter);
    _ = try page.widget().draw(frame);

    try press(&page, &events, vaxis.Key.enter);
    try std.testing.expectEqual(Page.connection, page.shownPage());
    _ = try page.widget().draw(frame);
    const info = &page.connection_info.?;
    info.panel.place(info.fields.len + 1);
    try press(&page, &events, vaxis.Key.enter);
    try std.testing.expectEqualStrings("Remove connection?", page.edgeLabels().title);
    try Walk.back(&page, &events, &left, .connection);
    try Walk.back(&page, &events, &left, .connections);

    _ = try page.widget().draw(frame);
    try press(&page, &events, vaxis.Key.down);
    _ = try page.widget().draw(frame);
    try press(&page, &events, vaxis.Key.enter);
    page.updateConnections(.{ .detail = .{ .request = fixture.requested_detail.?, .result = .{ .found = .{
        .name = edge.name,
        .label = edge.label.slice(),
        .base_url = "http://localhost:8700/v1",
        .revision = edge.revision,
        .credential = .keyless,
    } } } });
    const editor = page.connection_editor.?;
    try std.testing.expectEqualStrings("Edit connection", page.edgeLabels().title);
    const form_size = (try page.widget().draw(frame)).size;
    editor.file_path = "/tmp/example/host.json";
    editor.command = "rui host settings --edit --store /tmp/example";
    editor.file.step(.{ .show = null });
    try std.testing.expectEqual(Page.settings_file, page.shownPage());
    try std.testing.expect((try page.widget().draw(frame)).size.height < form_size.height);
    try Walk.back(&page, &events, &left, .editor);
    _ = try page.widget().draw(frame);
    editor.panel.place(editor.fields.len + editor.panel.props.actions.len - 1);
    try press(&page, &events, vaxis.Key.enter);
    try std.testing.expectEqualStrings("Remove connection?", page.edgeLabels().title);
    try Walk.back(&page, &events, &left, .editor);
    try std.testing.expectEqualStrings("Edit connection", page.edgeLabels().title);
    try Walk.back(&page, &events, &left, .connections);
    try std.testing.expectEqual(null, fixture.removed);

    fixture.snapshot = .{ .facts = protocol.connectionsOfRoutes(.{ .codex = .chatgpt_device, .chatgpt = .unserved, .openai = .unserved }), .now = 1 };
    page.backend.?.sign_out = Fixture.signOut;
    try Walk.back(&page, &events, &left, .rows);
    page.select(.connections);
    try press(&page, &events, vaxis.Key.enter);
    _ = try page.widget().draw(frame);
    try press(&page, &events, vaxis.Key.enter);
    _ = try page.widget().draw(frame);
    try press(&page, &events, vaxis.Key.tab);
    try press(&page, &events, vaxis.Key.enter);
    try std.testing.expectEqualStrings("Sign out?", page.edgeLabels().title);
    try Walk.back(&page, &events, &left, .connection);
    try std.testing.expectEqual(@as(usize, 0), fixture.sign_out_calls);

    try std.testing.expectEqual(std.enums.values(Page).len, left.count());
}

test "Connections Sign out requires the built-in name and route with no saved override" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = a, .cmds = .empty };
    for ([_]struct { name: []const u8, route: protocol.Route, saved: bool = false, available: bool = true, late: bool = false, offers: bool = false }{
        .{ .name = "codex", .route = .chatgpt_device, .offers = true },
        .{ .name = "chatgpt", .route = .chatgpt_plan, .offers = true },
        .{ .name = "codex", .route = .chatgpt_plan },
        .{ .name = "chatgpt", .route = .chatgpt_device },
        .{ .name = "chatgpt", .route = .key_file },
        .{ .name = "work", .route = .chatgpt_plan },
        .{ .name = "chatgpt", .route = .chatgpt_plan, .saved = true },
        .{ .name = "codex", .route = .chatgpt_device, .available = false },
        .{ .name = "codex", .route = .chatgpt_device, .late = true, .offers = true },
        .{ .name = "codex", .route = .chatgpt_device, .late = true, .saved = true },
    }) |case| {
        const name = connection.Name.parse(case.name).?;
        var snapshot: ConnectionsSnapshot = .{ .facts = .{ .len = 1 }, .now = 0 };
        snapshot.facts.items[0] = .{ .name = name, .route = case.route, .label = provider_route.Label.parse("ChatGPT").? };
        var fixture: Fixture = .{ .snapshot = snapshot };
        var backend = fixture.backend();
        backend.sign_out = Fixture.signOut;
        backend.edit_connections = .{ .allocator = std.testing.allocator, .detail = Fixture.requestDetail, .submit = Fixture.removeConnection };
        var saved: host_settings.SavedConnections = .{};
        if (case.saved) {
            saved.len = 1;
            saved.entries[0] = .{ .name = name, .label = try .from("Saved sign-in"), .revision = @splat(7), .credential = .sign_in };
        }
        var page: Self = .{ .backend = backend };
        if (!case.late) page.updateConnections(.{ .saved = if (case.available) saved else null });
        page.select(.connections);
        try press(&page, &events, vaxis.Key.enter);
        _ = try pageText(&page, a, 46, 20);
        try press(&page, &events, vaxis.Key.enter);
        if (case.late) {
            const waiting = try pageText(&page, a, 46, 20);
            try std.testing.expect(std.mem.indexOf(u8, waiting, "Sign out") == null);
            page.updateConnections(.{ .saved = saved });
        }
        const detail = try pageText(&page, a, 46, 20);
        try std.testing.expectEqual(case.offers, std.mem.indexOf(u8, detail, "Sign out") != null);
        try std.testing.expectEqual(case.saved and !case.late, std.mem.indexOf(u8, detail, "Remove") != null);
        try std.testing.expect(std.mem.indexOf(u8, detail, "Check") != null);
    }
}

fn signOutPageText(page: *Self, arena: std.mem.Allocator) ![]const u8 {
    return renderPageText(page, arena, 46, 20, .{ .width = 46 });
}

fn clickSignOutControl(page: *Self, ctx: *vxfw.EventContext, label: []const u8) !void {
    const text = try signOutPageText(page, ctx.alloc);
    const at = std.mem.indexOf(u8, text, label) orelse return error.ControlNotDrawn;
    const line_start = if (std.mem.lastIndexOfScalar(u8, text[0..at], '\n')) |nl| nl + 1 else 0;
    try page.widget().handleEvent(ctx, .{ .mouse = .{
        .button = .left,
        .type = .press,
        .mods = .{},
        .row = @intCast(std.mem.count(u8, text[0..at], "\n")),
        .col = @intCast(try std.unicode.utf8CountCodepoints(text[line_start..at])),
    } });
}

test "Connections Sign in again targets the selected local login without signing out" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    for (std.enums.values(SignOutTarget)) |target| {
        var fixture: Fixture = .{ .snapshot = .{ .facts = protocol.connectionsOfRoutes(.{ .codex = if (target == .device_code) .chatgpt_device else .unserved, .chatgpt = if (target == .browser) .chatgpt_plan else .unserved, .openai = .unserved }), .now = 0 } };
        var backend = fixture.backend();
        backend.sign_out = Fixture.signOut;
        backend.sign_in = Fixture.startSignIn;
        var page: Self = .{ .backend = backend };
        page.updateConnections(.{ .saved = .{} });
        page.select(.connections);
        try press(&page, &events, vaxis.Key.enter);
        _ = try signOutPageText(&page, events.alloc);
        try press(&page, &events, vaxis.Key.enter);
        try clickSignOutControl(&page, &events, "Sign in again");
        try std.testing.expectEqual(if (target == .browser) @import("sign_in.zig").Method.browser else .device, fixture.sign_in_entry.?.again);
        try std.testing.expectEqual(Page.connection, page.shownPage());
        try std.testing.expectEqual(@as(usize, 0), fixture.sign_out_calls);
        try clickSignOutControl(&page, &events, "Sign out");
        try std.testing.expectEqual(Page.sign_out, page.shownPage());
    }
}

test "Connections Sign out confirms the drawn connection once and retains its result after dismissal" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = a, .cmds = .empty };
    var fixture: Fixture = .{ .snapshot = .{ .facts = protocol.connectionsOfRoutes(.{ .codex = .chatgpt_device, .chatgpt = .unserved, .openai = .unserved }), .now = 0 } };
    var backend = fixture.backend();
    backend.sign_out = Fixture.signOut;
    var page: Self = .{ .backend = backend };
    page.updateConnections(.{ .saved = .{} });
    page.select(.connections);
    try press(&page, &events, vaxis.Key.enter);
    _ = try signOutPageText(&page, a);
    const device = fixture.snapshot.?.facts.items[0];
    fixture.snapshot = .{ .facts = protocol.connectionsOfRoutes(.{ .codex = .unserved, .chatgpt = .chatgpt_plan, .openai = .unserved }), .now = 1 };
    try page.widget().handleEvent(&events, .tick);
    try press(&page, &events, vaxis.Key.enter);
    try std.testing.expectEqual(null, page.connection_info);
    try std.testing.expectEqual(@as(usize, 0), fixture.sign_out_calls);
    fixture.snapshot.?.facts.items[1] = device;
    fixture.snapshot.?.facts.len = 2;
    _ = try signOutPageText(&page, a);
    try page.widget().handleEvent(&events, .tick);
    _ = try signOutPageText(&page, a);
    try press(&page, &events, vaxis.Key.down);
    _ = try signOutPageText(&page, a);
    std.mem.swap(protocol.ConnectionFact, &fixture.snapshot.?.facts.items[0], &fixture.snapshot.?.facts.items[1]);
    try page.widget().handleEvent(&events, .tick);
    try press(&page, &events, vaxis.Key.enter);
    try std.testing.expectEqualStrings(SignOutTarget.device_code.provider().facts().sign_in_title.?, page.edgeLabels().title);

    try clickSignOutControl(&page, &events, "Sign out");
    const question = try signOutPageText(&page, a);
    try std.testing.expect(std.mem.indexOf(u8, question, "Local sign-in via device code.") != null);
    try std.testing.expect(std.mem.indexOf(u8, question, "Shared") != null and std.mem.indexOf(u8, question, "Stores.") != null);
    try press(&page, &events, vaxis.Key.enter);
    try std.testing.expectEqual(Page.connection, page.shownPage());
    try std.testing.expectEqual(@as(usize, 0), fixture.sign_out_calls);
    _ = try signOutPageText(&page, a);
    try press(&page, &events, vaxis.Key.enter);
    try std.testing.expectEqual(Page.sign_out, page.shownPage());
    try clickSignOutControl(&page, &events, "Cancel");
    try std.testing.expectEqual(@as(usize, 0), fixture.sign_out_calls);
    try clickSignOutControl(&page, &events, "Sign out");
    const both = fixture.snapshot;
    fixture.snapshot.?.facts.len = 0;
    try page.widget().handleEvent(&events, .tick);
    try clickSignOutControl(&page, &events, "Sign out");
    try std.testing.expectEqual(@as(usize, 0), fixture.sign_out_calls);
    fixture.snapshot = both;
    try page.widget().handleEvent(&events, .tick);
    try clickSignOutControl(&page, &events, "Sign out");
    try clickSignOutControl(&page, &events, "Sign out");
    try std.testing.expectEqual(SignOutTarget.device_code, fixture.sign_out_target.?);
    try clickSignOutControl(&page, &events, "Sign out");
    try std.testing.expectEqual(@as(usize, 1), fixture.sign_out_calls);

    try std.testing.expect(escape(&page));
    _ = try signOutPageText(&page, a);
    try press(&page, &events, vaxis.Key.enter);
    try std.testing.expectEqualStrings(SignOutTarget.browser.provider().facts().sign_in_title.?, page.edgeLabels().title);
    try clickSignOutControl(&page, &events, "Sign out");
    try std.testing.expectEqual(@as(usize, 1), fixture.sign_out_calls);
    page.updateConnections(.{ .signed_out = .{ .target = .browser, .result = .{ .browser = .revoked } } });
    try clickSignOutControl(&page, &events, "Sign out");
    try std.testing.expectEqual(@as(usize, 1), fixture.sign_out_calls);
    try std.testing.expect(escape(&page));
    try std.testing.expect(escape(&page));
    try std.testing.expect(!escape(&page));
    const before = fixture.connection_asks;
    page.updateConnections(.{ .signed_out = .{ .target = .device_code, .result = .{ .device_code = .removed } } });
    try std.testing.expectEqual(before + 1, fixture.connection_asks);
    try std.testing.expectEqual(@as(usize, 0), fixture.restarts);
    try page.show();
    page.select(.connections);
    try press(&page, &events, vaxis.Key.enter);
    const reopened = try signOutPageText(&page, a);
    try std.testing.expect(std.mem.indexOf(u8, reopened, LocalSignOut.note(.device_code, .cleared)) != null);
}

test "Connections Sign out keeps the browser action available after warnings and failures" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = a, .cmds = .empty };
    var fixture: Fixture = .{ .snapshot = .{ .facts = protocol.connectionsOfRoutes(.{ .codex = .unserved, .chatgpt = .chatgpt_plan, .openai = .unserved }), .now = 0 } };
    var backend = fixture.backend();
    backend.sign_out = Fixture.signOut;
    var page: Self = .{ .backend = backend };
    page.updateConnections(.{ .saved = .{} });
    page.select(.connections);
    try press(&page, &events, vaxis.Key.enter);
    _ = try signOutPageText(&page, a);
    try press(&page, &events, vaxis.Key.enter);
    for ([_]struct { result: anyerror!chatgpt_plan_login.Ended, message: []const u8, refresh: bool = false, fail_queue: bool = false }{
        .{ .result = .{ .browser = .absent }, .message = "was already signed out", .refresh = true },
        .{ .result = .{ .browser = .unconfirmed }, .message = "revocation unconfirmed", .refresh = true },
        .{ .result = .{ .browser = .failed }, .message = "local sign-out failed" },
        .{ .result = error.Busy, .message = "local sign-out failed" },
        .{ .result = error.Busy, .message = "local sign-out failed", .fail_queue = true },
    }, 1..) |case, calls| {
        _ = try signOutPageText(&page, a);
        try press(&page, &events, if (calls == 1) vaxis.Key.tab else vaxis.Key.enter);
        if (calls == 1) try press(&page, &events, vaxis.Key.enter);
        const question = try signOutPageText(&page, a);
        try std.testing.expect(std.mem.indexOf(u8, question, "Local sign-in via browser.") != null);
        fixture.fail_sign_out = case.fail_queue;
        const before = fixture.connection_asks;
        try press(&page, &events, vaxis.Key.tab);
        try press(&page, &events, vaxis.Key.enter);
        try std.testing.expectEqual(calls, fixture.sign_out_calls);
        try std.testing.expectEqual(SignOutTarget.browser, fixture.sign_out_target.?);
        if (!case.fail_queue) page.updateConnections(.{ .signed_out = .{ .target = .browser, .result = case.result } });
        try std.testing.expectEqual(before + @intFromBool(case.refresh), fixture.connection_asks);
        const detail = try signOutPageText(&page, a);
        try std.testing.expect(std.mem.indexOf(u8, detail, case.message) != null);
        try std.testing.expect(std.mem.indexOf(u8, detail, "Sign out") != null);
    }
}

test "Connection draft Test settlement preserves the current form ticket" {
    var page: Self = .{ .connection_requests = .{ .check = 2 } };
    page.updateConnections(.{ .checked = .{ .ticket = 1, .result = .{ .observed = .{ .listing = .available } } } });
    try std.testing.expectEqual(@as(?u64, 2), page.connection_requests.check);
    page.updateConnections(.{ .checked = .{ .ticket = 2, .result = error.Cancelled } });
    try std.testing.expectEqual(@as(?u64, null), page.connection_requests.check);
}

test "Connection draft Test reports unavailable listings and setup failures" {
    try std.testing.expectEqual(null, draftCheckWords(error.Cancelled));
    try std.testing.expectEqualStrings("Review the connection settings and try again.", draftCheckWords(.invalid).?);
    try std.testing.expectEqualStrings("No model list to check. Enter a model ID manually.", draftCheckWords(.{ .observed = .{ .listing = .unlisted } }).?);
    try std.testing.expectEqualStrings("Model list request rejected (401 or 403).", draftCheckWords(.{ .observed = .{ .listing = .{ .failed = .unauthorized } } }).?);
}

test "a saved draft whose settings file cannot be reloaded leaves its form, so it cannot be added twice" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var host = try tmp.dir.createDirPathOpen(std.testing.io, "host-dir", .{ .permissions = .fromMode(0o700) });
    defer host.close(std.testing.io);
    try host.writeFile(std.testing.io, .{ .sub_path = "host.json", .data = "{" });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = buffer[0..try host.realPath(std.testing.io, &buffer)];
    const name = connection.Name.parse("work").?;
    for ([_][]const u8{ dir, "" }) |store| for ([_]@import("connection_form.zig").Screen{ .add, .{ .edit = .{
        .target = .{ .name = name, .label = try .from("Work"), .revision = @splat(1) },
        .base_url = try .from("https://gateway.example"),
    } } }) |screen| {
        var fixture: Fixture = .{};
        var backend = fixture.backend();
        backend.edit_connections = .{ .allocator = std.testing.allocator, .detail = Fixture.requestDetail, .submit = Fixture.removeConnection };
        var page: Self = .{ .backend = backend };
        page.openConnectionEditor(screen);
        defer page.closeConnectionEditor();
        const form = page.connection_editor.?;
        form.backend.file = .{
            .init = .{ .minimal = .{ .args = .{ .vector = &.{} }, .environ = .empty }, .arena = &arena, .gpa = std.testing.allocator, .io = std.testing.io, .environ_map = &env, .preopens = .empty },
            .named = true,
            .store = store,
            .clipboard = &.{},
        };
        form.file = .{ .opening = name };
        page.reloadFile(null);
        try std.testing.expect(!page.openingFile());
        try std.testing.expectEqual(null, page.connection_editor);
        try std.testing.expectEqualStrings("Could not reload Host settings.", page.connection_notice.?);
    };
}

test "a reopened connection shows its file, even when the file returned to the first revision" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var host = try tmp.dir.createDirPathOpen(std.testing.io, "host-dir", .{ .permissions = .fromMode(0o700) });
    defer host.close(std.testing.io);
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = buffer[0..try host.realPath(std.testing.io, &buffer)];
    const init: std.process.Init = .{ .minimal = .{ .args = .{ .vector = &.{} }, .environ = .empty }, .arena = &arena, .gpa = std.testing.allocator, .io = std.testing.io, .environ_map = &env, .preopens = .empty };
    var failure: Failure = undefined;
    const name = connection.Name.parse("work").?;
    _ = try host_settings.editSavedConnection(init, dir, name, .{ .add = .{ .label = "Work", .base_url = "http://localhost:8700/v1", .credential = .keyless } }, &failure);
    const saved = (try host_settings.inspectSavedConnections(init, dir, &failure)).slice()[0];
    var fixture: Fixture = .{};
    var backend = fixture.backend();
    backend.edit_connections = .{ .allocator = std.testing.allocator, .detail = Fixture.requestDetail, .submit = Fixture.removeConnection };
    var page: Self = .{ .backend = backend };
    page.openConnectionEditor(.{ .edit = .{
        .target = .{ .name = name, .label = saved.label, .revision = saved.revision },
        .base_url = try .from("http://localhost:8700/v1"),
    } });
    defer page.closeConnectionEditor();
    const form = page.connection_editor.?;
    form.backend.file = .{ .init = init, .named = true, .store = dir, .clipboard = &.{} };
    try std.testing.expectEqual(null, form.label.set("Draft", 5));
    form.file = .{ .opening = name };
    page.backend.?.edit_connections.?.file = form.backend.file;
    page.reloadFile(null);
    try std.testing.expectEqualStrings("Work", page.connection_editor.?.label.text());
    for ([_]bool{ false, true }) |edited| {
        page.connection_editor.?.file = .{ .opening = name };
        const before = settingsDigest(page.connection_editor.?.backend.file.?);
        const current = (try host_settings.inspectSavedConnections(init, dir, &failure)).slice()[0];
        if (edited) _ = try host_settings.editSavedConnection(init, dir, name, .{ .edit = .{ .expected = current.revision, .patch = .{ .label = "By hand" } } }, &failure);
        page.fileEdited(before, null);
        try std.testing.expectEqual(@as(usize, @intFromBool(edited)), fixture.restarts);
        try std.testing.expectEqualStrings(if (edited) "By hand" else "Work", page.connection_editor.?.label.text());
    }
}

test "a saved connection change restarts the Host so it is usable right away; anything else leaves the Host alone" {
    const committed: host_settings.ConnectionPublication = .{ .committed = .{ .name = connection.Name.parse("work").?, .expected = .retired } };
    const Case = struct { kind: std.meta.Tag(host_settings.ConnectionChange), result: connection_edit_job.Result, restarts: usize };
    for ([_]Case{
        .{ .kind = .add, .result = .{ .answered = committed }, .restarts = 1 },
        .{ .kind = .edit, .result = .{ .answered = committed }, .restarts = 1 },
        .{ .kind = .remove, .result = .{ .answered = committed }, .restarts = 1 },
        .{ .kind = .edit, .result = .{ .answered = .unchanged }, .restarts = 0 },
        .{ .kind = .add, .result = .{ .answered = .reserved }, .restarts = 0 },
        .{ .kind = .add, .result = .{ .answered = .{ .conflict = null } }, .restarts = 0 },
    }) |case| {
        var fixture: Fixture = .{};
        var page: Self = .{ .backend = fixture.backend() };
        page.connectionEdited(case.kind, case.result);
        try std.testing.expectEqual(case.restarts, fixture.restarts);
        if (case.restarts == 1) try std.testing.expect(std.mem.indexOf(u8, page.connection_notice.?, "Restart") == null);
    }
}

test "a click on Restart Host presses it once through the page's surfaces, and a click on a connection opens it" {
    const now: u64 = 1_800_000_000;
    var snapshot: ConnectionsSnapshot = .{ .facts = .{}, .now = now };
    snapshot.facts.items[0] = .{ .name = connection.Name.parse("work").?, .label = provider_route.Label.parse("API key").?, .route = .key_file };
    snapshot.facts.len = 1;
    for ([_]bool{ true, false }) |restartable| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = a, .cmds = .empty };
        var fixture: Fixture = .{ .snapshot = snapshot };
        var backend = fixture.backend();
        if (!restartable) backend.restart_host = null;
        var page: Self = .{ .backend = backend };
        try page.refresh();
        page.bind();
        page.select(.connections);
        try press(&page, &ctx, vaxis.Key.enter);
        const Case = struct { label: []const u8, restarts: usize = 0, opens: bool = false };
        for ([_]Case{
            .{ .label = "Restart Host", .restarts = @intFromBool(restartable) },
            .{ .label = "work", .opens = true },
        }) |case| {
            fixture.restarts = 0;
            fixture.checked_count = 0;
            const text = try pageText(&page, a, 60, 20);
            const at = std.mem.indexOf(u8, text, case.label) orelse {
                try std.testing.expect(!restartable and case.restarts == 0);
                continue;
            };
            const line_start = if (std.mem.lastIndexOfScalar(u8, text[0..at], '\n')) |nl| nl + 1 else 0;
            const row: i16 = @intCast(std.mem.count(u8, text[0..at], "\n"));
            const col: i16 = @intCast(try std.unicode.utf8CountCodepoints(text[line_start..at]));
            const surface = try page.widget().draw(.{ .arena = a, .cell_arena = a, .min = .{}, .max = .{ .width = 60, .height = 20 }, .cell_size = .{} });
            const click: vxfw.Event = .{ .mouse = .{ .button = .left, .type = .press, .mods = .{}, .row = row, .col = col } };
            try page.widget().handleEvent(&ctx, click);
            for (surface.children) |child| {
                const local_row = row - child.origin.row;
                const local_col = col - child.origin.col;
                if (local_row < 0 or local_col < 0 or local_row >= child.surface.size.height or local_col >= child.surface.size.width) continue;
                try child.surface.widget.handleEvent(&ctx, .{ .mouse = .{ .button = .left, .type = .press, .mods = .{}, .row = @intCast(local_row), .col = @intCast(local_col) } });
            }
            try std.testing.expectEqual(case.restarts, fixture.restarts);
            try std.testing.expectEqual(case.opens, page.shownPage() == .connection);
            try std.testing.expectEqual(@as(usize, 0), fixture.checked_count);
        }
    }
}

test "Connections Enter and click use the displayed row across refresh and settle on paint" {
    const Change = enum { reorder, shrink, replace, empty, navigate };
    for (std.enums.values(Change)) |change| for ([_]bool{ false, true }) |paint| for ([_]bool{ false, true }) |click| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = a, .cmds = .empty };
        var fixture: Fixture = .{ .snapshot = .{ .facts = .{}, .now = 100 } };
        const facts = &fixture.snapshot.?.facts;
        for ([_][]const u8{ "work", "home" }, 0..) |name, i| {
            facts.items[i] = .{ .name = connection.Name.parse(name).?, .label = provider_route.Label.parse("API key").?, .route = .key_file };
        }
        facts.len = 2;
        var page: Self = .{ .backend = fixture.backend() };
        page.select(.connections);
        try press(&page, &ctx, vaxis.Key.enter);
        _ = try pageText(&page, a, 46, 30);
        if (change == .shrink) {
            try press(&page, &ctx, vaxis.Key.down);
            _ = try pageText(&page, a, 46, 30);
        }
        switch (change) {
            .reorder, .navigate => std.mem.swap(protocol.ConnectionFact, &facts.items[0], &facts.items[1]),
            .shrink => facts.len = 1,
            .replace => {
                facts.items[0] = facts.items[1];
                facts.len = 1;
            },
            .empty => facts.len = 0,
        }
        ctx.redraw = false;
        try page.widget().handleEvent(&ctx, .tick);
        try std.testing.expect(ctx.redraw);
        if (paint) _ = try pageText(&page, a, 46, 30);
        if (change == .navigate) try press(&page, &ctx, vaxis.Key.down);
        if (click) {
            try page.widget().handleEvent(&ctx, .{ .mouse = .{ .button = .left, .type = .press, .row = 0, .col = 2, .mods = .{} } });
        } else try press(&page, &ctx, vaxis.Key.enter);
        const expected: ?[]const u8 = switch (change) {
            .reorder => if (paint) "home" else "work",
            .navigate => if (paint == click) "home" else "work",
            .shrink => if (paint or click) "work" else null,
            .replace => if (paint) "home" else null,
            .empty => null,
        };
        if (expected) |name| {
            try std.testing.expectEqualStrings(name, page.edgeLabels().title);
            _ = try pageText(&page, a, 46, 30);
            try press(&page, &ctx, vaxis.Key.enter);
            try std.testing.expectEqualStrings(name, fixture.checked[0].?.slice());
        } else {
            try std.testing.expectEqual(null, page.connection_info);
            try std.testing.expectEqual(null, fixture.checked[0]);
        }
    };
}
