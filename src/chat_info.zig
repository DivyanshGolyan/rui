const connection_display = @import("connection_display.zig");
const std = @import("std");
const glyphs = @import("widgets/glyphs.zig");
const text_cut = @import("text_cut.zig");
const Caps = @import("terminal.zig").Caps;
const card_box = @import("card_box.zig");
const connection_names = @import("connection_names.zig");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const Panel = @import("widgets/Panel.zig");
const cell_line = vxfw.cell_line;
const provider_route = @import("provider_route.zig");
const Footer = @import("widgets/Footer.zig");
const status = @import("status_page.zig");
const catalog = @import("model_catalog.zig");
const capability = @import("model_capability.zig");
const model_effort = @import("model_effort.zig");
const tools = @import("built_in_tool.zig");
const session_line = @import("session_line.zig");
const setting_words = @import("setting_words.zig");
const ModelChoice = @import("model_choice.zig");
const keymap = @import("keymap.zig");
const keypress = @import("keypress.zig");
const Editor = @import("DraftEditor.zig");
const panel_editor = @import("panel_editor.zig");
const TerminalText = @import("TerminalText.zig");
const shortPath = @import("home_path.zig").shortPath;
const view = @import("overview_view.zig");
const widget_style = @import("widget_style.zig");
const Self = @This();
const focus = @import("chat_info_focus.zig");
const connection = @import("connection.zig");

const effort_row = @backingInt(focus.Focus.effort);
const permissions_row = @backingInt(focus.Focus.permissions);
const tools_row = @backingInt(focus.Focus.tools);
const model_row = @backingInt(focus.Focus.model);
const account_row = @backingInt(focus.Focus.account);
const rename_row = @backingInt(focus.Focus.rename);
const archive_row = @backingInt(focus.Focus.archive);
const copy_row = @backingInt(focus.Focus.copy);
const context_row = account_row + 1;
const info_rows = @import("chat_info_rows.zig");
const chat_edit = @import("chat_info_edit.zig");
const ChatRead = @import("chat_info_read.zig");
const row_count = info_rows.row_count;

pub const SaveState = @import("chat_info_save.zig").SaveState;
pub const Edit = @import("pending_command.zig").Edit;

pub const DraftEdit = union(enum) {
    connection: connection.Name,
    model: []const u8,
    effort: ?catalog.ReasoningEffort,
};

pub const DraftChoice = @import("chat_creation.zig").Settings;

pub const Backend = struct {
    context: *anyopaque,
    read: *const fn (*anyopaque, *status.Session) anyerror!void,
    configure: *const fn (*anyopaque, Edit) anyerror!void,
    archive: *const fn (*anyopaque) anyerror!view.IntentAdmission,
    copy_last_answer: *const fn (*anyopaque, *vxfw.EventContext) anyerror!void,
    models: *const fn (*anyopaque) ModelChoice.Snapshot,
    ask_models: *const fn (*anyopaque, view.ModelRequest) void,
    choose_draft: ?*const fn (*anyopaque, DraftEdit) anyerror!void = null,
};

pub const Props = struct {
    caps: Caps = .{},
    copied: bool = false,
    draft: ?DraftChoice = null,
    save: SaveState = .idle,
    configure_latest: ?@import("configure_outcome.zig").Original = null,
};

pub fn present(self: *Self, props: Props) void {
    self.props = props;
    self.bind();
}

pub const Row = enum {
    connection,
    model,
    effort,

    pub fn index(self: Row) usize {
        return switch (self) {
            .connection => account_row,
            .model => model_row,
            .effort => effort_row,
        };
    }
};

rows: info_rows.State = .{},
props: Props = .{},
backend: Backend,
home: []const u8 = "",
read: ChatRead = .{},
panel: Panel = .{ .props = .{ .title = "Chat", .action_gap = 1, .bottom_gap = true, .top_rule = false } },
fields: [rename_row]Panel.Field = undefined,
actions: [3][]const u8 = undefined,
effort_choices: setting_words.EffortChoices = .{},
editing: chat_edit.Editing = .none,
model_choice: ModelChoice = .{},
account_choices: connection_names.NameSet = .{},
account_labels: [connection.max_served][]const u8 = undefined,
rename_bytes: [status.max_label_bytes]u8 = undefined,
rename_editor: Editor = .initLocked(&.{}, .line_refusals_release),
pasting: bool = false,

pub fn clearUnconfirmed(self: *Self, resolved: @import("configure_outcome.zig").Resolved) void {
    _ = info_rows.step(&self.rows, .{ .resolved = resolved.original });
}

fn note(self: *Self, row: usize, text: ?[]const u8) void {
    _ = info_rows.step(&self.rows, .{ .noted = .{ .row = row, .note = text } });
}

pub fn widget(self: *Self) vxfw.Widget {
    return .{ .userdata = self, .eventHandler = event, .drawFn = draw };
}

pub fn retireFrame(self: *Self) void {
    self.panel.retireFrame();
}

pub fn bodyWidget(self: *Self) vxfw.Widget {
    return .{ .userdata = self, .eventHandler = event, .drawFn = drawBody };
}

pub fn footerWidget(self: *Self) vxfw.Widget {
    return .{ .userdata = self, .drawFn = drawFooter };
}

pub fn openStandaloneChoice(self: *Self, ctx: *vxfw.EventContext, row: Row) !void {
    const index = row.index();
    if (info_rows.step(&self.rows, .{ .opened = index }) != .open) return;
    self.cancelEdit();
    self.bind();
    self.panel.select(index);
    try activate(self, ctx, index);
}

pub fn standaloneOpen(self: *const Self) bool {
    return self.rows.standalone != null and !info_rows.pending(self.rows);
}

pub fn standaloneField(self: *const Self) ?Row {
    const shown = self.rows.standalone orelse return null;
    return for (std.enums.values(Row)) |row| {
        if (row.index() == shown.row) break row;
    } else unreachable;
}

pub fn standaloneUnconfirmed(self: *const Self) bool {
    return info_rows.standaloneUnconfirmed(self.rows);
}

pub fn saving(self: *const Self) bool {
    return self.rows.saving != null;
}

pub fn closeStandaloneChoice(self: *Self) void {
    _ = info_rows.step(&self.rows, .closed);
    self.cancelEdit();
}

pub fn standaloneWidget(self: *Self) vxfw.Widget {
    return .{ .userdata = self, .eventHandler = standaloneEvent, .drawFn = drawStandalone };
}

fn drawStandalone(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *Self = @ptrCast(@alignCast(raw));
    self.bind();
    if (!self.standaloneOpen()) {
        self.retireFrame();
        return .empty(self.standaloneWidget());
    }
    if (self.panel.listCursor(0) != null) self.showEfforts();
    var surface = try self.panel.drawChoice(ctx, self.rows.standalone.?.row);
    surface.widget = self.standaloneWidget();
    return surface;
}

pub fn hasRead(self: *const Self) bool {
    return self.read.ready;
}

pub fn hasChoice(self: *const Self) bool {
    return self.editing.isRenaming() or self.panel.choosing() or self.model_choice.isActive();
}

pub fn cancelChoice(self: *Self) void {
    if (self.rows.standalone != null) {
        self.closeStandaloneChoice();
        return;
    }
    if (self.editing.isRenaming()) {
        _ = self.rename_editor.blur();
        self.editing = .none;
    } else if (self.model_choice.isActive()) {
        self.model_choice.cancel();
    } else {
        self.panel.closeChoice();
        self.editing.listClosed();
    }
}

fn cancelEdit(self: *Self) void {
    if (self.editing.isRenaming()) _ = self.rename_editor.blur();
    self.editing = .none;
    self.panel.closeChoice();
    self.model_choice.cancel();
    self.pasting = false;
}

pub fn capture(self: *Self, outcome: enum { failed, retained, shown }) void {
    self.read.capture_failed = outcome == .failed;
    if (outcome == .shown and !self.hasChoice() and self.rows.saving == null) self.readSession();
}

pub fn refresh(self: *Self) void {
    self.closeStandaloneChoice();
    self.readSession();
}

fn readSession(self: *Self) void {
    self.cancelEdit();
    self.read.refresh(self.backend.context, self.backend.read);
}

fn title(self: *const Self) []const u8 {
    return if (self.read.ready and self.read.session.label.len > 0) self.read.session.label.slice() else "Chat";
}

fn draftChoice(self: *const Self) ?DraftChoice {
    return self.props.draft;
}

pub fn modelTarget(self: *const Self) ?@import("model_picker.zig").Target {
    if (self.draftChoice()) |choice| return .init(choice.connection, choice.model);
    if (!self.read.ready) return null;
    return .init(self.read.session.provider, self.read.session.model.slice());
}

fn shownEffort(self: *const Self) ?catalog.ReasoningEffort {
    if (self.draftChoice()) |choice| return choice.effort;
    const session = &self.read.session;
    if (self.rows.standalone != null or session.effort_override or model_effort.Selection.of(session.model.slice(), session.effort) == .session_fixed) return session.effort;
    return null;
}

fn bind(self: *Self) void {
    const model_was_active = self.model_choice.isActive();
    if (!self.model_choice.validate() and model_was_active and self.rows.standalone != null) self.closeStandaloneChoice();
    const draft = self.draftChoice();
    self.fields = .{
        .{ .label = "Effort", .value = if (draft == null and !self.read.ready) "unavailable" else setting_words.effort(self.shownEffort()), .tail = info_rows.tail(self.rows, 0) },
        .{ .label = "Permissions", .value = if (!self.read.ready) "unavailable" else setting_words.permission(self.read.session.permission), .tail = info_rows.tail(self.rows, 1) },
        .{ .label = "Allowed tools", .value = "", .tail = info_rows.tail(self.rows, 2) },
        .{ .label = "Folder", .value = if (self.read.ready) self.read.session.workspace.slice() else "unavailable", .selectable = false },
        .{ .label = "Model", .value = if (draft) |choice| choice.model else if (self.read.ready) self.read.session.model.slice() else "unavailable", .tail = info_rows.tail(self.rows, model_row) },
        .{ .label = "Connection", .value = if (self.props.draft) |*choice| connection_display.title(&choice.connection) else "", .tail = info_rows.tail(self.rows, account_row), .visible = draft != null },
        .{ .label = "Context", .value = "", .selectable = false, .visible = self.read.ready and self.contextReading() != null },
    };
    self.actions = .{ "Rename", "Archive", if (self.props.copied) @import("session_chrome.zig").sent_to_clipboard else "Copy last answer " };
    const caps = self.props.caps;
    const look: Panel.Style = .{
        .ground = widget_style.of(caps, .{}),
        .selection = widget_style.of(caps, .{ .background = .selection }),
        .hover = widget_style.of(caps, .{ .background = .hover }),
        .title = widget_style.of(caps, .{ .colour = .strong, .bold = true }),
        .quiet = widget_style.of(caps, .{ .colour = .quiet }),
    };
    self.model_choice.present(.{
        .unicode = caps.unicode,
        .show_more = self.rows.standalone == null,
        .userdata = self,
        .on_pick = pickModel,
        .ground = look.ground,
        .selection = look.selection,
        .hover_style = look.hover,
        .quiet = look.quiet,
    });
    var next = self.panel.props;
    next.title = self.title();
    next.userdata = self;
    next.on_activate = activate;
    next.on_pick = pick;
    next.fields = &self.fields;
    next.actions = &self.actions;
    next.unicode = caps.unicode;
    next.style = look;
    next.title_widget = .{ .userdata = self, .drawFn = drawTitle };
    next.custom_choice = if (self.model_choice.isActive()) self.model_choice.field(model_row) else null;
    self.panel.present(next);
}

fn activate(raw: *anyopaque, ctx: *vxfw.EventContext, row: usize) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (self.rows.saving != null) return;
    const draft = self.draftChoice();
    if (draft == null) {
        if (row == account_row) return;
        self.readSession();
        if (self.read.read_failed) {
            self.note(row, " · couldn't read chat");
            ctx.redraw = true;
            return;
        }
    }
    _ = info_rows.step(&self.rows, .{ .cleared = row });
    switch (row) {
        0 => self.showEfforts(),
        1 => self.panel.openChoice(&setting_words.permission_labels, setting_words.permissionChoice(self.read.session.permission)),
        2 => {
            self.editing = .openTools(self.read.session.builtInTools());
            self.panel.openChecklist(&tool_labels, self.editing.ticks().?);
        },
        model_row => self.openModel(draft),
        account_row => if (draft) |choice| self.openConnections(choice),
        rename_row => {
            self.rename_editor = .initLocked(&self.rename_bytes, .line_refusals_release);
            _ = self.rename_editor.append(self.read.session.label.slice());
            self.editing = .renaming;
        },
        archive_row, copy_row => {
            if (row == archive_row) {
                if (try self.backend.archive(self.backend.context) == .refused) {
                    self.note(row, " · couldn't archive");
                    ctx.redraw = true;
                    return;
                }
            } else self.backend.copy_last_answer(self.backend.context, ctx) catch {
                self.note(row, " · couldn't copy");
                ctx.redraw = true;
                return;
            };
            _ = info_rows.step(&self.rows, .{ .started = row });
        },
        else => {},
    }
    ctx.redraw = true;
}

fn showEfforts(self: *Self) void {
    const draft = self.draftChoice();
    const model = if (draft) |choice| choice.model else self.read.session.model.slice();
    const provider = if (draft) |choice| choice.connection else self.read.session.provider;
    const saved = if (draft == null) model_effort.Selection.of(model, self.read.session.effort) else null;
    const models = self.backend.models(self.backend.context);
    if (self.effort_choices.replace(.of(self.shownEffort(), model, models.effortRead(provider, model), saved)) or !self.panel.choosing()) {
        self.panel.openChoice(self.effort_choices.slice(), self.effort_choices.current);
    }
}

fn openModel(self: *Self, draft: ?DraftChoice) void {
    self.backend.ask_models(self.backend.context, .list);
    const provider = if (draft) |choice| choice.connection else self.read.session.provider;
    const model = if (draft) |choice| choice.model else self.read.session.model.slice();
    self.model_choice.openSource(.{ .context = self.backend.context, .read = self.backend.models }, provider, model);
    if (!self.model_choice.isActive()) self.note(model_row, " · models unavailable");
}

fn openConnections(self: *Self, draft: DraftChoice) void {
    self.account_choices = .{};
    if (draft.served.contains(draft.connection)) self.account_choices.insert(draft.connection) catch unreachable;
    self.account_choices.unionWith(&draft.served) catch unreachable;
    for (self.account_choices.slice(), 0..) |*name, at| self.account_labels[at] = connection_display.title(name);
    self.panel.openChoice(self.account_labels[0..self.account_choices.len], if (self.account_choices.contains(draft.connection)) 0 else null);
}

fn pickModel(raw: *anyopaque, ctx: *vxfw.EventContext, model: []const u8) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    try self.save(ctx, model_row, .{ .model = model });
}

fn contextReading(self: *const Self) ?session_line.Context {
    return session_line.Context.of(self.read.session.context_estimate, self.read.session.compaction_trigger);
}

const tool_labels: [std.enums.values(tools.BuiltInTool).len][]const u8 = labels: {
    var names: [std.enums.values(tools.BuiltInTool).len][]const u8 = undefined;
    for (std.enums.values(tools.BuiltInTool), 0..) |tool, at| names[at] = tools.shown(tool);
    break :labels names;
};

fn pick(raw: *anyopaque, ctx: *vxfw.EventContext, row: usize, choice: usize) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    switch (row) {
        0 => switch (self.effort_choices.pick(choice)) {
            .retry => |drawn| {
                self.backend.ask_models(self.backend.context, .{ .retry = drawn });
                self.showEfforts();
            },
            .choose => |effort| try self.save(ctx, row, .{ .effort = effort }),
            .new_session => {
                self.note(row, " · start a new conversation to change effort");
                ctx.redraw = true;
            },
        },
        1 => try self.save(ctx, row, .{ .permission = setting_words.permissionAt(choice) }),
        account_row => self.saveDraft(ctx, row, .{ .connection = self.account_choices.slice()[choice] }),
        2 => {
            self.editing.toggle(choice);
            self.panel.openChecklist(&tool_labels, self.editing.ticks().?);
            self.panel.selectChoice(choice);
        },
        else => unreachable,
    }
}

