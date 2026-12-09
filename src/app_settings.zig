const std = @import("std");
const Caps = @import("terminal.zig").Caps;
const connection_names = @import("connection_names.zig");
const provider_route = @import("provider_route.zig");
const setting_words = @import("setting_words.zig");
const connection = @import("connection.zig");
const ConnectionEditor = @import("ConnectionEditor.zig");
const connection_projection = @import("connection_settings_rows.zig");
const connection_edit_job = @import("connection_edit_job.zig");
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
const Self = @This();

pub const SaveState = enum { idle, pending, saved, failed };

pub const Backend = struct {
    context: *anyopaque,
    read: *const fn (*anyopaque) anyerror!preferences.Values,
    save: *const fn (*anyopaque, preferences.Edit) anyerror!void,
    save_state: *const fn (*anyopaque) SaveState,
    upgrade: *const fn (*anyopaque) anyerror!void,
    run: *const fn (*anyopaque) ?upgrade_status.Run,
    available: ?*const fn (*anyopaque) ?upgrade_status.Version = null,
    caps: *const fn (*anyopaque) Caps,
    memory: ?*const fn (*anyopaque) ?view.Memory = null,
    models: ?*const fn (*anyopaque) ModelChoice.Snapshot = null,
    pick_startup_model: ?*const fn (*anyopaque, *vxfw.EventContext, connection.Name, []const u8) anyerror!void = null,
    sign_in: ?*const fn (*anyopaque, *vxfw.EventContext) anyerror!void = null,
    connections: ?*const fn (*anyopaque) ?ConnectionsSnapshot = null,
    ask_connections: ?*const fn (*anyopaque) void = null,
    edit_connections: ?ConnectionBackend = null,
    /// Asks the Host to read one connection's model list, so the reference can say whether it works.
    check_connection: ?*const fn (*anyopaque, connection.Name) void = null,
    check_of: ?*const fn (*anyopaque, connection.Name) ConnectionCheck = null,
    /// Moves a saved connection one place in host.json; the running Host serves the old order until it restarts.
    move_connection: ?*const fn (*anyopaque, connection.Name, connection_order.Direction) void = null,
    /// What the saved document last answered for that connection's reorder, `.moving` while it is being written.
    moved_of: ?*const fn (*anyopaque, connection.Name) ?connections_panel.Moved = null,
    /// Restarts the Host so it reads its saved settings, and says what that came to.
    restart_host: ?*const fn (*anyopaque) void = null,
    restart_of: ?*const fn (*anyopaque) Restart = null,
    seconds: ?*const fn (*anyopaque) u64 = null,
};

pub const DetailRequest = struct { ticket: u64, target: @import("connection_form.zig").Target };
pub const DetailRead = union(enum) { found: ?host_settings.SavedConnectionDetail, failed: connection_edit_job.EditError };
pub const ConnectionUpdate = union(enum) {
    saved: ?host_settings.SavedConnections,
    detail: struct { request: DetailRequest, result: DetailRead },
    checked: struct { ticket: u64, result: anyerror!DraftCheckOutcome },
    edited: struct { kind: std.meta.Tag(host_settings.ConnectionChange), result: connection_edit_job.Result },
};