fn save(self: *Self, ctx: *vxfw.EventContext, row: usize, edit: Edit) !void {
    _ = info_rows.step(&self.rows, .{ .cleared = row });
    if (self.draftChoice() != null) return switch (edit) {
        .model => |value| self.saveDraft(ctx, row, .{ .model = value }),
        .effort => |value| self.saveDraft(ctx, row, .{ .effort = value }),
        else => unreachable,
    };
    self.backend.configure(self.backend.context, edit) catch {
        self.note(row, " · couldn't save");
        ctx.redraw = true;
        return;
    };
    _ = info_rows.step(&self.rows, .{ .started = row });
    ctx.redraw = true;
}

fn saveDraft(self: *Self, ctx: *vxfw.EventContext, row: usize, edit: DraftEdit) void {
    self.note(row, null);
    const choose = self.backend.choose_draft orelse return;
    choose(self.backend.context, edit) catch {
        self.note(row, " · choice no longer available");
        ctx.redraw = true;
        return;
    };
    self.closeStandaloneChoice();
    ctx.redraw = true;
}

fn poll(self: *Self) void {
    if (self.rows.saving == null) return;
    const state = self.props.save;
    if (state == .idle or state == .pending) return;
    self.readSession();
    const key = if (state == .unconfirmed) self.props.configure_latest else null;
    if (info_rows.step(&self.rows, .{ .settled = .{ .state = state, .read_failed = self.read.read_failed, .key = key } }) == .cancel_edit) self.cancelEdit();
}

fn event(raw: *anyopaque, ctx: *vxfw.EventContext, input: vxfw.Event) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (self.model_choice.isActive() and !self.model_choice.validate()) {
        if (self.rows.standalone != null) self.closeStandaloneChoice();
        ctx.consumeAndRedraw();
        return;
    }
    if (input == .tick) {
        const was_pending = self.rows.saving != null;
        self.poll();
        if (was_pending) ctx.redraw = true;
        return;
    }
    if (!self.read.ready and self.rows.standalone == null) {
        ctx.consume_event = true;
        return;
    }
    if (input == .paste_start) self.pasting = true;
    defer if (input == .paste_end) {
        self.pasting = false;
    };
    if (input == .key_press and keypress.named(input.key_press) == .escape and (self.hasChoice() or self.rows.standalone != null) and !self.pasting) {
        if (self.rows.standalone != null) self.closeStandaloneChoice() else self.cancelChoice();
        ctx.consumeAndRedraw();
        return;
    }
    if (self.pasting and !self.editing.isRenaming() and !self.model_choice.isActive()) {
        ctx.consume_event = true;
        return;
    }
    if (self.editing.isRenaming()) {
        var refused = info_rows.note(self.rows, rename_row);
        const outcome = panel_editor.event(&self.rename_editor, input, self.pasting, &refused);
        self.note(rename_row, refused);
        switch (outcome) {
            .submit => {
                switch (chat_edit.submitName(self.rename_editor.text())) {
                    .refused => |words| self.note(rename_row, words),
                    .save => |text| {
                        try self.save(ctx, rename_row, .{ .label = text });
                        if (chat_edit.renameEnds(self.rows.saving != null, info_rows.note(self.rows, rename_row) != null)) self.editing = .none;
                    },
                }
            },
            else => {},
        }
        ctx.consumeAndRedraw();
        return;
    }
    if (self.panel.listCursor(tools_row) == null) self.editing.listClosed();
    if (self.editing.chosen()) |selected| {
        if (input == .key_press and input.key_press.matches(' ', .{})) {
            self.editing.toggle(self.panel.listCursor(tools_row).?);
            ctx.consumeAndRedraw();
            return;
        }
        if (input == .key_press and input.key_press.matches(vaxis.Key.enter, .{})) {
            self.cancelChoice();
            var edit: @import("configuration_admission.zig").ToolEdit = .{};
            edit.replaceBuiltIns(&self.read.session.tools, &self.read.session.loaded_tools, selected) catch |err| {
                self.note(tools_row, if (err == error.LoadedToolsNotAllowed) " · loaded tools aren't allowed" else " · too many tool names");
                ctx.consumeAndRedraw();
                return;
            };
            try self.save(ctx, tools_row, .{ .tools = edit });
            ctx.consumeAndRedraw();
            return;
        }
    }
    self.bind();
    if (!self.pasting and !self.model_choice.isActive() and input == .key_press) {
        if (keypress.named(input.key_press)) |name| if (@import("tui_keys.zig").focus.get(name)) |direction| {
            if (!info_rows.pending(self.rows))
                return self.panel.traverse(ctx, direction == .previous, @import("app_input.zig").tabNextValue);
        };
    }
    if (self.rows.standalone) |shown| {
        if (info_rows.pending(self.rows)) return;
        try self.panel.choiceEvent(ctx, input, shown.row);
    } else {
        if (!self.hasChoice() and input == .key_press) {
            if (focusMove(input.key_press)) |move| {
                const current: focus.Focus = @fromBackingInt(@intCast(self.panel.selectedIndex()));
                const next = focus.step(if (self.panel.props.stacked_actions) .stacked else .horizontal, false, current, move);
                self.panel.select(@backingInt(next));
                ctx.consumeAndRedraw();
                return;
            }
        }
        try self.panel.widget().handleEvent(ctx, input);
    }
}

fn focusMove(key: vaxis.Key) ?focus.Move {
    if (key.matches(vaxis.Key.up, .{})) return .up;
    if (key.matches(vaxis.Key.down, .{})) return .down;
    if (key.matches(vaxis.Key.left, .{})) return .left;
    if (key.matches(vaxis.Key.right, .{})) return .right;
    return null;
}

fn standaloneEvent(raw: *anyopaque, ctx: *vxfw.EventContext, input: vxfw.Event) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (input == .tick or self.standaloneOpen()) try event(raw, ctx, input);
}

fn safe(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var terminal: TerminalText = .{ .mode = .label };
    try terminal.feed(&out.writer, text);
    try terminal.finish(&out.writer);
    return out.written();
}

fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *Self = @ptrCast(@alignCast(raw));
    const size = ctx.max.size();
    if (size.width == 0 or size.height == 0) {
        self.retireFrame();
        return .empty(self.widget());
    }
    const children = try ctx.arena.alloc(vxfw.SubSurface, 2);
    children[0] = .{ .origin = .{ .row = 0, .col = 0 }, .surface = try drawBodyMode(self, ctx.withConstraints(.{}, .{ .width = size.width, .height = size.height - 1 }), true) };
    children[1] = .{ .origin = .{ .row = children[0].surface.size.height, .col = 0 }, .surface = try self.footerWidget().draw(ctx.withConstraints(.{}, .{ .width = size.width, .height = 1 })) };
    return .{ .widget = self.widget(), .size = .{ .width = size.width, .height = children[0].surface.size.height + 1 }, .buffer = &.{}, .children = children, .cursor = children[0].surface.cursor };
}

fn drawBody(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *Self = @ptrCast(@alignCast(raw));
    return drawBodyMode(self, ctx, false);
}

fn drawBodyMode(self: *Self, ctx: vxfw.DrawContext, show_title: bool) std.mem.Allocator.Error!vxfw.Surface {
    return drawBodyContents(self, ctx, show_title) catch |err| switch (err) {
        error.OutOfMemory, error.WriteFailed => error.OutOfMemory,
        error.NoSpaceLeft => unreachable,
    };
}

fn folderValue(self: *const Self, ctx: vxfw.DrawContext, room: u16) ![]const u8 {
    const path = shortPath(self.home, self.read.session.workspace.slice());
    const shortened = try std.fmt.allocPrint(ctx.arena, "{s}{s}", .{ path.prefix, path.rest });
    const text = try Panel.displayText(ctx.arena, try safe(ctx.arena, shortened), self.panel.props.unicode);
    return text_cut.fitPath(text, room, .of(self.panel.props.unicode), ctx.widthMethod()).text(ctx.arena);
}

fn drawBodyContents(self: *Self, ctx: vxfw.DrawContext, show_title: bool) !vxfw.Surface {
    self.retireFrame();
    self.bind();
    if (self.panel.listCursor(0) != null) self.showEfforts();
    const size = ctx.max.size();
    if (size.width == 0 or size.height == 0) return .empty(self.bodyWidget());
    if (!self.read.ready) {
        const caps = self.props.caps;
        const notice: Footer = .{
            .left = if (self.read.failed()) "Couldn't read chat" else glyphs.text(caps.unicode, "Loading…"),
            .right = "",
            .left_inset = 3,
            .style = widget_style.of(caps, .{ .colour = .quiet }),
        };
        var surface = try notice.widget().draw(ctx);
        surface.widget = self.bodyWidget();
        return surface;
    }
    const name = try safe(ctx.arena, self.title());
    var panel_props = self.panel.props;
    panel_props.title = if (show_title) name else "";
    panel_props.show_title = show_title or self.editing.isRenaming() or info_rows.tail(self.rows, rename_row) != null;
    var tool_text: std.Io.Writer.Allocating = .init(ctx.arena);
    if (self.read.ready) {
        var selected = self.read.session.tools.iterator();
        while (selected.next()) |tool_name| {
            if (tool_text.written().len > 0) try tool_text.writer.writeAll(", ");
            try tool_text.writer.writeAll(tools.shownName(tool_name));
        }
    }
    self.fields[2].value = if (!self.read.ready) "unavailable" else if (tool_text.written().len == 0) "no tools" else tool_text.written();
    const tail = try Panel.displayText(ctx.arena, self.fields[2].tail orelse "", self.panel.props.unicode);
    const tool_room = Panel.valueWidth(size.width) -| @as(u16, @intCast(@min(ctx.stringWidth(tail), std.math.maxInt(u16))));
    self.fields[2].value = (try view.fitted(ctx.arena, self.props.caps, self.fields[2].value, tool_room, .head)).bytes;
    if (self.read.ready) {
        self.fields[3].value = try self.folderValue(ctx, Panel.valueWidth(size.width));
        self.fields[model_row].value = try safe(ctx.arena, self.read.session.model.slice());
        if (self.contextReading()) |reading| {
            var context: std.Io.Writer.Allocating = .init(ctx.arena);
            try status.writeGrouped(&context.writer, reading.estimate);
            try context.writer.writeAll(" of ");
            try status.writeGrouped(&context.writer, reading.trigger);
            self.fields[context_row].value = context.written();
        }
    }
    const actions = try ctx.arena.alloc([]const u8, 3);
    var action_width: usize = 3 + 2 * 5;
    for (self.panel.props.actions, rename_row..) |label, row| {
        const message = if (row == rename_row) "" else info_rows.tail(self.rows, row) orelse "";
        actions[row - rename_row] = if (message.len > 0)
            try std.fmt.allocPrint(ctx.arena, "{s}: {s}", .{ if (row == copy_row) "Copy" else label, message[" · ".len..] })
        else
            label;
        action_width += try Panel.displayWidth(ctx, actions[row - rename_row], self.panel.props.unicode);
    }
    panel_props.actions = actions;
    panel_props.stacked_actions = action_width > size.width;
    panel_props.action_gap = 1;
    self.panel.present(panel_props);
    var surface = try self.panel.widget().draw(ctx.withConstraints(.{ .width = size.width }, ctx.max));
    surface.widget = self.bodyWidget();
    return surface;
}

fn drawFooter(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    return drawFooterContents(raw, ctx) catch |err| switch (err) {
        error.OutOfMemory, error.WriteFailed => error.OutOfMemory,
        error.NoSpaceLeft => unreachable,
    };
}

fn drawFooterContents(raw: *anyopaque, ctx: vxfw.DrawContext) !vxfw.Surface {
    const self: *Self = @ptrCast(@alignCast(raw));
    const caps = self.props.caps;
    const name = try safe(ctx.arena, self.title());
    const refresh_label = glyphs.text(caps.unicode, " Couldn't refresh · esc ");
    const show_refresh = self.read.ready and self.read.failed() and
        ctx.max.size().width >= ctx.stringWidth(refresh_label) + 2;
    const footer: Footer = .{
        .left = try Panel.displayText(ctx.arena, name, caps.unicode),
        .right = if (show_refresh) refresh_label else "esc ",
        .left_inset = card_box.label_inset,
        .style = widget_style.of(caps, .{ .colour = .quiet }),
    };
    var surface = try footer.widget().draw(ctx);
    surface.widget = self.footerWidget();
    return surface;
}

fn drawTitle(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *Self = @ptrCast(@alignCast(raw));
    const size = ctx.max.size();
    var surface = try vxfw.Surface.init(ctx.cell_arena, self.widget(), size);
    @memset(surface.buffer, .{ .style = self.panel.style().ground });
    if (size.width == 0 or size.height == 0) return surface;
    const failure = try Panel.displayText(ctx.arena, info_rows.tail(self.rows, rename_row) orelse "", self.panel.props.unicode);
    const tail_width: u16 = @intCast(@min(ctx.stringWidth(failure), size.width));
    const edit_width = size.width - tail_width;
    const original = if (self.editing.isRenaming()) self.rename_editor.text() else self.panel.props.title;
    const bytes = try Panel.displayText(ctx.arena, original, self.panel.props.unicode);
    const cursor = if (self.editing.isRenaming()) (try Panel.displayText(ctx.arena, original[0..self.rename_editor.cursor()], self.panel.props.unicode)).len else 0;
    const edit = cell_line.viewport(ctx, bytes, cursor, edit_width, .grapheme);
    const children = try ctx.arena.alloc(vxfw.SubSurface, 2);
    const text: vxfw.Text = .{ .text = edit.text, .style = self.panel.style().title, .softwrap = false, .width_basis = .parent };
    children[0] = .{ .origin = .{ .row = 0, .col = 0 }, .surface = try text.widget().draw(ctx.withConstraints(.{}, .{ .width = edit_width, .height = 1 })) };
    children[0].surface.widget = self.widget();
    const tail: vxfw.Text = .{ .text = failure, .style = self.panel.style().quiet, .softwrap = false, .width_basis = .parent };
    children[1] = .{ .origin = .{ .row = 0, .col = edit_width }, .surface = try tail.widget().draw(ctx.withConstraints(.{}, .{ .width = tail_width, .height = 1 })) };
    children[1].surface.widget = self.widget();
    surface.children = children;
    if (self.editing.isRenaming() and edit_width > 0) surface.cursor = .{ .row = 0, .col = edit.caret };
    return surface;
}

const Fixture = struct {
    unicode: bool = true,
    background: ?view.Rgb = null,
    read_calls: usize = 0,
    save_calls: usize = 0,
    session: status.Session = undefined,
    state_value: SaveState = .idle,
    fail_read: bool = false,
    fail_submit: bool = false,
    edit: ?Edit = null,
    text: [status.max_model_bytes]u8 = undefined,
    archives: usize = 0,
    model_asks: usize = 0,
    copies: usize = 0,
    copy_notice: @import("session_chrome.zig").Notice(64) = .{},
    menu: ?*const @import("model_picker.zig").Menu = null,
    selected: @import("model_picker.zig").Selection = .{},

    fn init(self: *Fixture) void {
        status.sample(&self.session);
        self.session.label.set("Fix retry deadline") catch unreachable;
        self.session.effort_override = true;
        self.session.tools = @import("command_input.zig").ToolsField.of(&.{ "bash", "skill", "web_search" }) catch unreachable;
        self.session.model.set("gpt-6.1-sol") catch unreachable;
        self.session.compaction_trigger = 244_800;
        self.session.context_estimate = 18;
    }
    fn highOnly(self: *Fixture) !void {
        const id = "fixture-high";
        self.session.provider = provider_route.nameOf(.codex);
        try self.session.model.set(id);
        self.menu = comptime &.{ .entries = &.{.{ .id = id, .offers = &.{.{
            .provider = provider_route.nameOf(.codex),
            .efforts = .init(.{ .high = true }),
        }} }} };
    }
    fn backend(self: *Fixture) Backend {
        return .{ .context = self, .read = read, .configure = configure, .archive = archive, .copy_last_answer = copy, .models = models, .ask_models = askModels };
    }
    fn read(raw: *anyopaque, out: *status.Session) !void {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        self.read_calls += 1;
        if (self.fail_read) return error.AccessDenied;
        out.* = self.session;
    }
    fn configure(raw: *anyopaque, edit: Edit) !void {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        self.save_calls += 1;
        if (self.fail_submit) return error.AccessDenied;
        self.edit = try edit.copiedInto(&self.text);
        self.state_value = .pending;
    }
    fn archive(raw: *anyopaque) !view.IntentAdmission {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        if (self.fail_submit) return .refused;
        self.archives += 1;
        self.state_value = .pending;
        return .admitted;
    }
    fn copy(raw: *anyopaque, _: *vxfw.EventContext) !void {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        if (self.fail_submit) return error.AccessDenied;
        self.copies += 1;
        self.state_value = .pending;
    }
    fn models(raw: *anyopaque) ModelChoice.Snapshot {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        return .{ .menu = self.menu, .selected = &self.selected };
    }
    fn askModels(raw: *anyopaque, request: view.ModelRequest) void {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        switch (request) {
            .list => self.model_asks += 1,
            .retry => |drawn| self.selected.retry(drawn),
        }
    }
    fn props(self: *const Fixture) Props {
        return .{ .caps = .{ .unicode = self.unicode, .background = self.background }, .copied = self.copy_notice.showsPanelCopy(0), .save = self.state_value };
    }
};

fn tick(page: *Self, fixture: *const Fixture, ctx: *vxfw.EventContext) !void {
    page.present(fixture.props());
    try page.widget().handleEvent(ctx, .tick);
}

fn press(page: *Self, ctx: *vxfw.EventContext, codepoint: u21) !void {
    ctx.consume_event = false;
    try page.widget().handleEvent(ctx, .{ .key_press = .{ .codepoint = codepoint } });
}

fn typeText(page: *Self, ctx: *vxfw.EventContext, text: []const u8) !void {
    try page.widget().handleEvent(ctx, .{ .key_press = .{ .codepoint = 'a', .text = text } });
}

fn dump(page: *Self, arena: std.mem.Allocator, width: u16, height: u16) ![]const u8 {
    return dumpWidget(page.widget(), arena, width, height);
}

fn dumpWidget(widget_: vxfw.Widget, arena: std.mem.Allocator, width: u16, height: u16) ![]const u8 {
    const surface = try widget_.draw(.{ .arena = arena, .cell_arena = arena, .min = .{}, .max = .{ .width = width, .height = height }, .cell_size = .{} });
    var screen = try vaxis.Screen.init(arena, .{ .cols = width, .rows = height, .x_pixel = 0, .y_pixel = 0 });
    try surface.render(.{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = width, .height = height, .screen = &screen }, widget_);
    var out: std.Io.Writer.Allocating = .init(arena);
    for (0..surface.size.height) |row| {
        var line: std.Io.Writer.Allocating = .init(arena);
        var col: u16 = 0;
        while (col < width) {
            const cell = screen.readCell(col, @intCast(row)).?;
            try line.writer.writeAll(cell.char.grapheme);
            col += @max(1, cell.char.width);
        }
        try out.writer.writeAll(std.mem.trimEnd(u8, line.written(), " "));
        try out.writer.writeByte('\n');
    }
    return out.written();
}

test "Chat info draws standalone ground and facts at 99 and 46 columns" {
    var fixture: Fixture = .{};
    fixture.init();
    var page: Self = .{ .backend = fixture.backend(), .props = fixture.props(), .home = "/home/d" };
    page.refresh();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]u16{ 99, 46 }) |width| {
        const text = try dump(&page, arena.allocator(), width, 12);
        try std.testing.expect(std.mem.indexOf(u8, text, " Fix retry deadline\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "   Effort          high\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "   Permissions     run without asking\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "   Allowed tools   bash, skill, web search\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "   Folder          ~/code/rui\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "   Context         18 of 244,800\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "   Rename     Archive     Copy last answer\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "Fix retry deadline") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "k7m2qx") == null);
        std.debug.print("\nCHAT INFO {d}x12\n{s}END CHAT INFO\n", .{ width, text });
        const drawn = try page.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 12 }, .cell_size = .{} });
        const panel = drawn.children[0].surface;
        try std.testing.expect(panel.readCell(1, 0).style.bold);
        try std.testing.expectEqual(page.panel.style().selection.bg, panel.readCell(0, 1).style.bg);
        try std.testing.expectEqual(page.panel.style().ground.bg, panel.readCell(0, 9).style.bg);
    }
    for (0..10) |width| for (0..8) |height| {
        _ = try page.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = @intCast(width), .height = @intCast(height) }, .cell_size = .{} });
    };
}

test "Chat info explains session-fixed effort without sending a configuration change" {
    var fixture: Fixture = .{};
    fixture.init();
    try fixture.session.model.set("gpt-6.3-astra");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    for ([_]catalog.ReasoningEffort{ .high, .persistent }) |initial| {
        fixture.session.effort = initial;
        fixture.session.effort_override = false;
        var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
        page.refresh();
        page.panel.cursor.selected = effort_row;
        try press(&page, &ctx, vaxis.Key.enter);
        const labels = page.panel.cursor.choice.?.list.labels;
        try std.testing.expectEqualStrings(if (initial == .high) "persistent · new conversation" else "persistent · fixed for this conversation", labels[labels.len - 1]);
        page.panel.cursor.point(labels.len - 1);
        try press(&page, &ctx, vaxis.Key.enter);
        try std.testing.expectEqual(@as(usize, 0), fixture.save_calls);
        try std.testing.expect(!page.saving());
    }
}

test "Chat info effort permissions and tools choices pick and cancel typed edits" {
    var fixture: Fixture = .{};
    fixture.init();
    var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
    page.refresh();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    for ([_]usize{ 0, 1, 2, 4 }) |row| {
        page.panel.cursor.selected = row;
        try press(&page, &ctx, vaxis.Key.enter);
        try std.testing.expect(page.hasChoice());
        try press(&page, &ctx, vaxis.Key.escape);
        try std.testing.expect(ctx.consume_event);
        try std.testing.expect(!page.hasChoice());
        try std.testing.expectEqual(@as(?Edit, null), fixture.edit);
    }
    page.panel.cursor.selected = 0;
    try press(&page, &ctx, vaxis.Key.enter);
    for (std.enums.values(catalog.ReasoningEffort)) |effort| {
        var offered = false;
        for (page.panel.cursor.choice.?.list.labels) |label| if (std.mem.eql(u8, label, @tagName(effort))) {
            offered = true;
        };
        try std.testing.expectEqual(capability.admitsReasoningEffort(capability.default_facts, null, page.read.session.model.slice(), effort), offered);
    }
    page.panel.cursor.point(0);
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expectEqual(@as(?catalog.ReasoningEffort, null), fixture.edit.?.effort);
    try std.testing.expectEqual(catalog.ReasoningEffort.high, page.read.session.effort.?);
    fixture.session.effort_override = false;
    fixture.state_value = .saved;
    try tick(&page, &fixture, &ctx);
    page.panel.cursor.selected = 1;
    try press(&page, &ctx, vaxis.Key.enter);
    try press(&page, &ctx, vaxis.Key.down);
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expectEqual(.ask, fixture.edit.?.permission);
    fixture.session.permission = .ask;
    fixture.state_value = .saved;
    try tick(&page, &fixture, &ctx);
    page.panel.cursor.selected = 2;
    try press(&page, &ctx, vaxis.Key.enter);
    for (page.panel.cursor.choice.?.list.labels) |label| try std.testing.expect(std.mem.indexOf(u8, label, "web_search") == null);
    var offers_web_search = false;
    for (page.panel.cursor.choice.?.list.labels) |label| offers_web_search = offers_web_search or std.mem.indexOf(u8, label, "web search") != null;
    try std.testing.expect(offers_web_search);
    try press(&page, &ctx, ' ');
    try std.testing.expect(!page.editing.chosen().?.contains(.bash));
    try std.testing.expect(page.read.session.tools.contains("bash"));
    try press(&page, &ctx, vaxis.Key.escape);
    try std.testing.expect(page.read.session.tools.contains("bash"));
    try press(&page, &ctx, vaxis.Key.enter);
    try press(&page, &ctx, ' ');
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expect(!fixture.edit.?.tools.allowed.contains("bash"));
    try std.testing.expect(fixture.edit.?.tools.allowed.contains("skill"));
    try std.testing.expect(fixture.edit.?.tools.allowed.contains("web_search"));
}

fn labelRow(surface: vxfw.Surface, label: []const u8) ?u16 {
    for (0..surface.size.height) |row| {
        for (label, 0..) |byte, at| {
            const grapheme = surface.readCell(@intCast(7 + at), @intCast(row)).char.grapheme;
            if (grapheme.len != 1 or grapheme[0] != byte) break;
        } else return @intCast(row);
    }
    return null;
}

fn expectMarkOnly(surface: vxfw.Surface, row: u16, current: bool) !void {
    for (0..surface.size.width) |col| {
        const grapheme = surface.readCell(@intCast(col), row).char.grapheme;
        try std.testing.expectEqual(current and col == 5, std.mem.eql(u8, grapheme, "✓"));
    }
    try std.testing.expectEqualStrings(if (current) "✓" else " ", surface.readCell(5, row).char.grapheme);
}

test "Chat info Allowed tools marks checked tools in the column Effort uses and a pick moves only its row" {
    var fixture: Fixture = .{};
    fixture.init();
    fixture.session.tools = try .of(&.{ "bash", "skill", "web_search" });
    fixture.session.effort_override = false;
    var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
    page.refresh();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    const draw_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 140, .height = 60 }, .cell_size = .{} };
    page.panel.cursor.selected = 0;
    try press(&page, &ctx, vaxis.Key.enter);
    const effort = try page.widget().draw(draw_ctx);
    const effort_mark_row = labelRow(effort.children[0].surface, page.panel.cursor.choice.?.list.labels[0]) orelse return error.TestUnexpectedResult;
    try expectMarkOnly(effort.children[0].surface, effort_mark_row, true);
    try press(&page, &ctx, vaxis.Key.escape);
    page.panel.cursor.selected = 2;
    try press(&page, &ctx, vaxis.Key.enter);
    const drawn = try page.widget().draw(draw_ctx);
    for (std.enums.values(tools.BuiltInTool)) |tool| {
        const row = labelRow(drawn.children[0].surface, tools.shown(tool)) orelse return error.TestUnexpectedResult;
        const on = switch (tool) {
            .bash, .skill, .web_search => true,
            else => false,
        };
        try expectMarkOnly(drawn.children[0].surface, row, on);
    }
    const find_row = labelRow(drawn.children[0].surface, tools.shown(.find_tools)) orelse return error.TestUnexpectedResult;
    try @import("testing/app_events.zig").mouse(&ctx, drawn, .{ .col = 7, .row = @intCast(find_row), .button = .left, .type = .press, .mods = .{} });
    try std.testing.expect(page.editing.chosen().?.contains(.find_tools));
    const choice = page.panel.cursor.choice.?;
    try std.testing.expectEqualStrings(tools.shown(.find_tools), choice.list.labels[choice.selected]);
    const picked = try page.widget().draw(draw_ctx);
    for (std.enums.values(tools.BuiltInTool)) |tool| {
        const row = labelRow(picked.children[0].surface, tools.shown(tool)) orelse return error.TestUnexpectedResult;
        const on = switch (tool) {
            .bash, .skill, .web_search, .find_tools => true,
            else => false,
        };
        try expectMarkOnly(picked.children[0].surface, row, on);
    }
}

test "Chat info read-only rows are skipped by arrows and never activated" {
    var fixture: Fixture = .{};
    fixture.init();
    var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
    page.refresh();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    const forward = [_]usize{ 1, 2, 4, 7, 7 };
    for (forward) |wanted| {
        try press(&page, &ctx, vaxis.Key.down);
        try std.testing.expectEqual(wanted, page.panel.cursor.selected);
    }
    const backward = [_]usize{ 4, 2, 1, 0, 0 };
    for (backward) |wanted| {
        try press(&page, &ctx, vaxis.Key.up);
        try std.testing.expectEqual(wanted, page.panel.cursor.selected);
    }
    for ([_]usize{ 3, 5 }) |row| {
        page.panel.cursor.selected = row;
        try press(&page, &ctx, vaxis.Key.enter);
        try std.testing.expect(!page.hasChoice());
        try std.testing.expectEqual(@as(?Edit, null), fixture.edit);
    }
    try press(&page, &ctx, vaxis.Key.escape);
    try std.testing.expect(!ctx.consume_event);
}

test "Chat info rename edits title saves label and Escape cancels only edit" {
    var fixture: Fixture = .{};
    fixture.init();
    var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
    page.refresh();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    page.panel.cursor.selected = 7;
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expect(page.editing.isRenaming());
    try typeText(&page, &ctx, " revised");
    try std.testing.expect(std.mem.indexOf(u8, try dump(&page, arena.allocator(), 46, 12), " Fix retry deadline revised\n") != null);
    try press(&page, &ctx, vaxis.Key.escape);
    try std.testing.expect(ctx.consume_event);
    try std.testing.expect(!page.editing.isRenaming());
    try std.testing.expectEqual(@as(?Edit, null), fixture.edit);
    try std.testing.expectEqualStrings("Fix retry deadline", page.title());
    try press(&page, &ctx, vaxis.Key.enter);
    try typeText(&page, &ctx, " revised");
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expectEqualStrings("Fix retry deadline revised", fixture.edit.?.label);
    try std.testing.expect(!page.editing.isRenaming());
    try std.testing.expectEqualStrings("Fix retry deadline", page.title());
    try fixture.session.label.set(fixture.edit.?.label);
    fixture.state_value = .saved;
    try tick(&page, &fixture, &ctx);
    try std.testing.expectEqualStrings("Fix retry deadline revised", page.title());
}

test "Chat info failures remain on their row and recover from backend answers" {
    var fixture: Fixture = .{};
    fixture.init();
    var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
    page.refresh();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    for ([_]usize{ 0, 1, 2, 7, 8, 9 }) |row| {
        page.panel.cursor.selected = row;
        fixture.fail_submit = true;
        try press(&page, &ctx, vaxis.Key.enter);
        if (row < archive_row) try press(&page, &ctx, vaxis.Key.enter);
        try std.testing.expect(page.rows.notes[row] != null);
        try std.testing.expectEqual(@as(?usize, null), page.rows.saving);
        for ([_]u16{ 99, 46 }) |width| {
            const text = try dump(&page, arena.allocator(), width, 12);
            try std.testing.expect(std.mem.indexOf(u8, text, if (row == archive_row) "couldn't archive" else if (row == copy_row) "couldn't copy" else "couldn't save") != null);
        }
        page.cancelChoice();
        fixture.fail_submit = false;
    }
    page.panel.cursor.selected = 1;
    try press(&page, &ctx, vaxis.Key.enter);
    try press(&page, &ctx, vaxis.Key.enter);
    fixture.state_value = .failed;
    try tick(&page, &fixture, &ctx);
    try std.testing.expectEqualStrings(" · couldn't save", page.rows.notes[1].?);
    try tick(&page, &fixture, &ctx);
    try std.testing.expectEqualStrings(" · couldn't save", page.rows.notes[1].?);
    try press(&page, &ctx, vaxis.Key.enter);
    try press(&page, &ctx, vaxis.Key.enter);
    fixture.state_value = .saved;
    try tick(&page, &fixture, &ctx);
    try std.testing.expectEqual(@as(?[]const u8, null), page.rows.notes[1]);
    page.panel.cursor.selected = 8;
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expectEqual(@as(usize, 1), fixture.archives);
    fixture.state_value = .saved;
    try tick(&page, &fixture, &ctx);
    page.panel.cursor.selected = 9;
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expectEqual(@as(usize, 1), fixture.copies);
    fixture.fail_read = true;
    fixture.state_value = .saved;
    try tick(&page, &fixture, &ctx);
    try std.testing.expectEqualStrings(" · couldn't read chat", page.rows.notes[9].?);
    fixture.fail_read = false;
    page.panel.cursor.selected = 1;
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expect(!page.read.read_failed);
    try std.testing.expect(page.hasChoice());
}