pub const ConnectionBackend = struct {
    allocator: std.mem.Allocator,
    detail: *const fn (*anyopaque, DetailRequest) anyerror!void,
    submit: *const fn (*anyopaque, connection.Name, host_settings.ConnectionChange) anyerror!void,
    check: ?struct {
        submit: *const fn (*anyopaque, u64, connection.Name, host_settings.ConnectionChange) anyerror!void,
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
const connection_order = @import("connection_order.zig");

pub const Row = settings_page.Row;
const row_count = std.enums.values(Row).len;

backend: ?Backend = null,
/// Which reference the person has open over the rows.
shown: settings_page.State = .{},
connection_rows: connections_panel.Rows = .{},
/// What the Host last answered about connections.
fetched: connections_cache.Fetched = .{},
/// What the last draw of the Connections reference showed.
drawn: connections_cache.Drawn = .{},
connection_notice: ?[]const u8 = null,
connection_editor: ?*ConnectionEditor = null,
/// The open form's last Test answer; the form shows it until its next Test starts.
check_words: [max_check_words]u8 = undefined,
/// What the dialog asked of the Host and has not heard back.
requests: settings_requests.Requests = .{},
connection_toolbar: Panel = .{},
refresh_state: connections_refresh.State = .{},
reference_list: Panel.KeyList = .{},
/// The preferences last read from the backend.
stored: settings_read.Stored = .{},
panel: Panel = .{},
model_choice: ModelChoice = .{},
fields: [row_count]Panel.Field = undefined,
failures: std.EnumArray(Row, ?[]const u8) = .initFill(null),
/// The effort labels the open effort choice shows; the panel points into them.
effort_choices: setting_words.EffortChoices = .{},
version: []const u8 = "",
upgrade_buffer: [upgrade_status.max_line_bytes]u8 = undefined,

pub fn widget(self: *Self) vxfw.Widget {
    return .{ .userdata = self, .eventHandler = event, .drawFn = draw };
}

/// The labels on the Settings dialog's box: its name on the top edge and the key that closes it on the bottom edge. Keys
/// and Connections open inside Settings and keep them, since esc steps back toward it.
pub const edges: @import("Dialog.zig").Edges = .{ .title = "Settings", .leave = "esc" };

/// The Connections reference adds its one key to the Settings box's bottom edge.
fn startupModelOpen(self: *const Self) bool {
    return self.model_choice.takesTyped();
}

pub fn edgeLabels(self: *const Self) @import("Dialog.zig").Edges {
    if (self.startupModelOpen()) return .{ .title = "Choose model", .leave = "type a model ID · esc" };
    if (self.connection_editor) |editor| return .{ .title = editor.title(), .leave = "esc" };
    return if (self.shown.connectionsOpen() and self.drawn.live != 0) .{ .title = edges.title, .leave = "tab · esc" } else edges;
}

/// What the Settings dialog shows; the dialog keeps its box while this stays the same.
pub const Page = enum { rows, choosing, keys, connections, editor };

pub fn shownPage(self: *const Self) Page {
    if (self.connection_editor != null) return .editor;
    if (self.shown.connectionsOpen()) return .connections;
    if (self.shown.referenceOpen()) return .keys;
    return if (self.hasChoice()) .choosing else .rows;
}

/// Whether a reference shows over the rows with no connection editor over it.
pub fn referenceShown(self: *const Self) bool {
    return self.shown.referenceOpen() and self.connection_editor == null;
}

/// Whether the person has a connection open in the editor.
pub fn editingConnection(self: *const Self) bool {
    return self.connection_editor != null;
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
    self.requests.detail = null;
}

pub fn takesKey(self: *const Self, key: vaxis.Key) bool {
    if (self.connection_editor != null) return true;
    if (@import("keypress.zig").named(key)) |name| {
        if (self.shown.referenceOpen() and (name == .page_up or name == .page_down)) return true;
        if (@import("tui_keys.zig").focus.get(name) != null) return true;
    }
    return (self.model_choice.isActive() and ModelChoice.takesKey(key)) or Panel.takesKey(key);
}

const Button = connections_cache.Button;
const page_buttons = Button.page.len;
const per_connection_buttons = Button.per_connection.len;
const page_labels = labelsOf(&Button.page);
const per_connection_labels = labelsOf(&Button.per_connection);

fn labelsOf(comptime buttons: []const Button) [buttons.len][]const u8 {
    var labels: [buttons.len][]const u8 = undefined;
    for (buttons, &labels) |button, *label| label.* = button.label();
    return labels;
}

/// Which buttons act now, one bit per `Button`: Add and the selected connection's Edit and Remove need the settings
/// editor and no edit in flight, Edit and Remove a saved connection that is not a sign-in, Check and the moves a
/// connection the Host serves, and Restart a Host that is not already restarting.
fn liveButtons(self: *const Self, list: []const connection_projection.Row, served: usize) u8 {
    const backend = self.backend orelse return 0;
    const at = self.shown.pickedEntry();
    const editing = backend.edit_connections != null and self.requests.detail == null and !self.requests.connection_edit;
    var live: u8 = 0;
    if (editing) live |= Button.add.bit();
    if (backend.restart_host != null and self.restartView() != .running) live |= Button.restart.bit();
    if (at >= list.len) return live;
    if (editing) if (list[at].saved) |saved| if (saved.credential != .sign_in) {
        live |= Button.edit.bit() | Button.remove.bit();
    };
    if (at < served and backend.check_connection != null) live |= Button.check.bit();
    if (at < served and backend.move_connection != null) live |= Button.up.bit() | Button.down.bit();
    return live;
}

/// Whether the open Connections reference draws its top row of buttons: it does when the page can add a connection or
/// restart the Host.
fn connectionsToolbar(self: *const Self) bool {
    const backend = self.backend orelse return false;
    return self.shown.connectionsOpen() and (backend.edit_connections != null or backend.restart_host != null);
}

/// What a Connections button does when pressed by a click or by Enter.
fn pressButton(self: *Self, button: Button) void {
    if (button.bit() & self.drawn.live == 0) return;
    switch (button) {
        .add => self.editorAction(.add),
        .edit => self.editorAction(.edit),
        .remove => self.editorAction(.remove),
        .check => self.askCheck(),
        .up => self.askMove(.up),
        .down => self.askMove(.down),
        .restart => self.askRestart(),
    }
}

pub fn takesPaste(self: *const Self) bool {
    return self.model_choice.isActive() or self.connection_editor != null;
}

pub fn upgradeTakesEscape(self: *const Self) bool {
    const backend = self.backend orelse return false;
    const run = backend.run(backend.context) orelse return false;
    return run.takesEscape();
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
    self.stored.values = backend.read(backend.context) catch {
        self.stored.failed = true;
        self.failures.set(.model, " · couldn't read settings");
        return;
    };
    self.stored.failed = false;
    if (was_failed) self.failures.set(.model, null);
}

fn provider(self: *const Self) ?connection.Name {
    return connection.Name.parse(if (self.stored.values.provider.len == 0) defaults.provider else self.stored.values.provider.slice());
}

fn model(self: *const Self) []const u8 {
    return if (self.stored.values.model.len == 0) defaults.recommended_model else self.stored.values.model.slice();
}

fn choiceEffort(self: *const Self) ?catalog.ReasoningEffort {
    return self.stored.values.reasoning_effort;
}

fn permissionMode(self: *const Self) protocol.PermissionMode {
    return self.stored.values.permission_mode orelse std.meta.stringToEnum(protocol.PermissionMode, defaults.permission_mode).?;
}

fn value(self: *const Self, row: Row) []const u8 {
    if (row == .keys or row == .memory or row == .connections) return "";
    if (row == .version) return self.version;
    if (self.stored.failed) return "unavailable";
    return switch (row) {
        .model => self.model(),
        .effort => setting_words.effort(self.choiceEffort()),
        .permissions => setting_words.permission(self.permissionMode()),
        .notifications => if (self.stored.values.notifications) "on" else "off",
        .sign_in => if (self.provider()) |saved| provider_route.signInOf(saved) orelse "unavailable" else "unavailable",
        .version, .memory, .keys, .connections => unreachable,
    };
}

fn tail(self: *Self, row: Row) ?[]const u8 {
    if (self.requests.saving == row) return " · saving";
    if (self.failures.get(row)) |failure| return failure;
    if (row != .version) return null;
    const backend = self.backend orelse return null;
    const available = if (backend.available) |read| read(backend.context) else null;
    return upgrade_status.versionTail(backend.run(backend.context), available, &self.upgrade_buffer);
}

fn bind(self: *Self) void {
    _ = self.model_choice.validate();
    const custom_choice = if (self.model_choice.isActive()) self.model_choice.field(@backingInt(Row.model)) else null;
    const startup_choice = self.startupModelOpen();
    for (std.enums.values(Row)) |row| self.fields[@backingInt(row)] = .{
        .label = switch (row) {
            .model => "Model",
            .effort => "Effort",
            .permissions => "Permissions",
            .notifications => "Notifications",
            .sign_in => "Sign-in",
            .connections => "Connections",
            .version => "Version",
            .memory => "Memory",
            .keys => "Keys",
        },
        .value = self.value(row),
        .tail = self.tail(row),
        .selectable = row != .memory,
        .visible = row != .memory and (!startup_choice or row == .model),
    };
    const caps = if (self.backend) |b| b.caps(b.context) else Caps{};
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
    if (row == .keys or row == .connections) {
        self.fetched.facts = null;
        if (row == .connections) {
            self.drawn.live = 0;
            self.readConnections();
            self.refreshStep(.{ .opened = self.clock() });
        }
        self.shown.update(.{ .opened = if (row == .keys) .keys else .connections });
        self.reference_list.rewind();
        ctx.consumeAndRedraw();
        return;
    }
    const backend = self.backend orelse {
        self.failures.set(row, " · settings unavailable");
        return;
    };
    if (self.requests.saving != null) return;
    self.failures.set(row, null);
    switch (row) {
        .version => backend.upgrade(backend.context) catch {
            self.failures.set(.version, " · couldn't start upgrade");
        },
        .sign_in => {
            if (backend.sign_in) |open| open(backend.context, ctx) catch |err| {
                if (err != error.DefaultsUnavailable) return err;
                self.failures.set(.sign_in, " · settings busy");
            };
            return;
        },
        .memory, .keys, .connections => unreachable,
        .model, .effort, .permissions, .notifications => {
            try self.refresh();
            if (self.stored.failed) {
                self.failures.set(row, " · couldn't read settings");
                return;
            }
        },
    }
    switch (row) {
        .model => {
            const saved_provider = self.provider() orelse {
                self.failures.set(.model, " · sign-in unavailable");
                return;
            };
            if (backend.models) |models|
                self.model_choice.openSource(.{ .context = backend.context, .read = models }, saved_provider, self.model())
            else
                self.model_choice.open(null, saved_provider, self.model());
            if (!self.model_choice.isActive()) self.failures.set(.model, " · models unavailable");
        },
        .effort => {
            self.effort_choices = .forModel(self.choiceEffort(), self.model());
            self.panel.openChoice(self.effort_choices.slice(), self.effort_choices.current);
        },
        .permissions => self.panel.openChoice(&setting_words.permission_labels, setting_words.permissionChoice(self.permissionMode())),
        .notifications => try self.save(ctx, row, .{ .notifications = !self.stored.values.notifications }),
        .sign_in, .version, .memory, .keys, .connections => {},
    }
    ctx.redraw = true;
}

fn pick(raw: *anyopaque, ctx: *vxfw.EventContext, field: usize, choice: usize) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    const row: Row = @fromBackingInt(@intCast(field));
    try self.save(ctx, row, switch (row) {
        .effort => .{
            .reasoning_effort = if (self.effort_choices.effortAt(choice)) |effort| .{ .set = effort } else .clear,
        },
        .permissions => .{ .permission_mode = .{ .set = setting_words.permissionAt(choice) } },
        .model, .notifications, .sign_in, .version, .memory, .keys, .connections => unreachable,
    });
}

fn pickModel(raw: *anyopaque, ctx: *vxfw.EventContext, id: []const u8) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (self.model_choice.pickedForStartup()) {
        const backend = self.backend.?;
        return backend.pick_startup_model.?(backend.context, ctx, self.model_choice.pickProvider().*, id);
    }
    try self.save(ctx, .model, .{
        .provider = .{ .set = self.model_choice.pickProvider().slice() },
        .model = .{ .set = id },
    });
}