test "Chat info completion reports every backend outcome and read failure on edited row" {
    for ([_]SaveState{ .saved, .failed }) |state_value| {
        for ([_]bool{ false, true }) |fail_read| {
            var fixture: Fixture = .{};
            fixture.init();
            var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
            page.refresh();
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
            page.panel.cursor.selected = 1;
            try press(&page, &ctx, vaxis.Key.enter);
            try press(&page, &ctx, vaxis.Key.enter);
            try std.testing.expectEqual(@as(?usize, 1), page.rows.saving);
            page.panel.cursor.selected = 8;
            try press(&page, &ctx, vaxis.Key.enter);
            try std.testing.expectEqual(@as(usize, 0), fixture.archives);
            try std.testing.expectEqual(@as(?usize, 1), page.rows.saving);
            fixture.fail_read = fail_read;
            fixture.state_value = state_value;
            try tick(&page, &fixture, &ctx);
            try std.testing.expectEqual(@as(?usize, null), page.rows.saving);
            try std.testing.expectEqual(fail_read, page.read.read_failed);
            const failure: ?[]const u8 = if (state_value == .failed) " · couldn't save" else if (fail_read) " · couldn't read chat" else null;
            if (failure) |message| {
                try std.testing.expectEqualStrings(message, page.rows.notes[1].?);
                const text = try dump(&page, arena.allocator(), 46, 12);
                try std.testing.expect(std.mem.indexOf(u8, text, message) != null);
            } else try std.testing.expectEqual(@as(?[]const u8, null), page.rows.notes[1]);
        }
    }
}

test "Chat info rename rejects oversized multiline input and preserves cancelled name" {
    var fixture: Fixture = .{};
    fixture.init();
    var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
    page.refresh();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    page.panel.cursor.selected = 7;
    try press(&page, &ctx, vaxis.Key.enter);
    try typeText(&page, &ctx, &(@as([status.max_label_bytes + 1]u8, @splat('a'))));
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expect(page.rows.notes[rename_row] != null);
    try std.testing.expectEqual(@as(?Edit, null), fixture.edit);
    page.cancelChoice();
    try press(&page, &ctx, vaxis.Key.enter);
    try page.widget().handleEvent(&ctx, .paste_start);
    try typeText(&page, &ctx, "\nsecond line");
    try page.widget().handleEvent(&ctx, .paste_end);
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expect(page.rows.notes[rename_row] != null);
    try std.testing.expectEqual(@as(?Edit, null), fixture.edit);
    page.cancelChoice();
    try std.testing.expectEqualStrings("Fix retry deadline", page.title());
}

test "Chat info model choice is a full-width field and saves a typed model" {
    var fixture: Fixture = .{};
    fixture.init();
    var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
    page.refresh();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    page.panel.cursor.selected = 4;
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expect(page.model_choice.state.active);
    for ([_]u16{ 99, 46 }) |width| {
        const surface = try page.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 20 }, .cell_size = .{} });
        const parts = surface.children[0].surface.children;
        const child = parts[parts.len - 1];
        try std.testing.expectEqual(@as(i17, 0), child.origin.col);
        try std.testing.expectEqual(width, child.surface.size.width);
        try std.testing.expectEqual(@as(u16, 19), surface.cursor.?.col);
        try std.testing.expectEqual(@as(u16, 5), surface.cursor.?.row);
        try std.testing.expectEqualStrings("C", surface.children[0].surface.readCell(3, 6 + page.panel.custom_height).char.grapheme);
        try std.testing.expect(std.mem.indexOf(u8, try dump(&page, arena.allocator(), width, 20), "Filter:") == null);
    }
    try typeText(&page, &ctx, "5.5");
    for ([_]u16{ 99, 46 }) |width| {
        const surface = try page.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 20 }, .cell_size = .{} });
        var screen = try vaxis.Screen.init(arena.allocator(), .{ .cols = width, .rows = 20, .x_pixel = 0, .y_pixel = 0 });
        try surface.render(.{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = width, .height = 20, .screen = &screen }, page.widget());
        try std.testing.expect(screen.cursor_vis);
        try std.testing.expectEqual(@as(u16, 22), screen.cursor.col);
        try std.testing.expectEqual(@as(u16, 5), screen.cursor.row);
        try std.testing.expectEqualStrings("5", screen.readCell(19, 5).?.char.grapheme);
        try std.testing.expectEqualStrings("C", screen.readCell(3, 6 + page.panel.custom_height).?.char.grapheme);
    }
    const id = page.model_choice.menu.entries[page.model_choice.state.focus.selected().?].id;
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expectEqualStrings(id, fixture.edit.?.model);
    try std.testing.expect(!page.hasChoice());
    fixture.state_value = .failed;
    try tick(&page, &fixture, &ctx);
    try std.testing.expectEqualStrings(" · couldn't save", page.rows.notes[4].?);
}

test "Chat info pasted keys never approve a field choice" {
    var fixture: Fixture = .{};
    fixture.init();
    var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
    page.refresh();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    for ([_]usize{ 0, 1, 2, 4 }) |row| {
        page.panel.cursor.selected = row;
        try press(&page, &ctx, vaxis.Key.enter);
        try page.widget().handleEvent(&ctx, .paste_start);
        try press(&page, &ctx, ' ');
        try press(&page, &ctx, vaxis.Key.enter);
        try page.widget().handleEvent(&ctx, .paste_end);
        try std.testing.expectEqual(@as(?Edit, null), fixture.edit);
        try std.testing.expect(page.hasChoice());
        if (row == 2) try std.testing.expect(page.editing.chosen().?.eql(page.read.session.builtInTools()));
        page.cancelChoice();
    }
}

test "Chat info rename failure words remain visible beside long editable names" {
    for (0..3) |failure| {
        var fixture: Fixture = .{};
        fixture.init();
        try fixture.session.label.set(&(@as([70]u8, @splat('n'))));
        var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
        page.refresh();
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        page.panel.cursor.selected = 7;
        try press(&page, &ctx, vaxis.Key.enter);
        switch (failure) {
            0 => fixture.fail_submit = true,
            1 => try typeText(&page, &ctx, &(@as([status.max_label_bytes + 1]u8, @splat('x')))),
            2 => {
                try page.widget().handleEvent(&ctx, .paste_start);
                try typeText(&page, &ctx, "\nsecond");
                try page.widget().handleEvent(&ctx, .paste_end);
            },
            else => unreachable,
        }
        try press(&page, &ctx, vaxis.Key.enter);
        try std.testing.expect(page.editing.isRenaming());
        const words = switch (failure) {
            0 => "couldn't save",
            1 => "text couldn't be entered",
            2 => "name must be one line",
            else => unreachable,
        };
        for ([_]u16{ 99, 46 }) |width| {
            const text = try dump(&page, arena.allocator(), width, 12);
            try std.testing.expect(std.mem.indexOf(u8, text, words) != null);
        }
        try press(&page, &ctx, vaxis.Key.escape);
        try std.testing.expect(!page.editing.isRenaming());
        fixture.fail_submit = false;
        try press(&page, &ctx, vaxis.Key.enter);
        try press(&page, &ctx, vaxis.Key.enter);
        try std.testing.expectEqualStrings(fixture.session.label.slice(), fixture.edit.?.label);
    }
}

test "Chat info action failures persist after navigation and fit narrow rows together" {
    var fixture: Fixture = .{};
    fixture.init();
    var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
    page.refresh();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    for ([_]usize{ archive_row, copy_row }) |row| {
        page.panel.cursor.selected = row;
        try press(&page, &ctx, vaxis.Key.enter);
        for (0..9) |_| try press(&page, &ctx, vaxis.Key.up);
        try std.testing.expectEqual(@as(usize, 0), page.panel.cursor.selected);
        fixture.state_value = .failed;
        try tick(&page, &fixture, &ctx);
        for ([_]u16{ 99, 46 }) |width| {
            const text = try dump(&page, arena.allocator(), width, 14);
            try std.testing.expect(std.mem.indexOf(u8, text, if (row == archive_row) "Archive: couldn't archive" else "Copy: couldn't copy") != null);
        }
    }
    const text = try dump(&page, arena.allocator(), 46, 14);
    try std.testing.expect(std.mem.indexOf(u8, text, "Archive: couldn't archive") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Copy: couldn't copy") != null);
}

test "Chat info static title keeps late and cancelled rename failures visible for long Unicode names" {
    for ([_][]const u8{ &(@as([70]u8, @splat('n'))), "界界界界界界界界界界界界界界界界界界界界界界" }) |name| for (0..3) |outcome| {
        var fixture: Fixture = .{};
        fixture.init();
        try fixture.session.label.set(name);
        var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
        page.refresh();
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        page.panel.cursor.selected = 7;
        try press(&page, &ctx, vaxis.Key.enter);
        fixture.fail_submit = outcome == 2;
        try press(&page, &ctx, vaxis.Key.enter);
        if (outcome == 2) {
            try press(&page, &ctx, vaxis.Key.escape);
        } else {
            try std.testing.expect(!page.editing.isRenaming());
            for ([_]u16{ 99, 46 }) |width| try std.testing.expect(std.mem.indexOf(u8, try dump(&page, arena.allocator(), width, 12), "saving") != null);
            fixture.fail_read = outcome == 1;
            fixture.state_value = if (outcome == 1) .saved else .failed;
            try tick(&page, &fixture, &ctx);
        }
        try std.testing.expect(!page.editing.isRenaming());
        for ([_]u16{ 99, 46 }) |width| {
            const text = try dump(&page, arena.allocator(), width, 12);
            try std.testing.expect(std.mem.indexOf(u8, text, if (outcome == 1) "couldn't read chat" else "couldn't save") != null);
        }
    };
}

test "Chat info shared ASCII capability reaches tools model rename failures and footer" {
    var fixture: Fixture = .{ .unicode = false };
    fixture.init();
    var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
    page.refresh();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    for ([_]u16{ 46, 99 }) |width| {
        for (0..5) |state| {
            page.cancelChoice();
            page.rows.notes[1] = " · couldn't save";
            page.rows.notes[rename_row] = " · name couldn't be entered";
            if (state > 0) {
                page.panel.cursor.selected = switch (state) {
                    1 => 0,
                    2 => 2,
                    else => 4,
                };
                try press(&page, &ctx, vaxis.Key.enter);
                if (state == 4) page.model_choice.state.no_match = true;
            }
            const text = try dump(&page, arena.allocator(), width, 20);
            for (text) |byte| try std.testing.expect(byte < 0x80);
            try std.testing.expect(!page.panel.props.unicode and !page.model_choice.props.unicode);
            try std.testing.expect(std.mem.indexOf(u8, text, "Fix retry deadline") != null);
            if (state == 2) try std.testing.expect(std.mem.indexOf(u8, text, "+ bash") != null);
            if (state >= 3) {
                try std.testing.expect(std.mem.indexOf(u8, text, "Filter:") == null);
                if (state == 4) try std.testing.expect(std.mem.indexOf(u8, text, "- no matches") != null);
            }
        }
    }
}

test "Chat info footer draws only quiet labels, leaving the edge cells around them as ground, in both themes and widths" {
    var fixture: Fixture = .{};
    fixture.init();
    var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
    page.refresh();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]?view.Rgb{ null, .{ 255, 255, 255 } }) |background| for ([_]u16{ 140, 46 }) |width| {
        fixture.background = background;
        page.present(fixture.props());
        const surface = try page.footerWidget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 1 }, .cell_size = .{} });
        const plain = widget_style.of(fixture.props().caps, .{ .colour = .quiet });
        for (surface.buffer, 0..) |cell, col| {
            try std.testing.expectEqual(plain, cell.style);
            const expected = if (col >= 2 and col < 2 + page.title().len) page.title()[col - 2] else if (col >= width - 4 and col < width - 1) "esc"[col - (width - 4)] else ' ';
            try std.testing.expectEqual(expected, cell.char.grapheme[0]);
        }
    };
}

test "Chat info hosted idle has no title row but rename and errors retain one" {
    var fixture: Fixture = .{};
    fixture.init();
    var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
    page.refresh();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]u16{ 140, 46 }) |width| {
        const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 40 }, .cell_size = .{} };
        const idle = try page.bodyWidget().draw(ctx);
        const idle_height = idle.size.height;
        try std.testing.expectEqual(@as(u16, 0), page.panel.body.top);
        try std.testing.expectEqual(@as(?u16, 0), page.panel.fieldRow(0));
        try std.testing.expectEqualStrings("E", idle.readCell(3, 0).char.grapheme);
        const standalone = try page.widget().draw(ctx);
        try std.testing.expectEqual(idle_height + 2, standalone.size.height);
        try std.testing.expectEqual(@as(u16, 1), page.panel.body.top);
        page.rows.notes[rename_row] = " · couldn't save";
        const failed = try page.bodyWidget().draw(ctx);
        try std.testing.expectEqual(idle_height + 1, failed.size.height);
        try std.testing.expectEqual(@as(?u16, 1), page.panel.fieldRow(0));
        page.rows.notes[rename_row] = null;
        page.editing = .renaming;
        const editing = try page.bodyWidget().draw(ctx);
        try std.testing.expectEqual(idle_height + 1, editing.size.height);
        try std.testing.expectEqual(@as(?u16, 1), page.panel.fieldRow(0));
        page.editing = .none;
    }
}

test "Chat info hosted tools advertise clipping at wide and narrow widths" {
    var fixture: Fixture = .{};
    fixture.init();
    fixture.session.tools = try .of(&.{
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
        "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
    });
    var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
    page.refresh();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]bool{ true, false }) |unicode| for ([_]u16{ 140, 46 }) |width| {
        fixture.unicode = unicode;
        page.present(fixture.props());
        const body = try dumpWidget(page.bodyWidget(), arena.allocator(), width, 16);
        const mark = if (unicode) "…" else ".";
        try std.testing.expect(std.mem.endsWith(u8, page.fields[2].value, mark));
        try std.testing.expect(std.mem.indexOf(u8, body, page.fields[2].value) != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "Fix retry deadline") == null);
        try std.testing.expectEqual(@as(usize, Panel.valueWidth(width)), page.fields[2].value.len - mark.len + (if (unicode) @as(usize, 1) else mark.len));
        const footer = try dumpWidget(page.footerWidget(), arena.allocator(), width, 1);
        try std.testing.expect(std.mem.indexOf(u8, footer, "Fix retry deadline") != null);
        try std.testing.expect(std.mem.endsWith(u8, footer, "esc\n"));
        page.rows.notes[2] = " · couldn't save";
        const failed = try dumpWidget(page.bodyWidget(), arena.allocator(), width, 16);
        try std.testing.expect(std.mem.endsWith(u8, page.fields[2].value, mark));
        try std.testing.expect(std.mem.indexOf(u8, failed, "couldn't save") != null);
        page.rows.notes[2] = null;
    };
}