fn save(self: *Self, ctx: *vxfw.EventContext, row: Row, edit: preferences.Edit) !void {
    const backend = self.backend.?;
    backend.save(backend.context, edit) catch {
        self.failures.set(row, " · couldn't save");
        ctx.redraw = true;
        return;
    };
    self.requests.saving = row;
    try self.poll();
    ctx.redraw = true;
}

/// What each listed connection shows beyond the Host's facts, by position in the Host's list.
fn readNotes(self: *const Self, facts: []const protocol.ConnectionFact, into: *[connection.max_served]Note) []const Note {
    const backend = self.backend orelse return &.{};
    const count = @min(facts.len, connection.max_served);
    for (facts[0..count], into[0..count]) |fact, *note| {
        const name = connection.Name.parse(fact.name.slice());
        note.* = .{
            .check = if (name) |parsed| if (backend.check_of) |check_of| check_of(backend.context, parsed) else .idle else .idle,
            .moved = if (name) |parsed| if (backend.moved_of) |moved_of| moved_of(backend.context, parsed) else null else null,
        };
    }
    return into[0..count];
}

/// The selected block is the connection `c` checks; nothing happens when the Host has not listed one.
fn askCheck(self: *Self) void {
    const backend = self.backend orelse return;
    const check = backend.check_connection orelse return;
    const snapshot = self.fetched.facts orelse return;
    const facts = snapshot.facts.slice();
    if (self.shown.pickedEntry() >= facts.len) return;
    const name = connection.Name.parse(facts[self.shown.pickedEntry()].name.slice()) orelse return;
    check(backend.context, name);
}

/// `r`, or a saved connection change, restarts the Host so it reads what was saved; the Host's line shows the outcome.
fn askRestart(self: *Self) void {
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

/// The selected block is the connection `u` and `d` move; the backend writes it and the result shows on its block.
fn askMove(self: *Self, direction: connection_order.Direction) void {
    const backend = self.backend orelse return;
    const move = backend.move_connection orelse return;
    const snapshot = self.fetched.facts orelse return;
    const facts = snapshot.facts.slice();
    if (self.shown.pickedEntry() >= facts.len) return;
    const name = connection.Name.parse(facts[self.shown.pickedEntry()].name.slice()) orelse return;
    move(backend.context, name, direction);
}

fn readConnections(self: *Self) void {
    const backend = self.backend orelse return;
    const read = backend.connections orelse return;
    self.fetched.facts = read(backend.context);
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

fn poll(self: *Self) !void {
    const backend = self.backend orelse return;
    const row = self.requests.saving orelse return;
    const state = backend.save_state(backend.context);
    switch (state) {
        .idle, .pending => return,
        .saved, .failed => {},
    }
    if (!self.startupModelOpen() or (row == .model and state == .saved)) self.cancelEdit();
    self.readValues();
    self.failures.set(row, if (state == .failed) " · couldn't save" else if (self.stored.failed) " · couldn't read settings" else null);
    self.requests.saving = null;
}

pub fn closeReference(self: *Self) void {
    self.shown.update(.closed);
    self.requests.detail = null;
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
        .saved => |saved| self.showSavedConnections(saved),
        .detail => |detail| changed: {
            if (self.requests.detail != detail.request.ticket) break :changed false;
            self.requests.detail = null;
            self.connectionDetail(detail.request, detail.result);
            break :changed true;
        },
        .checked => |check| self.connectionDraftChecked(check.ticket, check.result),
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
            if (detail.credential == .sign_in or !std.mem.eql(u8, &detail.revision, &request.target.revision)) {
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
                .responses_path = detail.responses_path,
                .keyless = detail.credential == .keyless,
                .dialect = detail.dialect,
            } });
        },
    }
}