test "Chat info hosted body excludes its independent single-row footer" {
    var fixture: Fixture = .{};
    fixture.init();
    var page: Self = .{ .backend = fixture.backend(), .props = fixture.props(), .home = "/home/d" };
    page.refresh();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]bool{ true, false }) |unicode| for ([_]u16{ 46, 99 }) |width| {
        fixture.unicode = unicode;
        page.present(fixture.props());
        const body = try dumpWidget(page.bodyWidget(), arena.allocator(), width, 14);
        const footer = try dumpWidget(page.footerWidget(), arena.allocator(), width, 1);
        const complete = try dump(&page, arena.allocator(), width, 15);
        try std.testing.expect(std.mem.indexOf(u8, body, "Context") != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "Rename") != null);
        try std.testing.expect(std.mem.indexOf(u8, body, " info") == null);
        try std.testing.expect(std.mem.indexOf(u8, body, "esc close") == null);
        try std.testing.expect(std.mem.indexOf(u8, footer, "Fix retry deadline") != null);
        try std.testing.expect(std.mem.indexOf(u8, footer, "info") == null);
        try std.testing.expect(std.mem.indexOf(u8, footer, "esc close") == null);
        try std.testing.expect(std.mem.endsWith(u8, footer, "esc\n"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, footer, "\n"));
        try std.testing.expect(std.mem.indexOf(u8, body, "Fix retry deadline") == null);
        try std.testing.expect(std.mem.indexOf(u8, complete, "Fix retry deadline") != null);
        if (!unicode) for (body) |byte| try std.testing.expect(byte < 0x80);
        if (!unicode) for (footer) |byte| try std.testing.expect(byte < 0x80);
    };
}

test "Chat info Context appears only for measured estimates regardless of work or history" {
    var fixture: Fixture = .{};
    fixture.init();
    var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for (std.enums.values(@FieldType(status.Work, "state"))) |work| for ([_]bool{ false, true }) |history| for ([_]?u64{ null, 0, 18, 31_200 }) |estimate| {
        fixture.session.work.state = work;
        fixture.session.work.recent_count = @intFromBool(history);
        fixture.session.work.recent[0] = .{ .message = .{}, .outcome = .{} };
        fixture.session.context_estimate = estimate;
        page.refresh();
        const text = try dumpWidget(page.bodyWidget(), arena.allocator(), 99, 14);
        try std.testing.expectEqual(estimate != null, page.fields[context_row].visible);
        try std.testing.expectEqual(estimate != null, std.mem.indexOf(u8, text, "Context") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "unknown") == null);
        if (estimate) |tokens| {
            try std.testing.expect(std.mem.indexOf(u8, text, switch (tokens) {
                0 => "Context         0 of 244,800",
                18 => "Context         18 of 244,800",
                else => "Context         31,200 of 244,800",
            }) != null);
        } else try std.testing.expect(std.mem.indexOf(u8, text, "Model           gpt-6.1-sol\n\n   Rename") != null);
        _ = arena.reset(.retain_capacity);
    };
    fixture.fail_read = true;
    page.refresh();
    const retained = try dumpWidget(page.bodyWidget(), arena.allocator(), 99, 14);
    try std.testing.expect(std.mem.indexOf(u8, retained, "31,200 of 244,800") != null);
}

test "SUI-171 Chat info Context shows the Host reported threshold" {
    var fixture: Fixture = .{};
    fixture.init();
    var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const cases = [_]struct { estimate: ?u64, trigger: ?u64, value: ?[]const u8 }{
        .{ .estimate = null, .trigger = null, .value = null },
        .{ .estimate = null, .trigger = 244_800, .value = null },
        .{ .estimate = 18, .trigger = null, .value = null },
        .{ .estimate = 18, .trigger = 0, .value = null },
        .{ .estimate = 0, .trigger = 115_200, .value = "0 of 115,200" },
        .{ .estimate = 18, .trigger = 244_800, .value = "18 of 244,800" },
        .{ .estimate = 31_200, .trigger = 12_345, .value = "31,200 of 12,345" },
    };
    for ([_]u16{ 46, 140 }) |width| for ([_]bool{ false, true }) |unicode| for (cases) |case| {
        fixture.session.context_estimate = case.estimate;
        fixture.session.compaction_trigger = case.trigger;
        fixture.unicode = unicode;
        page.present(fixture.props());
        page.refresh();
        const text = try dumpWidget(page.bodyWidget(), arena.allocator(), width, 14);
        try std.testing.expectEqual(case.value != null, page.fields[context_row].visible);
        if (case.value) |value| {
            try std.testing.expectEqualStrings(value, page.fields[context_row].value);
            try std.testing.expect(std.mem.indexOf(u8, text, value) != null);
        } else try std.testing.expect(std.mem.indexOf(u8, text, "Context") == null);
        _ = arena.reset(.retain_capacity);
    };
}

test "Chat info hidden Context preserves action IDs failures and the blank action separator" {
    var fixture: Fixture = .{};
    fixture.init();
    var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    for ([_]?u64{ null, 18 }) |estimate| for ([_]u16{ 46, 99 }) |width| {
        fixture.session.context_estimate = estimate;
        page.refresh();
        _ = try dumpWidget(page.bodyWidget(), arena.allocator(), width, 15);
        page.panel.cursor.selected = 4;
        for ([_]usize{ 7, 8, 9 }) |selected| {
            try press(&page, &ctx, if (selected == 7) vaxis.Key.down else vaxis.Key.right);
            try std.testing.expectEqual(selected, page.panel.cursor.selected);
        }
        for ([_]usize{ 8, 7, 4 }) |selected| {
            try press(&page, &ctx, if (selected == 4) vaxis.Key.up else vaxis.Key.left);
            try std.testing.expectEqual(selected, page.panel.cursor.selected);
        }
        page.rows.notes[archive_row] = " · couldn't archive";
        page.rows.saving = 9;
        fixture.state_value = .pending;
        const text = try dumpWidget(page.bodyWidget(), arena.allocator(), width, 15);
        try std.testing.expectEqual(@as(usize, 7), page.panel.props.fields.len);
        try std.testing.expectEqual(@as(?usize, 9), page.rows.saving);
        try std.testing.expectEqual(@as(u16, 1), page.panel.props.action_gap);
        try std.testing.expect(std.mem.indexOf(u8, text, "\n\n   Rename") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "Archive: couldn't archive") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "Copy: saving") != null);
        if (width == 46) {
            try std.testing.expect(page.panel.props.stacked_actions);
            try std.testing.expect(std.mem.indexOf(u8, text, "\n   Archive: couldn't archive\n   Copy: saving\n") != null);
        }
        fixture.session.context_estimate = if (estimate == null) 18 else null;
        fixture.state_value = .failed;
        try tick(&page, &fixture, &ctx);
        try std.testing.expectEqual(@as(?usize, null), page.rows.saving);
        try std.testing.expectEqualStrings(" · couldn't copy", page.rows.notes[copy_row].?);
        try std.testing.expectEqualStrings(" · couldn't archive", page.rows.notes[archive_row].?);
        page.rows.notes[archive_row] = null;
        page.rows.notes[copy_row] = null;
    };
}

test "Chat info Folder prefers whole components then a grapheme-aligned basename suffix" {
    var fixture: Fixture = .{};
    fixture.init();
    var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const cases = [_]struct { home: []const u8 = "/home/d", path: []const u8, room: u16, unicode: bool = true, expected: []const u8 }{
        .{ .path = "/home/d", .room = 1, .expected = "~" },
        .{ .path = "/home/d/code/rui", .room = 10, .expected = "~/code/rui" },
        .{ .path = "/home/d/code/rui", .room = 9, .expected = "…/rui" },
        .{ .path = "/home/d/code/rui", .room = 5, .expected = "…/rui" },
        .{ .path = "/home/d/code/rui", .room = 4, .expected = "…rui" },
        .{ .path = "/home/d/code/rui", .room = 1, .expected = "…" },
        .{ .path = "/home/d/code/rui", .room = 0, .expected = "" },
        .{ .path = "/home/dx/code/rui", .room = 17, .expected = "/home/dx/code/rui" },
        .{ .path = "/home/dx/code/rui", .room = 10, .expected = "…/code/rui" },
        .{ .home = "/", .path = "/code/rui", .room = 9, .expected = "/code/rui" },
        .{ .home = "", .path = "code/rui", .room = 8, .expected = "code/rui" },
        .{ .home = "", .path = "code/rui", .room = 7, .expected = "…/rui" },
        .{ .path = "/home/d/code/rui", .room = 7, .unicode = false, .expected = ".../rui" },
        .{ .path = "/home/d/code/rui", .room = 6, .unicode = false, .expected = "...rui" },
        .{ .path = "/home/d/code/rui", .room = 2, .unicode = false, .expected = ".." },
        .{ .path = "/home/d/code/界界", .room = 6, .expected = "…/界界" },
        .{ .path = "/home/d/code/界界", .room = 6, .unicode = false, .expected = ".../??" },
        .{ .path = "/home/d/code/界界", .room = 4, .expected = "…界" },
        .{ .path = "/home/d/code/界界", .room = 2, .expected = "…" },
        .{ .path = "/home/d/code/界界", .room = 4, .unicode = false, .expected = "...?" },
        .{ .path = "/home/d/code/abce\u{301}界", .room = 4, .expected = "…e\u{301}界" },
        .{ .path = "/home/d/code/abce\u{301}界", .room = 3, .expected = "…界" },
        .{ .path = "/home/d/code/abce\u{301}界", .room = 2, .expected = "…" },
        .{ .path = "/home/d/code/abce\u{301}界", .room = 5, .unicode = false, .expected = "...??" },
        .{ .path = "/home/d/very-long-parent/full-basename", .room = 15, .expected = "…/full-basename" },
        .{ .path = "/home/d/full-basename", .room = 12, .expected = "…ll-basename" },
        .{ .home = "", .path = "full-basename", .room = 13, .expected = "full-basename" },
        .{ .home = "", .path = "full-basename", .room = 12, .expected = "…ll-basename" },
    };
    for (cases) |case| {
        errdefer std.debug.print("Folder path={s} room={d} unicode={}\n", .{ case.path, case.room, case.unicode });
        fixture.unicode = case.unicode;
        page.present(fixture.props());
        fixture.session.workspace.set(case.path) catch unreachable;
        page.home = case.home;
        page.refresh();
        page.bind();
        const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = case.room + 21, .height = 14 }, .cell_size = .{} };
        const value = try page.folderValue(ctx, case.room);
        try std.testing.expectEqualStrings(case.expected, value);
        try std.testing.expect(ctx.stringWidth(value) <= case.room);
        _ = try page.bodyWidget().draw(ctx);
        try std.testing.expectEqualStrings(case.expected, page.fields[3].value);
        const text = try dumpWidget(page.bodyWidget(), arena.allocator(), case.room + 21, 14);
        if (case.expected.len > 0) try std.testing.expect(std.mem.indexOf(u8, text, case.expected) != null);
        if (!case.unicode) for (text) |byte| try std.testing.expect(byte < 0x80);
        _ = arena.reset(.retain_capacity);
    }
    const basename = "a-basename-too-long-for-this-view";
    try fixture.session.workspace.set("/home/d/parent/" ++ basename);
    page.home = "/home/d";
    fixture.unicode = true;
    page.present(fixture.props());
    page.refresh();
    page.bind();
    for (0..basename.len + 2) |room| {
        const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = @intCast(room + 19), .height = 14 }, .cell_size = .{} };
        const expected = if (room == 0) "" else try std.fmt.allocPrint(arena.allocator(), "…{s}", .{basename[basename.len - (room - 1) ..]});
        try std.testing.expectEqualStrings(expected, try page.folderValue(ctx, @intCast(room)));
    }
}

fn expectSurfaceBounds(surface: vxfw.Surface) !void {
    for (surface.children) |child| {
        try std.testing.expect(child.origin.row + child.surface.size.height <= surface.size.height);
        try std.testing.expect(child.origin.col + child.surface.size.width <= surface.size.width);
        try expectSurfaceBounds(child.surface);
    }
}

test "Chat info hosted parts and standalone wrapper respect finite zero and small bounds" {
    var fixture: Fixture = .{};
    fixture.init();
    var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
    page.refresh();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]bool{ true, false }) |unicode| for ([_]bool{ false, true }) |failed| for (0..65) |width| for (0..15) |height| {
        fixture.unicode = unicode;
        page.present(fixture.props());
        page.rows.notes[1] = if (failed) " · couldn't save" else null;
        page.rows.notes[rename_row] = if (failed) " · name couldn't be entered" else null;
        page.rows.notes[archive_row] = if (failed) " · couldn't archive" else null;
        page.rows.notes[copy_row] = if (failed) " · couldn't copy" else null;
        for ([_]vxfw.Widget{ page.bodyWidget(), page.footerWidget(), page.widget() }, 0..) |part, index| {
            const surface = try part.draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = @intCast(width), .height = @intCast(height) }, .cell_size = .{} });
            try std.testing.expect(surface.size.width <= width);
            try std.testing.expect(surface.size.height <= height);
            if (index == 1) try std.testing.expectEqual(@as(u16, if (height == 0) 0 else 1), surface.size.height);
            try expectSurfaceBounds(surface);
            _ = arena.reset(.retain_capacity);
        }
    };
}

test "Chat info Rename recovers refused input without reopening its field" {
    const Fault = enum { typed_overflow, invalid_utf8, invalid_scalar, paste_overflow, invalid_paste, edit_rejected, paste_edit_rejected, unbound };
    for (std.enums.values(Fault)) |fault| {
        errdefer std.debug.print("Rename recovery fault={s}\n", .{@tagName(fault)});
        var fixture: Fixture = .{};
        fixture.init();
        var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
        page.refresh();
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        page.panel.cursor.selected = 7;
        try press(&page, &ctx, vaxis.Key.enter);
        try press(&page, &ctx, vaxis.Key.left);
        const spaces = @as([status.max_label_bytes + 1]u8, @splat(' '));
        switch (fault) {
            .typed_overflow => try typeText(&page, &ctx, &spaces),
            .invalid_utf8 => try typeText(&page, &ctx, "\xff"),
            .invalid_scalar => try typeText(&page, &ctx, "z\x01"),
            .edit_rejected => {
                page.rename_editor.setCursor(0);
                try typeText(&page, &ctx, "\u{301}");
            },
            .unbound => try page.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = 'u', .mods = .{ .alt = true } } }),
            .paste_overflow, .invalid_paste, .paste_edit_rejected => {
                try page.widget().handleEvent(&ctx, .paste_start);
                try typeText(&page, &ctx, switch (fault) {
                    .paste_overflow => &spaces,
                    .invalid_paste => "\xff",
                    .paste_edit_rejected => "ok\n\u{301}",
                    else => unreachable,
                });
                try page.widget().handleEvent(&ctx, .paste_end);
                if (fault == .paste_overflow) try std.testing.expectEqualStrings(page.title(), page.rename_editor.text());
            },
        }
        const retained = try arena.allocator().dupe(u8, page.rename_editor.text());
        const caret = page.rename_editor.cursor();
        if (page.rename_editor.rejected != null) try press(&page, &ctx, vaxis.Key.enter);
        try std.testing.expect(page.editing.isRenaming());
        try std.testing.expectEqual(@as(?Edit, null), fixture.edit);
        try std.testing.expectEqualStrings(retained, page.rename_editor.text());
        try std.testing.expectEqual(caret, page.rename_editor.cursor());
        try std.testing.expect(page.rename_editor.rejected == null);
        try std.testing.expect(page.rename_editor.takesInsertion());
        for ([_]u16{ 99, 46 }) |width| {
            try std.testing.expectEqual(fault != .unbound, std.mem.indexOf(u8, try dump(&page, arena.allocator(), width, 12), "couldn't be entered") != null);
        }
        if (caret == 0) try press(&page, &ctx, vaxis.Key.right);
        try press(&page, &ctx, vaxis.Key.backspace);
        try std.testing.expectEqual(retained.len - 1, page.rename_editor.text().len);
        try typeText(&page, &ctx, "X");
        const corrected = try arena.allocator().dupe(u8, page.rename_editor.text());
        try press(&page, &ctx, vaxis.Key.enter);
        try std.testing.expect(!page.editing.isRenaming());
        try std.testing.expectEqualStrings(corrected, fixture.edit.?.label);
        try std.testing.expectEqual(@as(?[]const u8, null), page.rows.notes[rename_row]);
    }
}