fn connectionEdited(self: *Self, kind: std.meta.Tag(host_settings.ConnectionChange), result: connection_edit_job.Result) void {
    self.requests.connection_edit = false;
    self.connection_notice = switch (result) {
        .answered => |answer| switch (answer) {
            .committed => switch (kind) {
                .add => "Connection saved.",
                .edit => "Changes saved.",
                .remove => "Removal saved. Chats stay readable.",
            },
            .unchanged => "No changes to save.",
            .conflict => if (kind == .add) "That name is taken. Change the name and save again." else "Connection changed. Reopen it to edit.",
            .reserved => "That name is taken. Change the name and save again.",
            .failed => "Could not save. Exit Rui for private key cleanup instructions.",
            .unconfirmed => "Save could not be confirmed. Review settings.",
        },
        .failed => "Could not save the connection.",
        .unconfirmed => "Save could not be confirmed. Review settings.",
    };
    // The Host reads its connections only when it starts, so a saved change restarts it right away; the Host line shows
    // the restart and its outcome.
    if (result == .answered and result.answered == .committed) self.askRestart();
    const form = self.connection_editor orelse return;
    const refusal: ?Failure = switch (result) {
        .failed => |failure| if (failure.refusal) |refusal| refusal else .init(.settings_invalid, if (failure.cause == error.InvalidApiKey) "API key must be nonempty visible ASCII within the Host's key limit." else self.connection_notice.?),
        .answered => |answer| if (kind == .add and (answer == .conflict or answer == .reserved)) .init(.settings_invalid, self.connection_notice.?) else null,
        .unconfirmed => null,
    };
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
        .cancel = cancelConnection,
        .free = freeConnectionName,
        .check = if (edit.check != null) .{ .submit = submitConnectionCheck, .cancel = cancelConnectionCheck } else null,
    }, .{ .style = keys_panel.panel(caps).style, .unicode = caps.unicode }) catch {
        self.connection_notice = "Could not open the connection editor.";
        return;
    };
    self.connection_notice = null;
}

fn freeConnectionName(raw: *anyopaque, name: connection.Name) bool {
    const self: *Self = @ptrCast(@alignCast(raw));
    const saved = if (self.fetched.saved) |*snapshot| snapshot else return true;
    return saved.admitsNew(name);
}

fn closeConnectionEditor(self: *Self) void {
    if (self.connection_editor) |editor| editor.destroy(self.backend.?.edit_connections.?.allocator);
    self.connection_editor = null;
    self.requests.close_editor = false;
}

fn submitConnection(raw: *anyopaque, name: connection.Name, change: host_settings.ConnectionChange) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    const backend = self.backend.?;
    try backend.edit_connections.?.submit(backend.context, name, change);
    self.requests.connection_edit = true;
}

fn submitConnectionCheck(raw: *anyopaque, name: connection.Name, change: host_settings.ConnectionChange) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    const backend = self.backend.?;
    const ticket = self.requests.check_ticket +% 1;
    try backend.edit_connections.?.check.?.submit(backend.context, ticket, name, change);
    self.requests.check_ticket = ticket;
    self.requests.check = ticket;
}

fn cancelConnectionCheck(raw: *anyopaque) void {
    const self: *Self = @ptrCast(@alignCast(raw));
    const ticket = self.requests.check orelse return;
    self.requests.check = null;
    const backend = self.backend.?;
    backend.edit_connections.?.check.?.cancel(backend.context, ticket);
}

fn connectionDraftChecked(self: *Self, ticket: u64, result: anyerror!DraftCheckOutcome) bool {
    if (self.requests.check != ticket) return false;
    self.requests.check = null;
    const form = self.connection_editor orelse return false;
    form.checked(draftCheckWords(result, &self.check_words));
    return true;
}

const max_check_words = 192 + @import("outcome_code.zig").max_report_bytes;

fn draftCheckWords(result: anyerror!DraftCheckOutcome, out: *[max_check_words]u8) ?[]const u8 {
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
    const listing: []const u8 = switch (observed.listing) {
        .available => "Model list available.",
        .empty => "No usable model IDs. Enter a model ID manually.",
        .unlisted => "No model list to check. Enter a model ID manually.",
        .failed => |cause| switch (cause) {
            .none, .unreadable => "Could not read the model list. Enter a model ID manually.",
            .no_answer => "No answer from the model list address.",
            .unauthorized => "Model list request rejected (401 or 403).",
            .not_found => "Model list address returned 404. Enter a model ID manually.",
            .refused => "Provider refused the model list request.",
        },
    };
    var report: [@import("outcome_code.zig").max_report_bytes]u8 = undefined;
    return switch (observed.request) {
        .untried => listing,
        .accepted => std.fmt.bufPrint(out, "{s} Test request accepted.", .{listing}) catch unreachable,
        .no_answer => std.fmt.bufPrint(out, "{s} No answer to the test request.", .{listing}) catch unreachable,
        .rejected => |rejected| rejected: {
            const line = rejected.report.joined(&report);
            break :rejected if (line.len == 0)
                std.fmt.bufPrint(out, "{s} Provider refused the test request (HTTP {d}).", .{ listing, rejected.status }) catch unreachable
            else
                std.fmt.bufPrint(out, "{s} Provider refused the test request (HTTP {d}): {s}", .{ listing, rejected.status, line }) catch unreachable;
        },
    };
}

fn cancelConnection(raw: *anyopaque) void {
    const self: *Self = @ptrCast(@alignCast(raw));
    self.requests.close_editor = true;
}

const EditorAction = enum { add, edit, remove };

fn editorAction(self: *Self, action: EditorAction) void {
    const backend = self.backend orelse return;
    const edit = backend.edit_connections orelse return;
    if (self.requests.connection_edit or self.requests.detail != null) return;
    if (action == .add) return self.openConnectionEditor(.add);
    if (self.shown.pickedEntry() >= self.drawn.saved.len) return;
    const saved = self.drawn.saved[self.shown.pickedEntry()] orelse return;
    if (saved.credential == .sign_in) return;
    const target: @import("connection_form.zig").Target = .{ .name = saved.name, .label = saved.label, .revision = saved.revision };
    if (action == .remove) return self.openConnectionEditor(.{ .remove = target });
    self.requests.detail_ticket +%= 1;
    const request: DetailRequest = .{ .ticket = self.requests.detail_ticket, .target = target };
    edit.detail(backend.context, request) catch {
        self.connection_notice = "Could not open the connection editor.";
        return;
    };
    self.requests.detail = request.ticket;
    self.connection_notice = null;
}

fn clickPageButton(raw: *anyopaque, _: *vxfw.EventContext, at: usize) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    self.pressButton(Button.page[at]);
}

fn clickConnectionButton(raw: *anyopaque, at: usize) void {
    const self: *Self = @ptrCast(@alignCast(raw));
    self.pressButton(Button.per_connection[at]);
}