test "Chat info Model asks the shared model read before it opens the choice" {
    var fixture: Fixture = .{};
    fixture.init();
    var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
    page.refresh();
    page.openModel(null);
    try std.testing.expectEqual(@as(usize, 1), fixture.model_asks);
    page.openModel(null);
    try std.testing.expectEqual(@as(usize, 2), fixture.model_asks);
}

test "Chat info natural body matches the mock grows by actual Model rows and shrinks on filtering or cancel" {
    const picker = @import("model_picker.zig");
    const entries = comptime blk: {
        var result: [10]picker.Entry = undefined;
        for (&result, 0..) |*entry, index| entry.* = .{ .id = std.fmt.comptimePrint("model-{d}", .{index}), .offers = &.{.{ .provider = provider_route.nameOf(.codex) }} };
        break :blk result;
    };
    const menu: picker.Menu = .{ .entries = &entries };
    for ([_]bool{ false, true }) |context| for ([_]bool{ false, true }) |unicode| for ([_]u16{ 46, 99 }) |width| {
        var fixture: Fixture = .{ .unicode = unicode };
        fixture.init();
        if (!context) fixture.session.context_estimate = null;
        var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
        page.refresh();
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 40 }, .cell_size = .{} };
        const base_height: u16 = if (context) 9 else 8;
        const body = try page.bodyWidget().draw(ctx);
        try std.testing.expectEqual(base_height, body.size.height);
        const complete = try page.widget().draw(ctx);
        try std.testing.expectEqual(base_height + 2, complete.size.height);
        try std.testing.expectEqual(@as(i17, base_height + 1), complete.children[1].origin.row);
        const text = try dumpWidget(page.bodyWidget(), arena.allocator(), width, 40);
        try std.testing.expect(std.mem.endsWith(u8, text, "   Rename     Archive     Copy last answer\n\n"));
        page.panel.cursor.selected = 4;
        page.model_choice.open(&menu, provider_route.nameOf(.codex), "model-0");
        const all = try page.bodyWidget().draw(ctx);
        try std.testing.expectEqual(base_height + 8, all.size.height);
        try std.testing.expectEqual(@as(u16, 8), page.panel.custom_height);
        try std.testing.expectEqual(@as(u16, 4), all.cursor.?.row);
        try std.testing.expectEqual(@as(usize, 7), page.model_choice.hits.len);
        try typeText(&page, &events, "9");
        const narrowed = try page.bodyWidget().draw(ctx);
        try std.testing.expectEqual(base_height + 1, narrowed.size.height);
        try std.testing.expectEqual(@as(u16, 1), page.panel.custom_height);
        try std.testing.expectEqual(@as(usize, 1), page.model_choice.hits.len);
        try std.testing.expectEqual(@as(u16, 4), narrowed.cursor.?.row);
        try std.testing.expectEqual(@as(u16, 20), narrowed.cursor.?.col);
        const narrowed_text = try dumpWidget(page.bodyWidget(), arena.allocator(), width, 40);
        try std.testing.expect(std.mem.indexOf(u8, narrowed_text, "model-9") != null);
        try std.testing.expect(std.mem.indexOf(u8, narrowed_text, "Filter:") == null);
        try press(&page, &events, vaxis.Key.escape);
        try std.testing.expectEqual(base_height, (try page.bodyWidget().draw(ctx)).size.height);
        page.rows.notes[archive_row] = " · couldn't archive";
        page.rows.notes[copy_row] = " · couldn't copy";
        const failed = try page.bodyWidget().draw(ctx);
        try std.testing.expectEqual(base_height + @as(u16, if (width == 46) 2 else 0), failed.size.height);
        try std.testing.expectEqual(width == 46, page.panel.props.stacked_actions);
    };
}

test "Chat info drops the tools draft when a click closes the tools checklist" {
    var fixture: Fixture = .{};
    fixture.init();
    var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
    page.refresh();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const draw_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 99, .height = 24 }, .cell_size = .{} };
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    page.panel.cursor.selected = tools_row;
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expect(page.editing.chosen() != null and page.panel.listCursor(tools_row) != null);
    _ = try page.widget().draw(draw_ctx);
    try page.widget().handleEvent(&ctx, .{ .mouse = .{ .col = 98, .row = 1, .button = .left, .type = .press, .mods = .{} } });
    try std.testing.expect(page.panel.listCursor(tools_row) == null);
    const tools_before = page.read.session.tools;
    try press(&page, &ctx, ' ');
    try std.testing.expect(page.editing.chosen() == null);
    try press(&page, &ctx, vaxis.Key.escape);
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expect(std.meta.eql(tools_before, page.read.session.tools));
    if (fixture.edit) |edit| try std.testing.expect(edit != .tools);
}

test "Chat info hover follows editable fields and action click regions without changing selection" {
    for ([_]u16{ 46, 99 }) |width| {
        var fixture: Fixture = .{};
        fixture.init();
        var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
        page.refresh();
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const draw_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 12 }, .cell_size = .{} };
        _ = try page.widget().draw(draw_ctx);
        var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        try page.widget().handleEvent(&events, .mouse_enter);
        var shown: usize = 0;
        for (0..page.fields.len) |index| {
            if (!page.fields[index].visible) continue;
            defer shown += 1;
            const selectable = index != 3 and index != context_row;
            const mouse: vaxis.Mouse = .{ .col = @intCast(width - 1), .row = @intCast(1 + shown), .button = .none, .type = .motion, .mods = .{} };
            try page.widget().handleEvent(&events, .{ .mouse = mouse });
            const drawn = try page.widget().draw(draw_ctx);
            try std.testing.expectEqual(selectable, page.panel.hover.pointing);
            try std.testing.expectEqual(if (index == 0) page.panel.style().selection else if (selectable) page.panel.style().hover else page.panel.style().ground, drawn.children[0].surface.readCell(width - 1, @intCast(1 + shown)).style);
            try std.testing.expectEqual(@as(usize, 0), page.panel.cursor.selected);
            try std.testing.expectEqual(@as(?Edit, null), fixture.edit);
        }
        for ([_]u16{ 3, 14, 26 }) |col| {
            try page.widget().handleEvent(&events, .{ .mouse = .{ .col = @intCast(col), .row = 8, .button = .none, .type = .motion, .mods = .{} } });
            const drawn = try page.widget().draw(draw_ctx);
            try std.testing.expectEqual(page.panel.style().hover, drawn.children[0].surface.readCell(col, 8).style);
            try std.testing.expect(page.panel.hover.pointing);
            try std.testing.expectEqual(@as(usize, 0), page.panel.cursor.selected);
        }
        try page.widget().handleEvent(&events, .mouse_leave);
        try std.testing.expect(!page.panel.hover.pointing);
        for (events.cmds.items) |cmd| try std.testing.expect(cmd != .request_focus);
        try page.widget().handleEvent(&events, .{ .mouse = .{ .col = @intCast(width - 1), .row = 2, .button = .left, .type = .press, .mods = .{} } });
        try std.testing.expectEqual(@as(usize, 1), page.panel.cursor.choice.?.field);
        _ = try page.widget().draw(draw_ctx);
        try page.widget().handleEvent(&events, .{ .mouse = .{ .col = @intCast(width - 1), .row = 3, .button = .left, .type = .press, .mods = .{} } });
        try std.testing.expectEqual(@as(@FieldType(status.Session, "permission"), .bypass), fixture.edit.?.permission);
    }
}

test "Chat info standalone choices reuse edits hide pending preserve failures and close success" {
    var fixture: Fixture = .{};
    fixture.init();
    var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    try page.openStandaloneChoice(&ctx, .effort);
    try std.testing.expect(page.standaloneOpen());
    try std.testing.expectEqual(Row.effort, page.standaloneField().?);
    const drawn = try page.standaloneWidget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 46, .height = 30 }, .cell_size = .{} });
    try std.testing.expectEqualStrings("E", drawn.readCell(1, 0).char.grapheme);
    try std.testing.expectEqual(@as(u16, @intCast(1 + page.effort_choices.slice().len)), drawn.size.height);
    try page.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.enter } });
    try std.testing.expect(!page.hasChoice());
    try std.testing.expect(!page.standaloneOpen());
    try std.testing.expectEqual(@as(?usize, 0), page.rows.saving);
    try page.openStandaloneChoice(&ctx, .model);
    try std.testing.expectEqual(Row.effort, page.standaloneField().?);
    fixture.state_value = .failed;
    try tick(&page, &fixture, &ctx);
    try std.testing.expect(page.standaloneOpen());
    try std.testing.expectEqualStrings(" · couldn't save", page.rows.notes[0].?);
    page.closeStandaloneChoice();
    try std.testing.expect(!page.standaloneOpen());
    try page.openStandaloneChoice(&ctx, .model);
    try std.testing.expect(page.model_choice.state.active);
    for ([_]u16{ 0, 1, 2, 46, 140 }) |width| for (0..12) |height| {
        const model_surface = try page.standaloneWidget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = @intCast(height) }, .cell_size = .{} });
        try std.testing.expect(model_surface.size.height <= height);
        for (model_surface.children) |child| {
            try std.testing.expect(child.origin.row + child.surface.size.height <= model_surface.size.height);
            try std.testing.expect(child.origin.col + child.surface.size.width <= model_surface.size.width);
        }
    };
    try std.testing.expect(!page.model_choice.props.show_more);
    try page.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.enter } });
    fixture.state_value = .saved;
    try tick(&page, &fixture, &ctx);
    try std.testing.expect(!page.standaloneOpen());
    try std.testing.expect(page.rows.standalone == null);
    try page.openStandaloneChoice(&ctx, .effort);
    page.refresh();
    try std.testing.expect(!page.standaloneOpen());
    page.bind();
    try std.testing.expect(page.model_choice.props.show_more);
}

test "Chat info standalone draw invalidation never falls through to enclosing page" {
    const picker = @import("model_picker.zig");
    const entries = comptime blk: {
        var result: [10]picker.Entry = undefined;
        for (&result, 0..) |*entry, index| entry.* = .{ .id = if (index == 0) "gpt-6.1-sol" else std.fmt.comptimePrint("model-{d}", .{index}), .offers = &.{.{ .provider = provider_route.nameOf(.codex) }} };
        break :blk result;
    };
    const menu: picker.Menu = .{ .entries = &entries };
    const Live = struct {
        const Source = struct { revision: u64 = 0, menu: ?*const picker.Menu = &menu };
        fn read(raw: *anyopaque) ModelChoice.Snapshot {
            const live: *Source = @ptrCast(@alignCast(raw));
            return .{ .menu = live.menu, .revision = live.revision };
        }
    };
    var fixture: Fixture = .{};
    fixture.init();
    var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 46, .height = 30 }, .cell_size = .{} };
    try page.openStandaloneChoice(&events, .model);
    var live: Live.Source = .{};
    page.model_choice.source = .{ .context = &live, .read = Live.read };
    page.model_choice.revision = live.revision;
    const first = try page.standaloneWidget().draw(ctx);
    try std.testing.expect(first.size.height > 0);
    live.revision += 1;
    const rebound = try page.standaloneWidget().draw(ctx);
    try std.testing.expect(rebound.size.height > 0);
    try std.testing.expect(page.standaloneOpen());
    live.menu = null;
    const closed = try page.standaloneWidget().draw(ctx);
    try std.testing.expectEqual(@as(u16, 0), closed.size.height);
    try std.testing.expectEqual(@as(usize, 0), closed.buffer.len);
    try std.testing.expectEqual(@as(usize, 0), closed.children.len);
    try std.testing.expect(!page.standaloneOpen());
    try page.openStandaloneChoice(&events, .effort);
    try page.widget().handleEvent(&events, .{ .key_press = .{ .codepoint = vaxis.Key.enter } });
    const pending = try page.standaloneWidget().draw(ctx);
    try std.testing.expectEqual(@as(u16, 0), pending.size.height);
}

test "Chat info and the standalone effort choices rebind an omitted model while open" {
    const picker = @import("model_picker.zig");
    const provider = provider_route.nameOf(.openai);
    var menu: picker.Menu = .{};
    try menu.sources.set(provider, .live);
    for ([_]bool{ true, false }) |standalone| for ([_][]const u8{ "gpt-4.1", "unlisted-custom" }, [_]bool{ true, false }) |id, known| {
        var fixture: Fixture = .{ .menu = &menu };
        fixture.init();
        fixture.session.provider = provider;
        try fixture.session.model.set(id);
        fixture.session.effort = null;
        var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        page.refresh();
        if (standalone) try page.openStandaloneChoice(&ctx, .effort) else try press(&page, &ctx, vaxis.Key.enter);
        try std.testing.expectEqual(1, page.effort_choices.slice().len);
        const shown = if (standalone) page.standaloneWidget() else page.widget();
        const draw_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 46, .height = 30 }, .cell_size = .{} };
        const first = fixture.selected.request(Fixture.models(&fixture), page.modelTarget()).?;
        fixture.selected = first.complete(error.InvalidModelList);
        _ = try shown.draw(draw_ctx);
        try std.testing.expect(page.effort_choices.pick(1) == .retry);
        try shown.handleEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.down } });
        try shown.handleEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.enter } });
        try std.testing.expectEqual(0, fixture.model_asks);
        try std.testing.expectEqual(1, page.panel.cursor.choice.?.list.labels.len);
        const lookup = fixture.selected.request(Fixture.models(&fixture), page.modelTarget()).?;
        var exact = try picker.testMenu(&.{.{ .provider = provider, .list = .catalog, .catalog_provider = "openai", .exact = id }});
        defer exact.deinit(std.testing.allocator);
        fixture.selected = lookup.complete(&exact);
        _ = try shown.draw(draw_ctx);
        const labels = page.panel.cursor.choice.?.list.labels;
        try std.testing.expectEqual(known, labels.len == 1);
        try std.testing.expectEqualStrings("model default", labels[0]);
        try std.testing.expectEqual(0, fixture.save_calls);
    };
}

test "Chat info standalone effort checks the actual Session effort without changing full-page override semantics" {
    for ([_]bool{ false, true }) |explicit| for ([_]?catalog.ReasoningEffort{ .high, .low, null }) |effort| {
        var fixture: Fixture = .{};
        fixture.init();
        try fixture.highOnly();
        fixture.session.effort = effort;
        fixture.session.effort_override = explicit;
        var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        page.refresh();
        try press(&page, &ctx, vaxis.Key.enter);
        const actual: ?usize = if (effort == null) 0 else if (effort == .high) 1 else null;
        try std.testing.expectEqual(if (!explicit) @as(?usize, 0) else actual, page.panel.cursor.choice.?.list.current.one);
        page.cancelChoice();
        try page.openStandaloneChoice(&ctx, .effort);
        try std.testing.expectEqual(@as(usize, 2), page.effort_choices.slice().len);
        try std.testing.expectEqualStrings("model default", page.effort_choices.slice()[0]);
        try std.testing.expectEqualStrings("high", page.effort_choices.slice()[1]);
        try std.testing.expectEqual(actual, page.panel.cursor.choice.?.list.current.one);
        for ([_]u16{ 46, 140 }) |width| {
            const drawn = try page.standaloneWidget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 20 }, .cell_size = .{} });
            for (0..page.effort_choices.slice().len) |row| try std.testing.expectEqualStrings(if (actual == row) "✓" else " ", drawn.readCell(3, @intCast(row + 1)).char.grapheme);
        }
    };
}

test "SUI-136 an unconfirmed choice opens a new edit instead of retrying" {
    var fixture: Fixture = .{};
    fixture.init();
    var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    try page.openStandaloneChoice(&ctx, .effort);
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expectEqual(@as(usize, 1), fixture.save_calls);
    fixture.state_value = .unconfirmed;
    try tick(&page, &fixture, &ctx);
    try std.testing.expect(page.standaloneUnconfirmed() and !page.hasChoice());
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expect(page.hasChoice());
    try std.testing.expectEqual(@as(usize, 1), fixture.save_calls);
}

test "SUI-136 a status re-read keeps an unconfirmed outcome in the panel and the standalone choice" {
    var fixture: Fixture = .{};
    fixture.init();
    var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    for ([_]bool{ false, true }) |standalone| {
        fixture.session.permission = .bypass;
        const row: usize = if (standalone) effort_row else permissions_row;
        if (standalone) {
            try page.openStandaloneChoice(&ctx, .effort);
        } else {
            page.refresh();
            page.panel.cursor.selected = permissions_row;
            try press(&page, &ctx, vaxis.Key.enter);
            try press(&page, &ctx, vaxis.Key.down);
        }
        try press(&page, &ctx, vaxis.Key.enter);
        fixture.state_value = .unconfirmed;
        try tick(&page, &fixture, &ctx);
        fixture.session.permission = .ask;
        page.capture(.shown);
        try std.testing.expectEqualStrings(" · not confirmed · /requests", page.rows.notes[row].?);
        try std.testing.expectEqual(standalone, page.standaloneUnconfirmed());
        try std.testing.expectEqual(.ask, page.read.session.permission);
        page.closeStandaloneChoice();
    }
}

test "SUI-136 field notices clear only for the observed Configure key" {
    const a: [36]u8 = "01234567-89ab-4cde-8012-0123456789ab".*;
    const b: [36]u8 = "01234567-89ab-4cde-8012-0123456789ac".*;
    const store = try @import("bounded.zig").Bounded(@import("store_path.zig").max_bytes).from("/store-a");
    const original_a: @import("configure_outcome.zig").Original = .{ .key = a, .store = store };
    const original_b: @import("configure_outcome.zig").Original = .{ .key = b, .store = store };
    const other_store = try @import("bounded.zig").Bounded(@import("store_path.zig").max_bytes).from("/store-b");
    const same_key_other_store: @import("configure_outcome.zig").Original = .{ .key = a, .store = other_store };
    var fixture: Fixture = .{};
    fixture.init();
    var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
    page.rows.unconfirmed[0] = original_a;
    page.rows.unconfirmed[1] = original_b;
    page.rows.unconfirmed[2] = same_key_other_store;
    page.rows.notes[2] = " · not confirmed · /requests";
    page.rows.notes[0] = " · not confirmed · /requests";
    page.rows.notes[1] = " · not confirmed · /requests";
    page.clearUnconfirmed(.{ .original = original_a, .accepted = false });
    try std.testing.expect(page.rows.notes[0] == null and page.rows.unconfirmed[0] == null);
    try std.testing.expectEqual(b, page.rows.unconfirmed[1].?.key);
    try std.testing.expectEqualStrings(" · not confirmed · /requests", page.rows.notes[1].?);
    try std.testing.expectEqual(a, page.rows.unconfirmed[2].?.key);
    try std.testing.expect(page.rows.unconfirmed[2].?.store.eql("/store-b"));
}

test "Chat info standalone failure retry preserves field-only presentation and the actual effort check" {
    var fixture: Fixture = .{};
    fixture.init();
    try fixture.highOnly();
    fixture.session.effort = .high;
    fixture.session.effort_override = false;
    var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    try page.openStandaloneChoice(&ctx, .effort);
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expectEqual(Edit{ .effort = .high }, fixture.edit.?);
    fixture.state_value = .failed;
    try tick(&page, &fixture, &ctx);
    try std.testing.expect(page.standaloneOpen());
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expectEqual(Row.effort, page.standaloneField().?);
    try std.testing.expectEqual(Row.effort, page.standaloneField().?);
    try std.testing.expectEqual(@as(?usize, 1), page.panel.cursor.choice.?.list.current.one);
    try press(&page, &ctx, vaxis.Key.enter);
    fixture.state_value = .saved;
    try tick(&page, &fixture, &ctx);
    try std.testing.expect(!page.standaloneOpen() and page.rows.standalone == null);
    try page.openStandaloneChoice(&ctx, .effort);
    page.refresh();
    try std.testing.expect(!page.standaloneOpen());
}

test "Chat info standalone Model and Effort retry read and save failures by drawn click or Enter" {
    const Failure = enum { read, save, publication };
    for ([_]Row{ .model, .effort }) |field| for (std.enums.values(Failure)) |failure| for ([_]bool{ false, true }) |pointer| for ([_]u16{ 46, 140 }) |width| {
        errdefer std.debug.print("Chat standalone field={s} failure={s} pointer={} width={d}\n", .{ @tagName(field), @tagName(failure), pointer, width });
        var fixture: Fixture = .{ .fail_read = failure == .read };
        fixture.init();
        fixture.session.effort_override = false;
        var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        const draw_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 20 }, .cell_size = .{} };
        const click: vaxis.Mouse = .{ .col = 1, .row = 1, .button = .left, .type = .press, .mods = .{} };
        const index: usize = if (field == .model) 4 else 0;
        try page.openStandaloneChoice(&ctx, field);
        if (failure != .read) {
            fixture.fail_submit = failure == .publication;
            try press(&page, &ctx, vaxis.Key.enter);
            fixture.fail_submit = false;
            if (failure == .save) {
                try std.testing.expect(!page.standaloneOpen());
                try std.testing.expect(page.rows.saving != null and page.standaloneField() != null);
                const pending = try page.standaloneWidget().draw(draw_ctx);
                try std.testing.expectEqual(@as(u16, 0), pending.size.height);
                const reads = fixture.read_calls;
                const saves = fixture.save_calls;
                try @import("testing/app_events.zig").mouse(&ctx, pending, click);
                try press(&page, &ctx, vaxis.Key.enter);
                try std.testing.expectEqual(reads, fixture.read_calls);
                try std.testing.expectEqual(saves, fixture.save_calls);
                fixture.state_value = .failed;
                try tick(&page, &fixture, &ctx);
            }
        }
        try std.testing.expect(page.standaloneOpen() and !page.hasChoice());
        try std.testing.expect(page.rows.saving == null and !page.standaloneUnconfirmed());
        try std.testing.expectEqualStrings(if (failure == .read) " · couldn't read chat" else " · couldn't save", page.rows.notes[index].?);
        const retained = try page.standaloneWidget().draw(draw_ctx);
        try std.testing.expectEqual(@as(u16, 2), retained.size.height);
        try std.testing.expect(!std.mem.eql(u8, " ", retained.readCell(3, 1).char.grapheme));
        fixture.fail_read = false;
        const before_read = fixture.read_calls;
        const before_save = fixture.save_calls;
        if (pointer) try @import("testing/app_events.zig").mouse(&ctx, retained, click) else try press(&page, &ctx, vaxis.Key.enter);
        try std.testing.expectEqual(before_read + 1, fixture.read_calls);
        try std.testing.expectEqual(before_save, fixture.save_calls);
        try std.testing.expect(page.standaloneOpen() and page.hasChoice());
        try std.testing.expectEqual(field, page.standaloneField().?);
        try std.testing.expect(page.rows.notes[index] == null);
        if (field == .model) {
            try std.testing.expect(page.model_choice.state.active);
            try std.testing.expect(page.model_choice.state.provider.eql(fixture.session.provider));
            try std.testing.expectEqualStrings(fixture.session.model.slice(), page.model_choice.state.current);
        } else {
            const choice = page.panel.cursor.choice.?;
            try std.testing.expectEqualStrings("high", choice.list.labels[choice.list.current.one.?]);
        }
        try press(&page, &ctx, vaxis.Key.enter);
        try std.testing.expectEqual(before_save + 1, fixture.save_calls);
        if (field == .model) try std.testing.expectEqualStrings(fixture.session.model.slice(), fixture.edit.?.model) else try std.testing.expectEqual(Edit{ .effort = .high }, fixture.edit.?);
        fixture.state_value = .saved;
        try tick(&page, &fixture, &ctx);
        const saved = try page.standaloneWidget().draw(draw_ctx);
        try std.testing.expectEqual(@as(u16, 0), saved.size.height);
        const saves = fixture.save_calls;
        try @import("testing/app_events.zig").mouse(&ctx, saved, click);
        try std.testing.expectEqual(saves, fixture.save_calls);
        try std.testing.expect(!page.standaloneOpen());
    };
}

test "Chat info standalone lifetime domain closes every phase without cancelling admitted work or reopening late" {
    const Cases = @import("session_chrome.zig").StandaloneCases;
    const Outcome = enum { saved, failed, unread };
    for (Cases.all) |case| {
        if (case.screen != .chat) continue;
        for (std.enums.values(Outcome)) |outcome| {
            var fixture: Fixture = .{ .fail_read = case.phase == .read_failed };
            fixture.init();
            var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
            const row: Row = if (case.field == .model) .model else .effort;
            const index: usize = if (row == .model) 4 else 0;
            try page.openStandaloneChoice(&ctx, row);
            if (case.phase == .pending or case.phase == .save_failed) {
                try press(&page, &ctx, vaxis.Key.enter);
                if (case.phase == .save_failed) {
                    fixture.state_value = .failed;
                    try tick(&page, &fixture, &ctx);
                }
            }
            try std.testing.expectEqual(@as(?Row, row), page.standaloneField());
            try std.testing.expectEqual(case.phase == .pending, page.rows.saving != null);
            try std.testing.expectEqual(case.phase == .read_failed or case.phase == .save_failed, page.rows.notes[index] != null);
            try std.testing.expectEqual(case.phase != .pending, page.standaloneOpen());
            const admitted = page.rows.saving;
            switch (case.ending) {
                .refresh => page.refresh(),
                .escape, .close_click, .navigate => page.closeStandaloneChoice(),
            }
            try std.testing.expect(!page.standaloneOpen());
            try std.testing.expect(page.standaloneField() == null);
            try std.testing.expect(page.rows.standalone == null);
            try std.testing.expectEqual(admitted, page.rows.saving);
            try std.testing.expect(!page.hasChoice());
            if (admitted != null) {
                fixture.fail_read = outcome == .unread;
                fixture.state_value = if (outcome == .failed) .failed else .saved;
                const reads = fixture.read_calls;
                page.present(fixture.props());
                try page.standaloneWidget().handleEvent(&ctx, .tick);
                try std.testing.expectEqual(reads + 1, fixture.read_calls);
                try std.testing.expect(page.rows.saving == null);
                if (outcome != .saved) try std.testing.expect(page.rows.notes[index] != null);
            }
            try std.testing.expect(page.standaloneField() == null);
            try std.testing.expect(!page.standaloneOpen());
            const surface = try page.standaloneWidget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 46, .height = 20 }, .cell_size = .{} });
            try std.testing.expectEqual(@as(u16, 0), surface.size.height);
            try std.testing.expectEqual(@as(usize, 0), surface.buffer.len);
            try std.testing.expectEqual(@as(usize, 0), surface.children.len);
            const reads = fixture.read_calls;
            const saves = fixture.save_calls;
            try page.standaloneWidget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.enter } });
            try page.standaloneWidget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = 'x', .text = "x" } });
            try page.standaloneWidget().handleEvent(&ctx, .{ .mouse = .{ .col = 1, .row = 1, .button = .left, .type = .press, .mods = .{} } });
            try std.testing.expectEqual(reads, fixture.read_calls);
            try std.testing.expectEqual(saves, fixture.save_calls);
            try std.testing.expect(page.standaloneField() == null);
            page.bind();
            try std.testing.expect(page.model_choice.props.show_more);
        }
    }
}

test "Chat info copy label follows successful short reply dismissal replacement and failure" {
    var fixture: Fixture = .{};
    fixture.init();
    var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
    page.refresh();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    for ([_]u16{ 140, 46 }) |width| {
        page.panel.cursor.selected = 9;
        try press(&page, &ctx, vaxis.Key.enter);
        try std.testing.expectEqual(@as(?usize, 9), page.rows.saving);
        try std.testing.expect(std.mem.indexOf(u8, try dump(&page, arena.allocator(), width, 15), "Sent to clipboard") == null);
        fixture.copy_notice.showCopy(0, .panel_copy);
        page.present(fixture.props());
        fixture.state_value = .saved;
        try tick(&page, &fixture, &ctx);
        const copied = try dump(&page, arena.allocator(), width, 15);
        try std.testing.expect(std.mem.indexOf(u8, copied, "Rename     Archive     Sent to clipboard") != null);
        try std.testing.expect(std.mem.indexOf(u8, copied, "Copy last answer") == null);
        try std.testing.expect(!page.panel.props.stacked_actions);
        const sent_width = page.panel.props.actions[2].len;
        fixture.copy_notice.dismiss();
        page.present(fixture.props());
        try press(&page, &ctx, vaxis.Key.left);
        try std.testing.expect(std.mem.indexOf(u8, try dump(&page, arena.allocator(), width, 15), "Copy last answer") != null);
        try std.testing.expectEqual(sent_width, page.panel.props.actions[2].len);
        try std.testing.expect(!page.panel.props.stacked_actions);
        fixture.copy_notice.showCopy(0, .panel_copy);
        page.present(fixture.props());
        fixture.copy_notice.show(@import("marks.zig").Say.quiet("another reply"), 0);
        page.present(fixture.props());
        try std.testing.expect(std.mem.indexOf(u8, try dump(&page, arena.allocator(), width, 15), "Sent to clipboard") == null);
        page.panel.cursor.selected = 9;
        try press(&page, &ctx, vaxis.Key.enter);
        fixture.state_value = .failed;
        try tick(&page, &fixture, &ctx);
        const failed = try dump(&page, arena.allocator(), width, 15);
        try std.testing.expect(std.mem.indexOf(u8, failed, "Copy: couldn't copy") != null);
        try std.testing.expect(std.mem.indexOf(u8, failed, "Sent to clipboard") == null);
        fixture.fail_submit = true;
        try press(&page, &ctx, vaxis.Key.enter);
        try std.testing.expect(std.mem.indexOf(u8, try dump(&page, arena.allocator(), width, 15), "Sent to clipboard") == null);
        fixture.fail_submit = false;
    }
}

test "Chat info routes horizontal and forward reverse Tab without opening choices" {
    var fixture: Fixture = .{};
    fixture.init();
    var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
    page.refresh();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    page.panel.cursor.selected = 4;
    try press(&page, &ctx, vaxis.Key.down);
    try press(&page, &ctx, vaxis.Key.right);
    try std.testing.expectEqual(@as(usize, 8), page.panel.cursor.selected);
    _ = try dumpWidget(page.bodyWidget(), arena.allocator(), 99, 20);
    try press(&page, &ctx, vaxis.Key.tab);
    try std.testing.expectEqual(@as(usize, 9), page.panel.cursor.selected);
    try page.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.tab, .mods = .{ .shift = true } } });
    try std.testing.expectEqual(@as(usize, 8), page.panel.cursor.selected);
    try std.testing.expect(!page.hasChoice());
}

test "Chat info panel frame keeps row and model filter focus while clipped" {
    var fixture: Fixture = .{};
    fixture.init();
    var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
    page.refresh();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = alloc, .cmds = .empty };
    const full: vxfw.DrawContext = .{ .arena = alloc, .cell_arena = alloc, .min = .{}, .max = .{ .width = 99, .height = 20 }, .cell_size = .{} };
    const clipped = full.withConstraints(.{}, .{ .width = 99, .height = 0 });
    page.bind();
    page.panel.select(model_row);
    _ = try page.bodyWidget().draw(full);
    _ = try page.bodyWidget().draw(clipped);
    try press(&page, &ctx, vaxis.Key.tab);
    try std.testing.expectEqual(model_row, page.panel.selectedIndex());
    _ = try page.bodyWidget().draw(full);
    try press(&page, &ctx, vaxis.Key.tab);
    try std.testing.expectEqual(rename_row, page.panel.selectedIndex());

    page.panel.select(model_row);
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expect((try page.bodyWidget().draw(full)).cursor != null);
    _ = try page.bodyWidget().draw(clipped);
    try press(&page, &ctx, vaxis.Key.tab);
    try std.testing.expect((try page.bodyWidget().draw(full)).cursor != null);
    try press(&page, &ctx, vaxis.Key.tab);
    try std.testing.expect((try page.bodyWidget().draw(full)).cursor == null);
}