fn event(raw: *anyopaque, ctx: *vxfw.EventContext, input: vxfw.Event) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (self.model_choice.isActive() and !self.model_choice.validate()) {
        ctx.consumeAndRedraw();
        return;
    }
    if (input == .tick) {
        if (self.fetched.changed) {
            self.fetched.changed = false;
            if (self.shown.connectionsOpen()) ctx.redraw = true;
        }
        const was_saving = self.requests.saving != null;
        try self.poll();
        if (was_saving) ctx.redraw = true;
        if (self.shown.connectionsOpen()) {
            self.refreshStep(.{ .tick = self.clock() });
            const drawn = if (self.fetched.facts) |facts| facts.now else null;
            self.readConnections();
            if (connections_refresh.redraw(drawn, if (self.fetched.facts) |facts| facts.now else null)) ctx.redraw = true;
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
        if (self.requests.close_editor) self.closeConnectionEditor();
        return;
    }
    if (self.shown.referenceOpen()) {
        if (self.shown.connectionsOpen() and input == .key_press) {
            const key = input.key_press;
            if (@import("keypress.zig").named(key)) |name| if (@import("tui_keys.zig").focus.get(name)) |direction| {
                self.shown.update(.{ .tabbed = .{ .reverse = direction == .previous, .count = std.enums.values(Button).len, .live = self.drawn.live } });
                return ctx.consumeAndRedraw();
            };
            if (@import("keypress.zig").isEnter(key)) if (self.shown.button) |at| {
                self.pressButton(@fromBackingInt(@intCast(at)));
                return ctx.consumeAndRedraw();
            };
        }
        // With a toolbar the page is two child surfaces, each taking its own clicks; passing one on too would press twice.
        if (input == .mouse and self.connectionsToolbar()) return;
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
    if (self.connection_editor) |editor| {
        var surface = try editor.widget().draw(ctx);
        surface.widget = self.widget();
        return surface;
    }
    if (self.shown.referenceOpen()) return self.drawReference(ctx);
    self.bind();
    const size = ctx.max.size();
    if (size.width == 0 or size.height == 0) return .empty(self.widget());
    const memory = if (self.backend) |backend| (if (backend.memory) |read| read(backend.context) else null) else null;
    const text = try @import("memory_text.zig").fit(ctx.arena, memory, self.panel.props.unicode, Panel.valueWidth(size.width));
    self.fields[@backingInt(Row.memory)].value = text;
    self.fields[@backingInt(Row.memory)].visible = text.len != 0 and !self.startupModelOpen();
    const surface = try self.panel.widget().draw(ctx);
    const children = try ctx.arena.alloc(vxfw.SubSurface, 1);
    children[0] = .{ .origin = .{ .row = 0, .col = 0 }, .surface = surface };
    return .{ .widget = self.widget(), .size = surface.size, .buffer = &.{}, .children = children, .cursor = surface.cursor };
}

/// The entry the settings core says the person is on; a move goes back to it.
fn pickable(self: *Self) Panel.KeyList.Picked {
    return .{ .selected = self.shown.pickedEntry(), .on_pick = .{ .userdata = self, .picked = picked } };
}

fn picked(raw: *anyopaque, entry: usize) void {
    const self: *Self = @ptrCast(@alignCast(raw));
    self.shown.update(.{ .picked = entry });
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
    const saved = if (self.fetched.saved) |*snapshot| snapshot else null;
    var entries: [connection_projection.max_rows]connection_projection.Row = undefined;
    const list = connection_projection.join(&entries, saved, loaded);
    self.drawn.saved = @splat(null);
    for (list, 0..) |row, index| if (row.saved) |item| {
        self.drawn.saved[index] = item.*;
    };
    const entry = self.shown.pickedEntry();
    const live = self.liveButtons(list, loaded.len);
    self.drawn.live = live;
    const fields = if (list.len != 0 or self.fetched.facts != null or self.fetched.saved != null)
        self.connection_rows.build(list, self.readNotes(loaded, &self.drawn.notes), if (self.fetched.facts) |snapshot| snapshot.now else self.clock(), caps.unicode, if (entry < list.len) entry else null)
    else
        self.connection_rows.placeholder(&unavailable_rows);
    self.drawn.restart = self.restartView();
    self.reference_list.present(.{
        .fields = self.connection_rows.withHost(fields, self.hostLine(), caps.unicode),
        .blocks = self.connection_rows.blocks(),
        .single_column = true,
        .style = keys.style,
        .strong = keys.strong,
        .buttons = if (self.connection_rows.button_row) |row| .{
            .row = row,
            .labels = &per_connection_labels,
            .idle = ~(live >> page_buttons) & ((@as(u8, 1) << per_connection_buttons) - 1),
            .focused = if (self.shown.button) |at| if (at >= page_buttons) at - page_buttons else null else null,
            .userdata = self,
            .pressed = clickConnectionButton,
        } else null,
    }, self.pickable());
    if (!self.connectionsToolbar()) {
        var surface = try self.reference_list.widget().draw(ctx);
        surface.widget = self.widget();
        return surface;
    }
    const size = ctx.max.size();
    const notice = if (self.requests.detail != null) "Reading saved connection..." else if (self.requests.connection_edit) "Saving to Host settings..." else self.connection_notice orelse if (self.fetched.saved_unreadable) @as(?[]const u8, "Saved connections are unavailable.") else null;
    // The notice row stays when it is empty and every action shows, dimmed when it does nothing now, so the page is as
    // large from its first frame as it ever gets and a selected row or a passing notice never reshapes the dialog.
    const toolbar_height: u16 = @min(size.height, 2);
    const content = try self.reference_list.widget().draw(ctx.withConstraints(.{}, .{ .width = size.width, .height = size.height - toolbar_height }));
    const on_page = if (self.shown.button) |at| at < page_buttons else false;
    if (on_page) self.connection_toolbar.place(self.shown.button.?);
    self.connection_toolbar.present(.{
        .title = notice orelse "",
        .top_rule = false,
        .actions = &page_labels,
        .idle_actions = ~live & ((@as(u8, 1) << page_buttons) - 1),
        .keyboard = on_page,
        .on_activate = clickPageButton,
        .userdata = self,
        .style = keys.style,
        .unicode = caps.unicode,
    });
    const toolbar = try self.connection_toolbar.widget().draw(ctx.withConstraints(.{}, .{ .width = size.width, .height = toolbar_height }));
    const children = try ctx.arena.alloc(vxfw.SubSurface, 2);
    children[0] = .{ .origin = .{ .row = 0, .col = 0 }, .surface = toolbar };
    children[1] = .{ .origin = .{ .row = toolbar_height, .col = 0 }, .surface = content };
    // The page ends where the list ends, so the dialog's box is no larger than what it shows.
    return .{ .widget = self.widget(), .size = .{ .width = @max(toolbar.size.width, content.size.width), .height = toolbar_height + content.size.height }, .buffer = &.{}, .children = children };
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
    /// The connections `c` asked the Host to check, in order, and what each now shows.
    checked: [4]?connection.Name = @splat(null),
    checked_count: usize = 0,
    check_shown: ConnectionCheck = .idle,
    /// The connections `u` and `d` asked to move, in order, and what the saved file answers.
    moved: [8]?struct { name: connection.Name, direction: connection_order.Direction } = @splat(null),
    moved_count: usize = 0,
    /// What the saved document last answered, per connection moved.
    move_shown: ?connections_panel.Moved = null,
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

    fn backend(self: *Fixture) Backend {
        return .{ .context = self, .read = read, .save = saveEdit, .save_state = saveState, .upgrade = upgrade, .run = run, .caps = caps, .memory = memory, .connections = connections, .ask_connections = askConnections, .check_connection = checkConnection, .check_of = checkOf, .move_connection = moveConnection, .moved_of = movedOf, .restart_host = restartHost, .restart_of = restartOf, .seconds = seconds };
    }
    fn requestDetail(raw: *anyopaque, request: DetailRequest) !void {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        self.requested_detail = request;
    }
    fn removeConnection(raw: *anyopaque, name: connection.Name, change: host_settings.ConnectionChange) !void {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        if (change != .remove) return error.UnexpectedConnectionEdit;
        self.removed = .{ .name = name, .revision = change.remove };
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
    fn checkConnection(raw: *anyopaque, name: connection.Name) void {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        if (self.checked_count < self.checked.len) self.checked[self.checked_count] = name;
        self.checked_count += 1;
    }
    fn moveConnection(raw: *anyopaque, name: connection.Name, direction: connection_order.Direction) void {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        if (self.moved_count < self.moved.len) self.moved[self.moved_count] = .{ .name = name, .direction = direction };
        self.moved_count += 1;
    }
    fn movedOf(raw: *anyopaque, name: connection.Name) ?connections_panel.Moved {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        return if (self.moved_count > 0 and self.moved[self.moved_count - 1].?.name.eql(name)) self.move_shown else null;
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
    fn read(raw: *anyopaque) !preferences.Values {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        self.read_calls += 1;
        if (self.fail_read) return error.AccessDenied;
        return self.values;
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
    fn run(raw: *anyopaque) ?upgrade_status.Run {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        return self.status;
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

/// Tab until the keyboard is on `button`, as a person would; fails when Tab never reaches it (it is idle or not drawn).
fn tabTo(page: *Self, ctx: *vxfw.EventContext, button: Button) !void {
    for (0..2 * std.enums.values(Button).len + 2) |_| {
        if (page.shown.button == @as(?usize, @backingInt(button))) return;
        try press(page, ctx, vaxis.Key.tab);
    }
    return error.ButtonNotReached;
}

/// The page as a terminal shows it, children included, one line per row.
fn pageText(page: *Self, arena: std.mem.Allocator, width: u16, height: u16) ![]const u8 {
    const surface = try page.widget().draw(.{ .arena = arena, .cell_arena = arena, .min = .{}, .max = .{ .width = width, .height = height }, .cell_size = .{} });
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
    try std.testing.expectEqualStrings(defaults.recommended_model, page.model());
    fixture.save_status = .saved;
    try page.widget().handleEvent(&ctx, .tick);
    try std.testing.expectEqualStrings(chosen_model, page.model());
    try std.testing.expectEqual(@as(?[]const u8, null), page.failures.get(.model));

    page.select(.effort);
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expectEqualStrings("model default", page.effort_choices.slice()[0]);
    for (page.effort_choices.slice()[1..]) |text| try std.testing.expect(capability.supportsReasoningEffort(catalog.shipped, page.model(), std.meta.stringToEnum(catalog.ReasoningEffort, text).?));
    try std.testing.expect(page.effort_choices.slice().len > 1);
    const chosen_effort = page.effort_choices.effortAt(1).?;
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

    page.select(.sign_in);
    fixture.last_edit = null;
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expectEqual(@as(?preferences.Edit, null), fixture.last_edit);
    page.select(.version);
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expectEqual(@as(usize, 1), fixture.upgrades);
    try std.testing.expectEqualStrings(upgrade_status.fieldTail(.checking, &page.upgrade_buffer), page.tail(.version).?);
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

test "startup model choice survives a pending Settings save until a model edit succeeds" {
    const name = connection.Name.parse("openai").?;
    const menu: picker.Menu = .{ .entries = &.{.{
        .id = "local-offered",
        .known = false,
        .catalogued = false,
        .providers = connection_names.NameSet.of(&.{name}),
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
            try std.testing.expectEqualStrings("local-offered", page.model());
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
            // The closed line box: rounded corners on the top and bottom rules, and the draft text starting two columns in, past the side line and its ground.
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

test "App settings page text and ground at 99x20 and 46x20" {
    var fixture: Fixture = .{};
    fixture.values.reasoning_effort = .low;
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
        try std.testing.expect(std.mem.indexOf(u8, text, "   Sign-in         ChatGPT") != null);
        try std.testing.expect(std.ascii.findIgnoreCase(text, "codex") == null);
        try std.testing.expect(std.mem.indexOf(u8, text, "   Version         0.60.0 · up to date") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "Rui") != null);
        const ground = widget_style.of(.{}, .{});
        try std.testing.expectEqual(ground.bg, screen.readCell(0, surface.size.height - 1).?.style.bg);
        try std.testing.expectEqual(widget_style.of(.{}, .{ .background = .selection }).bg, screen.readCell(0, 1).?.style.bg);
    }
}

test "App settings sign-in and effort choices reflect saved values without assuming a provider" {
    var fixture: Fixture = .{};
    for ([_][2][]const u8{ .{ "codex", "ChatGPT" }, .{ "chatgpt", "ChatGPT" }, .{ "openai", "API key" } }) |case| {
        try fixture.values.provider.set(case[0]);
        var shown: Self = .{ .backend = fixture.backend() };
        try shown.refresh();
        shown.bind();
        try std.testing.expectEqualStrings(case[1], shown.fields[@backingInt(Row.sign_in)].value);
    }
    try fixture.values.provider.set("openai");
    var page: Self = .{ .backend = fixture.backend() };
    try page.refresh();
    page.bind();
    try std.testing.expectEqualStrings("API key", page.fields[@backingInt(Row.sign_in)].value);
    try std.testing.expectEqualStrings("model default", page.fields[@backingInt(Row.effort)].value);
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
    try std.testing.expectEqualStrings("unavailable", page.fields[@backingInt(Row.sign_in)].value);
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expect(!page.hasChoice());
    try std.testing.expectEqualStrings(" · models unavailable", page.failures.get(.model).?);
    for (catalog.shipped) |entry| if (entry.openai_listed and !entry.efforts.contains(.max)) {
        try fixture.values.model.set(entry.id);
        break;
    };
    fixture.values.reasoning_effort = .max;
    page.select(.effort);
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expectEqual(@as(?usize, null), page.panel.cursor.choice.?.list.current.one);
    page.cancelChoice();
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
            .{ .id = "future-chat", .known = false, .catalogued = false, .providers = connection_names.NameSet.of(&.{provider_route.nameOf(.codex)}) },
            .{ .id = "api-only", .known = false, .catalogued = false, .providers = connection_names.NameSet.of(&.{provider_route.nameOf(.openai)}) },
            .{ .id = "text-embedding-3-small", .known = true, .catalogued = true, .providers = connection_names.NameSet.of(&provider_route.built_in_names) },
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
    try press(&page, &ctx, vaxis.Key.enter);
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expectEqualStrings("future-chat", fixture.last_edit.?.model.set);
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

test "App settings Sign-in row opens the shared sign-in screen on Enter" {
    const SignIn = struct {
        opens: usize = 0,
        busy: bool = false,
        fn open(raw: *anyopaque, _: *vxfw.EventContext) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.busy) return error.DefaultsUnavailable;
            self.opens += 1;
        }
    };
    var owner: SignIn = .{};
    var fixture: Fixture = .{};
    var backend = fixture.backend();
    var page: Self = .{ .backend = backend };
    try page.refresh();
    backend.context = &owner;
    backend.sign_in = SignIn.open;
    page.backend = backend;
    page.select(.sign_in);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expectEqual(@as(usize, 1), owner.opens);
    try std.testing.expect(!page.hasChoice());
    owner.busy = true;
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expectEqual(@as(usize, 1), owner.opens);
    try std.testing.expectEqualStrings(" · settings busy", page.failures.get(.sign_in).?);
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

test "App settings Keys and Connections are last and Keys opens by Enter or click without a backend" {
    try std.testing.expectEqual(row_count - 2, @as(usize, @backingInt(Row.keys)));
    try std.testing.expectEqual(row_count - 1, @as(usize, @backingInt(Row.connections)));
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
            try page.widget().handleEvent(&ctx, .{ .mouse = .{ .button = .left, .type = .press, .row = @intCast(page.panel.body.top + @as(u16, @backingInt(Row.keys)) - 1), .col = 4, .mods = .{} } });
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
            .{ .memory = .{ .rui = 38 * view.mib, .tools = 120 * view.mib }, .expected = if (unicode) "Memory          rui 38 MB · tools 120 MB" else "Memory          rui 38 MB . tools 120 MB" },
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
                    // At 46 columns a one-column row cuts long meanings, so only the first word must show there.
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

test "SUI-251 Check checks the selected connection of the open Connections reference, shows what it found under that connection alone, and acts nowhere else" {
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
    // On the Settings page itself, Tab and Enter never reach a Connections button.
    try press(&page, &ctx, vaxis.Key.tab);
    try std.testing.expectEqual(@as(?usize, null), page.shown.button);
    try std.testing.expectEqual(@as(usize, 0), fixture.checked_count);
    page.select(.connections);
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expect(page.shown.referenceOpen());
    // A draw places the blocks the selection moves over and the buttons Tab walks.
    const before = try pageText(&page, arena.allocator(), 40, 20);
    try std.testing.expectEqualStrings("tab · esc", page.edgeLabels().leave);
    // No letter is a Connections key any more: c types nothing here and checks nothing.
    try std.testing.expect(!page.takesKey(.{ .codepoint = 'c' }));
    try std.testing.expect(std.mem.indexOf(u8, before, "Check") != null);
    // The router asks takesKey first; Tab and Enter must be the page's.
    try std.testing.expect(page.takesKey(.{ .codepoint = vaxis.Key.tab }) and page.takesKey(.{ .codepoint = vaxis.Key.enter }));
    try tabTo(&page, &ctx, .check);
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expectEqual(@as(usize, 1), fixture.checked_count);
    try std.testing.expect(fixture.checked[0].?.eql(connection.Name.parse("work").?));
    // The keyboard stays on Check while Down moves the selection, so Enter checks the next connection.
    try press(&page, &ctx, vaxis.Key.down);
    _ = try pageText(&page, arena.allocator(), 40, 20);
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expect(fixture.checked[1].?.eql(connection.Name.parse("home").?));
    fixture.check_shown = .{ .done = .{ .failed = .unauthorized } };
    try std.testing.expect(std.mem.indexOf(u8, try pageText(&page, arena.allocator(), 40, 20), "key or sign-in rejected") != null);
    // A tick redraws when a check moves, and not when nothing did.
    ctx.redraw = false;
    try page.widget().handleEvent(&ctx, .tick);
    try std.testing.expect(!ctx.redraw);
    fixture.check_shown = .checking;
    try page.widget().handleEvent(&ctx, .tick);
    try std.testing.expect(ctx.redraw);
    // Without a listed connection there is nothing to check.
    fixture.snapshot = null;
    try page.widget().handleEvent(&ctx, .tick);
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expectEqual(@as(usize, 2), fixture.checked_count);
    try std.testing.expectEqualStrings("esc", edges.leave);
}

test "SUI-253 Move up and Move down move the selected connection of the open Connections reference, show the saved file's answer under that connection alone, and act nowhere else" {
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
    _ = try pageText(&page, arena.allocator(), 40, 20);
    try std.testing.expect(!page.takesKey(.{ .codepoint = 'u' }) and !page.takesKey(.{ .codepoint = 'd' }));
    const Shown = struct { direction: Button, shown: connections_panel.Moved };
    const cases = [_]Shown{
        .{ .direction = .up, .shown = .moving },
        .{ .direction = .down, .shown = .down },
        .{ .direction = .up, .shown = .first },
        .{ .direction = .down, .shown = .uncertain },
        .{ .direction = .down, .shown = .absent },
        .{ .direction = .up, .shown = .failed },
    };
    for (cases, 1..) |case, count| {
        fixture.move_shown = case.shown;
        try tabTo(&page, &ctx, case.direction);
        try press(&page, &ctx, vaxis.Key.enter);
        try std.testing.expectEqual(count, fixture.moved_count);
        try std.testing.expect(fixture.moved[count - 1].?.name.eql(connection.Name.parse("work").?));
        var notes: [connection.max_served]Note = @splat(.{});
        const read = page.readNotes(snapshot.facts.slice(), &notes);
        try std.testing.expectEqual(@as(?connections_panel.Moved, case.shown), read[0].moved);
        try std.testing.expectEqual(@as(?connections_panel.Moved, null), read[1].moved);
    }
    try std.testing.expect(fixture.moved[0].?.direction == .up and fixture.moved[1].?.direction == .down);
    // The second connection is the one moved once it is selected.
    try press(&page, &ctx, vaxis.Key.down);
    _ = try pageText(&page, arena.allocator(), 40, 20);
    try tabTo(&page, &ctx, .up);
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expect(fixture.moved[cases.len].?.name.eql(connection.Name.parse("home").?));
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
        .{ .view = .{ .done = .restarted }, .words = "restarted", .line = "Host: restarted" },
        .{ .view = .{ .done = .failed }, .words = "stop failed", .line = "Host: stop failed" },
    };
    // The Host line shows whether or not the Host's facts could be read, so a restart that left no readable Host still says why.
    for ([_]bool{ true, false }) |readable| for (shown) |case| {
        fixture.snapshot = if (readable) snapshot else null;
        page.fetched.facts = fixture.snapshot;
        fixture.restart_shown = .{ .view = case.view, .words = case.words };
        // A tick sees the change and redraws; the next draws it and a second tick sees nothing new.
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
        var fixture: Fixture = .{ .snapshot = read };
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
            try std.testing.expect(std.mem.indexOf(u8, text, "resets in 1 d 0 h") != null);
            try std.testing.expect(std.mem.indexOf(u8, text, "no usage for browser sign-ins") != null);
        } else try std.testing.expect(std.mem.indexOf(u8, text, "the Host cannot be read") != null);
        try press(&page, &ctx, vaxis.Key.enter);
        try std.testing.expect(page.shown.referenceOpen());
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
    try tabTo(&page, &events, .edit);
    try press(&page, &events, vaxis.Key.enter);
    const request = fixture.requested_detail.?;
    try std.testing.expectEqualDeep(saved.revision, request.target.revision);
    // Leaving the reference cancels which detail may open a form, even if its read has completed.
    page.closeReference();
    page.updateConnections(.{ .detail = .{ .request = request, .result = .{ .found = .{
        .name = saved.name,
        .label = saved.label.slice(),
        .base_url = "http://localhost:8700/v1",
        .responses_path = try .from(connection.Family.responses.defaultPath()),
        .dialect = .@"open-responses/1",
        .revision = saved.revision,
        .credential = .keyless,
    } } } });
    try std.testing.expectEqual(null, page.connection_editor);

    page.select(.connections);
    try press(&page, &events, vaxis.Key.enter);
    _ = try page.widget().draw(frame);
    try tabTo(&page, &events, .remove);
    try press(&page, &events, vaxis.Key.enter);
    try std.testing.expectEqual(null, fixture.removed);
    snapshot.entries[0].revision = @splat(43);
    page.updateConnections(.{ .saved = snapshot });
    _ = try page.widget().draw(frame);
    try press(&page, &events, vaxis.Key.tab);
    _ = try page.widget().draw(frame);
    try press(&page, &events, vaxis.Key.enter);
    try std.testing.expectEqualDeep(saved.revision, fixture.removed.?.revision);
    try std.testing.expect(fixture.removed.?.name.eql(saved.name));
}

test "Connection draft Test settlement preserves the current form ticket" {
    var page: Self = .{ .requests = .{ .check = 2 } };
    page.updateConnections(.{ .checked = .{ .ticket = 1, .result = .{ .observed = .{ .listing = .available } } } });
    try std.testing.expectEqual(@as(?u64, 2), page.requests.check);
    page.updateConnections(.{ .checked = .{ .ticket = 2, .result = error.Cancelled } });
    try std.testing.expectEqual(@as(?u64, null), page.requests.check);
}

test "Connection draft Test words name the listing, then what the provider said to the test request" {
    var out: [max_check_words]u8 = undefined;
    const refusal = @import("failure_report.zig").Report.ofMessage("`input[3]` did not match any supported type");
    const cases = [_]struct { result: anyerror!DraftCheckOutcome, words: ?[]const u8 }{
        .{ .result = error.Cancelled, .words = null },
        .{ .result = .invalid, .words = "Review the connection settings and try again." },
        .{ .result = .{ .observed = .{ .listing = .unlisted } }, .words = "No model list to check. Enter a model ID manually." },
        .{ .result = .{ .observed = .{ .listing = .{ .failed = .unauthorized } } }, .words = "Model list request rejected (401 or 403)." },
        .{ .result = .{ .observed = .{ .listing = .available, .request = .accepted } }, .words = "Model list available. Test request accepted." },
        .{ .result = .{ .observed = .{ .listing = .{ .failed = .not_found }, .request = .no_answer } }, .words = "Model list address returned 404. Enter a model ID manually. No answer to the test request." },
        .{ .result = .{ .observed = .{ .listing = .available, .request = .{ .rejected = .{ .status = 401, .report = .{} } } } }, .words = "Model list available. Provider refused the test request (HTTP 401)." },
        .{
            .result = .{ .observed = .{ .listing = .available, .request = .{ .rejected = .{ .status = 400, .report = refusal } } } },
            .words = "Model list available. Provider refused the test request (HTTP 400): `input[3]` did not match any supported type",
        },
    };
    for (cases) |case| {
        const words = draftCheckWords(case.result, &out);
        if (case.words) |expected| try std.testing.expectEqualStrings(expected, words.?) else try std.testing.expectEqual(@as(?[]const u8, null), words);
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

test "a click on a Connections button presses it once through the page's surfaces, and an idle or missing one never" {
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
        const Case = struct { label: []const u8, restarts: usize = 0, checks: usize = 0 };
        // Edit is idle: the work connection is served but not saved, and this page has no settings editor.
        for ([_]Case{
            .{ .label = "Restart Host", .restarts = @intFromBool(restartable) },
            .{ .label = "Check", .checks = 1 },
            .{ .label = "Edit" },
        }) |case| {
            fixture.restarts = 0;
            fixture.checked_count = 0;
            const text = try pageText(&page, a, 60, 20);
            const at = std.mem.indexOf(u8, text, case.label) orelse {
                // Restart Host is not drawn when the Host cannot be restarted from here.
                try std.testing.expect(!restartable and case.restarts == 0);
                continue;
            };
            const line_start = if (std.mem.lastIndexOfScalar(u8, text[0..at], '\n')) |nl| nl + 1 else 0;
            const row: i16 = @intCast(std.mem.count(u8, text[0..at], "\n"));
            const col: i16 = @intCast(try std.unicode.utf8CountCodepoints(text[line_start..at]));
            const surface = try page.widget().draw(.{ .arena = a, .cell_arena = a, .min = .{}, .max = .{ .width = 60, .height = 20 }, .cell_size = .{} });
            const click: vxfw.Event = .{ .mouse = .{ .button = .left, .type = .press, .mods = .{}, .row = row, .col = col } };
            // The terminal hands a click to the page and to the surface under it, as vxfw routes it.
            try page.widget().handleEvent(&ctx, click);
            for (surface.children) |child| {
                const local_row = row - child.origin.row;
                const local_col = col - child.origin.col;
                if (local_row < 0 or local_col < 0 or local_row >= child.surface.size.height or local_col >= child.surface.size.width) continue;
                try child.surface.widget.handleEvent(&ctx, .{ .mouse = .{ .button = .left, .type = .press, .mods = .{}, .row = @intCast(local_row), .col = @intCast(local_col) } });
            }
            try std.testing.expectEqual(case.restarts, fixture.restarts);
            try std.testing.expectEqual(case.checks, fixture.checked_count);
        }
    }
}