test "Chat info focus consumes drawn action layout across pending failures and Context visibility" {
    for ([_]?u64{ null, 18 }) |context| for ([_]u16{ 46, 99 }) |width| for ([_]bool{ false, true }) |archive_failed| for ([_]bool{ false, true }) |copy_pending| {
        var fixture: Fixture = .{};
        fixture.init();
        fixture.session.context_estimate = context;
        fixture.state_value = .pending;
        var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
        page.refresh();
        page.rows.notes[archive_row] = if (archive_failed) " · couldn't archive" else null;
        page.rows.saving = if (copy_pending) 9 else null;
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        _ = try dumpWidget(page.bodyWidget(), arena.allocator(), width, 20);
        const stacked = page.panel.props.stacked_actions;
        try std.testing.expectEqual(width == 46 and archive_failed, stacked);
        page.panel.cursor.selected = 7;
        try press(&page, &ctx, vaxis.Key.down);
        try std.testing.expectEqual(@as(usize, if (stacked) 8 else 7), page.panel.cursor.selected);
        page.panel.cursor.selected = 7;
        try press(&page, &ctx, vaxis.Key.right);
        try std.testing.expectEqual(@as(usize, if (stacked) 7 else 8), page.panel.cursor.selected);
        page.panel.cursor.selected = 9;
        try press(&page, &ctx, vaxis.Key.up);
        try std.testing.expectEqual(@as(usize, if (stacked) 8 else 4), page.panel.cursor.selected);
        page.panel.cursor.selected = 4;
        try press(&page, &ctx, vaxis.Key.tab);
        try std.testing.expectEqual(@as(usize, 7), page.panel.cursor.selected);
    };
}

test "Chat info contains only chat settings and never an app Memory row" {
    var fixture: Fixture = .{};
    fixture.init();
    var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]?u64{ null, 18 }) |context| for ([_]u16{ 46, 99 }) |width| {
        fixture.session.context_estimate = context;
        page.refresh();
        const text = try dump(&page, arena.allocator(), width, 20);
        try std.testing.expect(std.mem.indexOf(u8, text, "Memory") == null);
        try std.testing.expect(std.mem.indexOf(u8, text, "Permissions") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "Copy last answer") != null);
        try std.testing.expectEqual(@as(usize, 7), page.fields.len);
        _ = arena.reset(.retain_capacity);
    };
}

fn moveToTool(page: *Self, ctx: *vxfw.EventContext, tool: tools.BuiltInTool) !void {
    for (tool_labels) |_| {
        const row = page.panel.listCursor(tools_row) orelse return error.ToolPickerClosed;
        if (std.mem.eql(u8, tool_labels[row], tools.shown(tool))) return;
        try press(page, ctx, vaxis.Key.down);
    }
    return error.ToolNotInPicker;
}

test "Chat info allowed picker retains MCP names on no-op cancellation and built-in edits" {
    for ([_]u16{ 140, 46 }) |width| for ([_]enum { noop, cancel, remove_bash, add_message_agent }{ .noop, .cancel, .remove_bash, .add_message_agent }) |mode| {
        var fixture: Fixture = .{};
        fixture.init();
        fixture.session.tools = try .of(&.{ "bash", "find_tools", "lookup", "none" });
        fixture.session.loaded_tools = try .of(&.{ "find_tools", "none" });
        var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
        page.refresh();
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        _ = try page.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 30 }, .cell_size = .{} });
        try std.testing.expectEqualStrings("Allowed tools", page.fields[2].label);
        try std.testing.expectEqualStrings(if (width == 140) "bash, find_tools, lookup, none" else "bash, find_tools, lookup…", page.fields[2].value);
        page.panel.cursor.selected = 2;
        try press(&page, &ctx, vaxis.Key.enter);
        if (mode == .add_message_agent) try moveToTool(&page, &ctx, .message_agent);
        if (mode != .noop) try press(&page, &ctx, ' ');
        try press(&page, &ctx, if (mode == .cancel) vaxis.Key.escape else vaxis.Key.enter);
        try std.testing.expectEqualStrings("bash find_tools lookup none", page.read.session.tools.names.slice());
        try std.testing.expectEqualStrings("find_tools none", page.read.session.loaded_tools.names.slice());
        if (mode == .cancel) {
            try std.testing.expect(fixture.edit == null);
        } else {
            const expected = switch (mode) {
                .noop => "bash find_tools lookup none",
                .remove_bash => "find_tools lookup none",
                .add_message_agent => "bash find_tools lookup message_agent none",
                .cancel => unreachable,
            };
            try std.testing.expectEqualStrings(expected, fixture.edit.?.tools.allowed.names.slice());
            try std.testing.expectEqualStrings("find_tools none", fixture.edit.?.tools.loaded.names.slice());
        }
    };
}

test "Chat info distinguishes empty allowed intent from an MCP tool named none" {
    for ([_]bool{ false, true }) |singleton| {
        var fixture: Fixture = .{};
        fixture.init();
        fixture.session.tools = try .of(if (singleton) &.{"none"} else &.{});
        var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
        page.refresh();
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        _ = try page.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 140, .height = 30 }, .cell_size = .{} });
        try std.testing.expectEqualStrings(if (singleton) "none" else "no tools", page.fields[2].value);
    }
}

test "Chat info explains invalid loaded membership on the allowed tools row" {
    var fixture: Fixture = .{};
    fixture.init();
    fixture.session.tools = try .of(&.{"bash"});
    fixture.session.loaded_tools = try .of(&.{"web_search"});
    var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
    page.refresh();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    page.panel.cursor.selected = 2;
    try press(&page, &ctx, vaxis.Key.enter);
    try press(&page, &ctx, vaxis.Key.enter);
    try std.testing.expectEqualStrings(" · loaded tools aren't allowed", page.rows.notes[2].?);
    try std.testing.expect(fixture.edit == null);
}

test "SUI-4 Chat info tools rejection reopens saved intent and accepts retry at both widths" {
    const cases = [_]struct {
        allowed: []const []const u8,
        loaded: []const []const u8,
        tool: tools.BuiltInTool,
        rejected_allowed: []const u8,
        rejected_loaded: []const u8,
        saved_allowed: []const u8,
        saved_loaded: []const u8,
    }{
        .{ .allowed = &.{ "bash", "find_tools", "lookup" }, .loaded = &.{ "bash", "find_tools" }, .tool = .find_tools, .rejected_allowed = "bash lookup", .rejected_loaded = "bash", .saved_allowed = "bash find_tools lookup", .saved_loaded = "bash find_tools" },
        .{ .allowed = &.{"bash"}, .loaded = &.{"bash"}, .tool = .message_agent, .rejected_allowed = "bash message_agent", .rejected_loaded = "bash", .saved_allowed = "bash", .saved_loaded = "bash" },
        .{ .allowed = &.{}, .loaded = &.{}, .tool = .bash, .rejected_allowed = "bash", .rejected_loaded = "", .saved_allowed = "", .saved_loaded = "" },
    };
    for ([_]u16{ 140, 46 }) |width| for (cases) |case| {
        var fixture: Fixture = .{};
        fixture.init();
        fixture.session.tools = try .of(case.allowed);
        fixture.session.loaded_tools = try .of(case.loaded);
        var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
        page.refresh();
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        _ = try dump(&page, arena.allocator(), width, 30);
        page.panel.cursor.selected = 2;
        try press(&page, &ctx, vaxis.Key.enter);
        try moveToTool(&page, &ctx, case.tool);
        try press(&page, &ctx, ' ');
        try press(&page, &ctx, vaxis.Key.enter);
        try std.testing.expectEqual(@as(usize, 1), fixture.save_calls);
        try std.testing.expectEqualStrings(case.rejected_allowed, fixture.edit.?.tools.allowed.names.slice());
        try std.testing.expectEqualStrings(case.rejected_loaded, fixture.edit.?.tools.loaded.names.slice());
        try std.testing.expectEqual(@as(?usize, 2), page.rows.saving);
        fixture.state_value = .failed;
        try tick(&page, &fixture, &ctx);
        try std.testing.expectEqual(@as(?usize, null), page.rows.saving);
        try std.testing.expectEqual(@as(usize, 2), page.panel.cursor.selected);
        try std.testing.expectEqualStrings(" · couldn't save", page.rows.notes[2].?);
        const failed = try dump(&page, arena.allocator(), width, 30);
        try std.testing.expect(std.mem.indexOf(u8, failed, "couldn't save") != null);
        try press(&page, &ctx, vaxis.Key.enter);
        try std.testing.expect(page.hasChoice());
        try std.testing.expectEqualStrings(case.saved_allowed, page.read.session.tools.names.slice());
        try std.testing.expectEqualStrings(case.saved_loaded, page.read.session.loaded_tools.names.slice());
        const saved_selection = fixture.session.builtInTools();
        for (std.enums.values(tools.BuiltInTool)) |tool| {
            try std.testing.expectEqual(saved_selection.contains(tool), page.editing.chosen().?.contains(tool));
        }
        try press(&page, &ctx, vaxis.Key.enter);
        try std.testing.expectEqual(@as(usize, 2), fixture.save_calls);
        try std.testing.expectEqualStrings(case.saved_allowed, fixture.edit.?.tools.allowed.names.slice());
        try std.testing.expectEqualStrings(case.saved_loaded, fixture.edit.?.tools.loaded.names.slice());
        fixture.state_value = .saved;
        try tick(&page, &fixture, &ctx);
        try std.testing.expectEqual(@as(?usize, null), page.rows.saving);
        try std.testing.expectEqual(@as(?[]const u8, null), page.rows.notes[2]);
    };
}

test "Chat info saves nothing while it reads, draws, ticks and opens then cancels the tools checklist of any tool profile" {
    const profiles = [_]struct { allowed: []const []const u8, loaded: []const []const u8 }{
        .{ .allowed = &.{}, .loaded = &.{} },
        .{ .allowed = &.{"bash"}, .loaded = &.{"bash"} },
        .{ .allowed = &.{ "bash", "web_search" }, .loaded = &.{ "bash", "web_search" } },
        .{ .allowed = &.{ "bash", "find_tools" }, .loaded = &.{"find_tools"} },
    };
    for ([_]u16{ 140, 46 }) |width| for (profiles) |profile| {
        var fixture: Fixture = .{};
        fixture.init();
        fixture.session.permission = .ask;
        fixture.session.tools = try .of(profile.allowed);
        fixture.session.loaded_tools = try .of(profile.loaded);
        var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
        page.refresh();
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        for (0..3) |_| {
            try tick(&page, &fixture, &ctx);
            _ = try dump(&page, arena.allocator(), width, 30);
        }
        page.panel.cursor.selected = 2;
        try press(&page, &ctx, vaxis.Key.enter);
        try std.testing.expect(page.hasChoice());
        try press(&page, &ctx, vaxis.Key.escape);
        try tick(&page, &fixture, &ctx);
        try std.testing.expect(!page.hasChoice());
        try std.testing.expectEqual(@as(usize, 0), fixture.save_calls);
        try std.testing.expect(fixture.edit == null);
    };
}

test "SUI-4 Chat info saves explicit empty restricted and singleton MCP tools" {
    const cases = [_]struct { allowed: []const []const u8, loaded: []const []const u8, remove_bash: bool, expected: []const u8 }{
        .{ .allowed = &.{}, .loaded = &.{}, .remove_bash = false, .expected = "" },
        .{ .allowed = &.{"bash"}, .loaded = &.{"bash"}, .remove_bash = false, .expected = "bash" },
        .{ .allowed = &.{ "bash", "none" }, .loaded = &.{ "bash", "none" }, .remove_bash = true, .expected = "none" },
    };
    for ([_]u16{ 140, 46 }) |width| for (cases) |case| {
        var fixture: Fixture = .{};
        fixture.init();
        fixture.session.tools = try .of(case.allowed);
        fixture.session.loaded_tools = try .of(case.loaded);
        var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
        page.refresh();
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        _ = try dump(&page, arena.allocator(), width, 30);
        page.panel.cursor.selected = 2;
        try press(&page, &ctx, vaxis.Key.enter);
        if (case.remove_bash) try press(&page, &ctx, ' ');
        try press(&page, &ctx, vaxis.Key.enter);
        try std.testing.expectEqual(@as(usize, 1), fixture.save_calls);
        try std.testing.expectEqualStrings(case.expected, fixture.edit.?.tools.allowed.names.slice());
        try std.testing.expectEqualStrings(case.expected, fixture.edit.?.tools.loaded.names.slice());
    };
}

test "SUI-4 Chat info permission wording follows mode across tool sets" {
    const sets = [_][]const []const u8{ &.{}, &.{"bash"}, &.{"web_search"}, &.{ "bash", "web_search" } };
    for ([_]u16{ 140, 46 }) |width| for ([_]@FieldType(status.Session, "permission"){ .ask, .bypass }) |mode| for (sets) |set| {
        var fixture: Fixture = .{};
        fixture.init();
        fixture.session.permission = mode;
        fixture.session.tools = try .of(set);
        fixture.session.loaded_tools = try .of(set);
        var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
        page.refresh();
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const text = try dump(&page, arena.allocator(), width, 30);
        try std.testing.expectEqualStrings(if (mode == .ask) "ask first" else "run without asking", page.fields[1].value);
        try std.testing.expect(std.mem.indexOf(u8, text, "Permissions") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, if (mode == .ask) "ask first" else "run without asking") != null);
        if (mode == .ask) try std.testing.expect(std.mem.indexOf(u8, text, "without asking") == null);
        try std.testing.expect(std.mem.indexOf(u8, text, "Bash runs without") == null);
        try std.testing.expect(std.mem.indexOf(u8, text, "Bash commands can run without asking you") == null);
    };
}

test "SUI-181 Chat info skips the connection choice for an admitted Session" {
    var fixture: Fixture = .{};
    fixture.init();
    var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
    page.refresh();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    const text = try dump(&page, arena.allocator(), 99, 20);
    try std.testing.expect(std.mem.indexOf(u8, text, "Connection") == null);
    page.panel.cursor.selected = model_row;
    try press(&page, &ctx, vaxis.Key.down);
    try std.testing.expectEqual(rename_row, page.panel.cursor.selected);
    try std.testing.expectEqual(@as(usize, 0), fixture.save_calls);
}

test "Chat info selects the original connection behind each ChatGPT method and named account" {
    const Choose = struct {
        fn save(raw: *anyopaque, edit: DraftEdit) !void {
            const fixture: *Fixture = @ptrCast(@alignCast(raw));
            fixture.session.provider = edit.connection;
            fixture.save_calls += 1;
        }
    };
    const names = [_]connection.Name{ provider_route.nameOf(.chatgpt), provider_route.nameOf(.codex), connection.Name.parse("work").? };
    for ([_]u16{ 46, 99 }) |width| for (names, 0..) |name, index| {
        var fixture: Fixture = .{};
        fixture.init();
        var page: Self = .{ .backend = fixture.backend(), .props = fixture.props() };
        page.backend.choose_draft = Choose.save;
        page.props.draft = .{ .connection = names[0], .model = "model", .effort = null, .served = .of(&names) };
        page.refresh();
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        _ = try dump(&page, arena.allocator(), width, 20);
        page.panel.cursor.selected = account_row;
        try press(&page, &ctx, vaxis.Key.enter);
        const shown = try dump(&page, arena.allocator(), width, 20);
        for (&names) |*item| try std.testing.expect(std.mem.indexOf(u8, shown, connection_display.title(item)) != null);
        for (0..index) |_| try press(&page, &ctx, vaxis.Key.down);
        try press(&page, &ctx, vaxis.Key.enter);
        try std.testing.expectEqual(1, fixture.save_calls);
        try std.testing.expect(fixture.session.provider.eql(name));
    };
}
