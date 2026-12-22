const std = @import("std");
const glyphs = @import("widgets/glyphs.zig");
const text_cut = @import("text_cut.zig");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const Panel = @import("widgets/Panel.zig");
const Editor = @import("DraftEditor.zig");
const panel_editor = @import("panel_editor.zig");
const line = vxfw.cell_line;
const connection = @import("connection.zig");
const catalog = @import("model_catalog.zig");
const host = @import("host_start.zig");
const Bounded = @import("bounded.zig").Bounded;
const endpoint_bytes = @import("endpoint_value.zig").max_endpoint_bytes;
const Failure = @import("start_report.zig").Failure;
const form_core = @import("connection_form.zig");
const Request = @import("connection_edit_job.zig").Request;
const Self = @This();

pub const Backend = struct {
    context: *anyopaque,
    submit: *const fn (*anyopaque, *Request) anyerror!void,
    cancel: *const fn (*anyopaque) void,
    free: *const fn (*anyopaque, connection.Name) bool,
    check: ?struct {
        submit: *const fn (*anyopaque, *Request) anyerror!void,
        cancel: *const fn (*anyopaque) void,
    } = null,
};

pub const Look = struct { style: Panel.Style = .{}, unicode: bool = true };

const Field = form_core.Field;
const Authentication = form_core.Authentication;
const RequestFormat = form_core.RequestFormat;
const Action = enum { save, check, ask_removal, cancel_removal, remove };
const Submission = enum { save, check };

form: form_core.State,
gpa: std.mem.Allocator,
backend: Backend,
look: Look,
panel: Panel = .{},
fields: [std.enums.values(Field).len]Panel.Field = undefined,
action_words: [3][]const u8 = undefined,
drawn_actions: ?[]const Action = null,
opening_key: bool = false,
label_bank: [connection.max_label_bytes]u8 = undefined,
url_bank: [endpoint_bytes]u8 = undefined,
catalog_bank: [catalog.max_provider_bytes]u8 = undefined,
source_bank: [connection.max_document_bytes]u8 = undefined,
label: Editor = undefined,
url: Editor = undefined,
catalog_provider: Editor = undefined,
source: Editor = undefined,
label_kept_outside_editor: bool = false,
before_removal: ?form_core.State = null,
issue: ?[]const u8 = null,
failure: ?Failure = null,

pub fn create(gpa: std.mem.Allocator, screen: form_core.Screen, backend: Backend, look: Look) !*Self {
    const self = try gpa.create(Self);
    errdefer self.destroy(gpa);
    self.* = .{ .form = .opened(screen), .gpa = gpa, .backend = backend, .look = look };
    self.label = .initLocked(&self.label_bank, .pastes_only);
    self.url = .initLocked(&self.url_bank, .pastes_only);
    self.catalog_provider = .initLocked(&self.catalog_bank, .pastes_only);
    self.wipeSource();
    if (screen == .anthropic) {
        self.panel.place(@backingInt(Field.source));
        self.opening_key = true;
    }
    if (self.form.screen.target()) |target| {
        self.panel.place(if (screen == .remove) self.fields.len else @backingInt(Field.label));
        if (screen == .edit) {
            const label = target.label.slice();
            self.label_kept_outside_editor = self.label.set(label, label.len) != null;
        }
    }
    if (screen == .edit) {
        const url = self.form.screen.edit.base_url.slice();
        if (self.url.set(url, url.len) != null) return error.InvalidConnectionUrl;
        const provider = self.form.screen.edit.catalog_provider.slice();
        if (self.catalog_provider.set(provider, provider.len) != null) return error.InvalidCatalogProvider;
    }
    return self;
}

pub fn destroy(self: *Self, gpa: std.mem.Allocator) void {
    self.updateCheck(.invalidate);
    self.wipeSource();
    gpa.destroy(self);
}

pub fn reject(self: *Self, failure: Failure) void {
    self.issue = null;
    self.failure = failure;
    self.form.submitted = false;
}

pub fn checked(self: *Self, words: ?[]const u8) void {
    self.updateCheck(.{ .answered = words });
}

fn updateCheck(self: *Self, change: form_core.CheckEvent) void {
    if (self.form.updateCheck(change)) self.backend.check.?.cancel(self.backend.context);
}

pub fn widget(self: *Self) vxfw.Widget {
    return .{ .userdata = self, .eventHandler = event, .drawFn = draw };
}

fn wipeSource(self: *Self) void {
    std.crypto.secureZero(u8, &self.source_bank);
    std.crypto.secureZero(u8, std.mem.asBytes(&self.source));
    self.source = .initLocked(&self.source_bank, .pastes_only);
}

fn editor(self: *Self, field: Field) ?*Editor {
    if (self.form.submitted or self.form.screen == .remove) return null;
    if (self.form.screen == .anthropic and field != .source) return null;
    return switch (field) {
        .label => &self.label,
        .url => &self.url,
        .catalog_provider => &self.catalog_provider,
        .authentication, .format => null,
        .source => if (self.form.authentication.sourceLabel() != null) &self.source else null,
    };
}

fn activeEditor(self: *Self) ?Field {
    const selected = self.panel.selectedIndex();
    if (self.panel.choosing() or selected >= self.fields.len) return null;
    const field: Field = @fromBackingInt(@intCast(selected));
    return if (self.editor(field) != null) field else null;
}

fn edit(self: *Self, field: Field, input: vxfw.Event, pasting: bool) Editor.KeyOutcome {
    const field_editor = self.editor(field).?;
    const edits = field_editor.edits;
    const change = panel_editor.event(field_editor, input, pasting, &self.issue);
    if (field_editor.edits != edits) self.updateCheck(.invalidate);
    switch (change) {
        .redraw, .append => self.failure = null,
        else => {},
    }
    return change;
}

pub fn back(self: *Self) void {
    if (self.form.submitted or self.form.paste != .idle) return;
    if (self.panel.choosing()) return self.panel.closeChoice();
    const form = self.before_removal orelse return self.cancel();
    self.before_removal = null;
    self.replaceForm(form);
    self.panel.place(self.fields.len + self.offeredActions().len - 1);
}

fn cancel(self: *Self) void {
    self.updateCheck(.invalidate);
    self.wipeSource();
    self.backend.cancel(self.backend.context);
}

fn event(raw: *anyopaque, ctx: *vxfw.EventContext, input: vxfw.Event) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (input == .mouse_enter or input == .mouse_leave) return self.panel.widget().handleEvent(ctx, input);
    if (self.form.screen == .anthropic and self.form.paste != .discard) {
        const focused = (self.opening_key or self.drawn_actions != null) and self.activeEditor() == .source;
        const paste = panel_editor.KeyPaste.check(input, self.form.paste == .field, focused, &self.issue);
        if (paste == .cancel) {
            self.updateCheck(.invalidate);
            self.wipeSource();
        }
        if (paste != .proceed) {
            self.form.paste = .discard;
            ctx.redraw = true;
        }
    }
    switch (input) {
        .tick => return,
        .paste_start => {
            if (self.form.paste == .idle) {
                const field = if (self.opening_key or self.drawn_actions != null) self.activeEditor() else null;
                self.form.paste = if (field) |active| .{ .field = active } else .discard;
                if (self.form.paste == .field) _ = self.edit(self.form.paste.field, input, true);
            }
            return ctx.consumeEvent();
        },
        .paste_end, .focus_out => {
            if (self.form.paste == .field) _ = self.edit(self.form.paste.field, input, false);
            if (input == .paste_end) self.form.paste = .idle else if (self.form.paste != .idle) self.form.paste = .discard;
            return ctx.consumeAndRedraw();
        },
        else => {},
    }
    if (self.form.paste != .idle) {
        if (input == .key_press and self.form.paste == .field) _ = self.edit(self.form.paste.field, input, true);
        return ctx.consumeAndRedraw();
    }
    if (self.form.submitted) return ctx.consumeEvent();
    if (input == .key_press and (input.key_press.matchExact(vaxis.Key.escape, .{}) or input.key_press.matchExact('g', .{ .ctrl = true }))) {
        self.back();
        return ctx.consumeAndRedraw();
    }
    if (self.drawn_actions == null) {
        if (self.opening_key and input == .key_press and @import("keypress.zig").classify(input.key_press) == .text) {
            _ = self.edit(.source, input, false);
        }
        return ctx.consumeAndRedraw();
    }
    if (input == .key_press) {
        const key = input.key_press;
        if (key.matchExact(vaxis.Key.tab, .{}) or key.matchExact(vaxis.Key.tab, .{ .shift = true })) {
            return self.move(ctx, key.mods.shift);
        }
        if (self.activeEditor()) |field| {
            if (key.matchExact(vaxis.Key.enter, .{})) {
                if (self.edit(field, input, false) == .submit) return self.move(ctx, false);
                return ctx.consumeAndRedraw();
            }
            if (!Panel.takesKey(key)) {
                _ = self.edit(field, input, false);
                return ctx.consumeAndRedraw();
            }
        }
        if (key.matches(vaxis.Key.enter, .{})) {
            const choosing = self.panel.choosing();
            const index = self.panel.cursorRow();
            for (self.panel.targets) |target| {
                if (target.index == index and target.choice == choosing) break;
            } else return ctx.consumeEvent();
        }
    }
    try self.panel.widget().handleEvent(ctx, input);
    if (input == .key_press) ctx.consumeEvent();
}

fn move(self: *Self, ctx: *vxfw.EventContext, reverse: bool) !void {
    try self.panel.widget().handleEvent(ctx, .{ .key_press = .{ .codepoint = if (reverse) vaxis.Key.up else vaxis.Key.down } });
}

fn activate(raw: *anyopaque, _: *vxfw.EventContext, index: usize) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (index == @backingInt(Field.authentication)) {
        const first: usize = if (self.form.screen == .add) 1 else 0;
        self.panel.openChoice(Authentication.labels[first..], @backingInt(self.form.authentication) - first);
    } else if (index == @backingInt(Field.format)) {
        const format = self.form.format orelse return;
        const choices = self.form.choices();
        self.panel.openChoice(choices.labels, choices.at(format));
    } else if (index >= self.fields.len) {
        switch (self.drawn_actions.?[index - self.fields.len]) {
            .save, .remove => try self.perform(.save),
            .check => try self.perform(.check),
            .ask_removal => self.confirmRemoval(),
            .cancel_removal => self.back(),
        }
    }
}

fn pick(raw: *anyopaque, _: *vxfw.EventContext, field: usize, index: usize) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (field == @backingInt(Field.format)) {
        const current = self.form.format orelse return;
        const format = self.form.choices().formats[index];
        if (current == format) return;
        self.updateCheck(.invalidate);
        self.form.format = format;
        self.issue = null;
        self.failure = null;
        return;
    }
    const mode: Authentication = @fromBackingInt(@intCast(index + @as(usize, if (self.form.screen == .add) 1 else 0)));
    if (mode != self.form.authentication) {
        self.updateCheck(.invalidate);
        self.wipeSource();
        self.form.authentication = mode;
        self.fields[@backingInt(Field.source)].selectable = mode.sourceLabel() != null;
        self.issue = null;
        self.failure = null;
    }
}

fn confirmRemoval(self: *Self) void {
    const target = self.form.screen.edit.target;
    self.updateCheck(.invalidate);
    self.before_removal = self.form;
    self.replaceForm(.opened(.{ .remove = target }));
    self.panel.place(self.fields.len);
}

fn replaceForm(self: *Self, form: form_core.State) void {
    self.drawn_actions = null;
    self.form = form;
    self.issue = null;
    self.failure = null;
}

fn perform(self: *Self, action: Submission) !void {
    if (action == .check and self.form.check == .pending) return;
    if (self.form.screen != .remove) for (std.enums.values(Field)) |field| {
        const input = self.editor(field) orelse continue;
        if (input.rejected != null) {
            self.panel.select(@backingInt(field));
            self.issue = "Review the refused input.";
            return;
        }
    };
    const name = if (self.form.screen.target()) |target| target.name else connection.Name.fromLabel(self.labelValue(), self.backend, freeName) orelse {
        if (self.form.screen == .anthropic) {
            self.issue = "No available Anthropic connection name.";
            return;
        }
        self.panel.select(@backingInt(Field.label));
        self.issue = "Give the connection a name with a letter from a to z.";
        return;
    };
    const text = self.source.text();
    const credential: ?host.CredentialEdit = switch (self.form.authentication) {
        .keep => null,
        .keyless => .keyless,
        .pasted_key => .{ .pasted_key = @import("api_key.zig").trimNewline(text) },
        .file => .{ .file = text },
        .environment => .{ .environment = text },
        .command => .{ .command = text },
    };
    const label = self.labelValue();
    const url = self.url.text();
    const provider = self.catalog_provider.text();
    if (self.form.screen != .remove and provider.len != 0 and !catalog.Key.validProvider(provider)) {
        self.panel.select(@backingInt(Field.catalog_provider));
        self.issue = "Enter a models.dev ID in visible ASCII without spaces, or leave it blank.";
        return;
    }
    const change: host.ConnectionChange = switch (self.form.screen) {
        .anthropic => blk: {
            const key = credential.?.pasted_key;
            if (!@import("api_key.zig").valid(key)) {
                self.panel.select(@backingInt(Field.source));
                self.issue = "Enter a valid Anthropic API key.";
                return;
            }
            break :blk .{ .anthropic = key };
        },
        .add => .{ .add = .{
            .label = label,
            .base_url = url,
            .credential = credential.?,
            .dialect = self.form.dialectChange().?,
            .catalog_provider = if (provider.len != 0) provider else null,
        } },
        .edit => |saved| .{ .edit = .{ .expected = saved.target.revision, .patch = .{
            .label = if (saved.target.label.eql(label)) null else label,
            .base_url = if (saved.base_url.eql(url)) null else url,
            .catalog_provider = if (saved.catalog_provider.eql(provider)) .keep else if (provider.len == 0) .clear else .{ .set = provider },
            .credential = credential,
            .dialect = self.form.dialectChange(),
        } } },
        .remove => |target| .{ .remove = target.revision },
    };
    self.updateCheck(.invalidate);
    self.issue = null;
    self.failure = null;
    switch (action) {
        .check => {
            const start_check = self.backend.check orelse return;
            const request = Request.capture(self.gpa, name, change) catch {
                self.updateCheck(.failed_to_submit);
                return;
            };
            start_check.submit(self.backend.context, request) catch {
                request.destroy(self.gpa);
                self.updateCheck(.failed_to_submit);
                return;
            };
            self.updateCheck(.submitted);
        },
        .save => {
            const request = try Request.capture(self.gpa, name, change);
            errdefer request.destroy(self.gpa);
            try self.backend.submit(self.backend.context, request);
            self.form.submitted = true;
            if (self.form.screen != .remove) self.wipeSource();
        },
    }
}

fn labelValue(self: *const Self) []const u8 {
    if (self.form.screen == .anthropic) return "Anthropic";
    const edited = self.label.text();
    if (self.form.screen == .remove or (self.label_kept_outside_editor and edited.len == 0)) return self.form.screen.target().?.label.slice();
    return edited;
}

fn view(ctx: vxfw.DrawContext, input: *const Editor, masked: bool, focused: bool, width: u16, unicode: bool) !line.Viewport {
    if (width == 0) return .{ .text = "", .caret = 0 };
    if (!masked) {
        const text = input.text();
        if (focused) return line.viewport(ctx, text, input.cursor(), width, .codepoint);
        return .{ .text = try text_cut.fit(text, width, .head, .of(unicode), ctx.widthMethod()).text(ctx.arena), .caret = 0 };
    }
    const caret: u16 = @intCast(@min(input.cursor(), width - 1));
    const start = input.cursor() - caret;
    const mask = try ctx.arena.alloc(u8, @min(width, input.text().len - start));
    @memset(mask, '*');
    return .{ .text = mask, .caret = caret };
}

fn freeName(backend: Backend, name: connection.Name) bool {
    return backend.free(backend.context, name);
}

fn requestPreview(self: *const Self, ctx: vxfw.DrawContext) std.mem.Allocator.Error!?[]const u8 {
    const path = switch (self.form.screen) {
        .add => (self.form.format orelse return null).family().defaultPath(),
        .edit => if (self.form.screen.edit.request_path) |*path| path.slice() else return null,
        .anthropic, .remove => return null,
    };
    const keyless = switch (self.form.authentication) {
        .keyless => true,
        .keep => self.form.screen.edit.keyless,
        else => false,
    };
    var buffer: [endpoint_bytes]u8 = undefined;
    const request = connection.previewRequestUrl(&buffer, self.url.text(), path, keyless) orelse return null;
    const prefix = "Request URL: ";
    const width = Panel.valueEnd(ctx.max.size().width) -| 3;
    if (width <= prefix.len) return null;
    const limit: u16 = @intCast(@min(@as(usize, width) * 2 - prefix.len, std.math.maxInt(u16)));
    const shown = text_cut.fit(request, limit, .tail, .of(self.look.unicode), ctx.widthMethod());
    return try std.fmt.allocPrint(ctx.arena, "{s}{s}{s}", .{ prefix, shown.mark, shown.kept });
}

fn offeredActions(self: *const Self) []const Action {
    if (self.form.submitted) return &.{};
    const with_check = self.backend.check != null;
    return switch (self.form.screen) {
        .add, .anthropic => if (with_check) &.{ .save, .check } else &.{.save},
        .edit => if (with_check) &.{ .save, .check, .ask_removal } else &.{ .save, .ask_removal },
        .remove => &.{ .cancel_removal, .remove },
    };
}

fn actionWord(self: *const Self, action: Action) []const u8 {
    return switch (action) {
        .save => if (self.form.screen.target() == null) "Save connection" else "Save changes",
        .check => if (self.form.check == .pending) "Testing…" else "Test connection",
        .ask_removal => "Remove",
        .cancel_removal => "Cancel",
        .remove => "Remove connection",
    };
}

fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *Self = @ptrCast(@alignCast(raw));
    self.opening_key = false;
    self.drawn_actions = null;
    const width = Panel.valueWidth(ctx.max.size().width);
    const removing = self.form.screen == .remove;
    const preset = self.form.screen == .anthropic;
    const configurable = !removing and !preset;
    const source_label = self.form.authentication.sourceLabel();
    self.fields = .{
        .{ .label = "Name", .value = self.labelValue(), .selectable = !removing, .visible = !preset },
        if (preset) .{ .label = "Destination", .value = @import("provider_name.zig").anthropic_host, .selectable = false } else .{ .label = "Base URL", .value = self.url.text(), .visible = !removing },
        .{ .label = "Authentication", .value = Authentication.labels[@backingInt(self.form.authentication)], .visible = configurable },
        .{ .label = source_label orelse "Key source", .value = "", .visible = !removing, .selectable = source_label != null, .quiet = source_label == null },
        .{ .label = "Request format", .value = if (self.form.format) |format| RequestFormat.labels[@backingInt(format)] else "Per model (read-only)", .visible = configurable, .selectable = self.form.format != null },
        .{ .label = "Model catalog", .value = self.catalog_provider.text(), .visible = configurable },
    };
    var caret: ?struct { field: usize, col: u16 } = null;
    const active = self.activeEditor();
    for (std.enums.values(Field), &self.fields) |field, *row| {
        if (self.form.submitted) row.selectable = false;
        if (self.editor(field)) |input| {
            row.reserve = width;
            const shown = try view(ctx, input, field == .source and self.form.authentication.masked(), active == field, width, self.look.unicode);
            if (field != .label or !self.label_kept_outside_editor or input.text().len != 0) row.value = shown.text;
            if (active == field and width > 0) caret = .{ .field = @backingInt(field), .col = Panel.value_column + shown.caret };
        }
    }
    const status: ?[]const u8 = if (self.form.submitted) glyphs.text(self.look.unicode, "Saving to Host settings…") else self.issue orelse if (self.failure) |*failure|
        failure.message.slice()
    else if (removing) @as(?[]const u8, "Chats stay readable. The Host restarts to stop serving it.") else switch (self.form.check) {
        .idle => if (active == .catalog_provider) "Optional models.dev provider ID" else try self.requestPreview(ctx),
        .pending => "Testing connection…",
        .finished => |message| message,
    };
    const offered = self.offeredActions();
    const actions = self.action_words[0..offered.len];
    for (offered, actions) |action, *word| word.* = self.actionWord(action);
    const offers_remove = offered.len != 0 and offered[offered.len - 1] == .ask_removal;
    var action_width: usize = 3 + 5 * (actions.len -| 1) + if (offers_remove) @as(usize, 5) else 0;
    for (actions) |action| action_width += try Panel.displayWidth(ctx, action, self.look.unicode);
    const first_choice: usize = if (self.form.screen == .add) 1 else 0;
    self.panel.present(.{
        .title = self.title(),
        .show_title = false,
        .status = status orelse "",
        .overlay_choices = true,
        .reserve_rows = if (!configurable) 0 else @intCast(3 + Authentication.labels.len - first_choice + 1),
        .action_gap = 1,
        .top_rule = false,
        .unicode = self.look.unicode,
        .style = self.look.style,
        .fields = &self.fields,
        .actions = actions,
        .stacked_actions = actions.len >= 3 and action_width > ctx.max.size().width,
        .apart_last_action = offers_remove,
        .userdata = self,
        .on_activate = activate,
        .on_pick = pick,
    });
    var surface = try self.panel.widget().draw(ctx);
    if (surface.size.width != 0 and surface.size.height != 0) self.drawn_actions = offered;
    surface.widget = self.widget();
    if (caret) |position| if (self.panel.fieldRow(position.field)) |row| {
        surface.cursor = .{ .row = row, .col = position.col };
    };
    return surface;
}

pub fn title(self: *const Self) []const u8 {
    return switch (self.form.screen) {
        .add => "Add custom endpoint",
        .anthropic => "Add Anthropic",
        .edit => "Edit connection",
        .remove => "Remove connection?",
    };
}

const TestDriver = struct {
    editor: *Self,
    arena: std.heap.ArenaAllocator,

    fn init(screen: form_core.Screen, fixture: *TestBackend) !TestDriver {
        return .{
            .editor = try create(std.testing.allocator, screen, .{ .context = fixture, .submit = TestBackend.submit, .cancel = TestBackend.cancel, .free = TestBackend.free }, .{}),
            .arena = .init(std.testing.allocator),
        };
    }

    fn deinit(self: *TestDriver) void {
        self.editor.destroy(std.testing.allocator);
        self.arena.deinit();
    }

    fn frame(self: *TestDriver, width: u16, height: u16) !vxfw.Surface {
        _ = self.arena.reset(.retain_capacity);
        const a = self.arena.allocator();
        return self.editor.widget().draw(.{ .arena = a, .cell_arena = a, .min = .{}, .max = .{ .width = width, .height = height }, .cell_size = .{} });
    }

    fn send(self: *TestDriver, input: vxfw.Event) !void {
        var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = self.arena.allocator(), .cmds = .empty };
        try self.editor.widget().handleEvent(&events, input);
    }

    fn key(self: *TestDriver, codepoint: u21) !void {
        try self.send(.{ .key_press = .{ .codepoint = codepoint } });
        _ = try self.frame(46, 30);
    }

    fn paste(self: *TestDriver, bytes: []const u8) !void {
        try self.send(.paste_start);
        try self.send(.{ .key_press = .{ .codepoint = 'x', .text = bytes } });
        try self.send(.paste_end);
        _ = try self.frame(46, 30);
    }

    fn previewDraws(self: *TestDriver, width: u16, request: []const u8) !bool {
        const surface = try self.frame(width, 30);
        var text: std.Io.Writer.Allocating = .init(self.arena.allocator());
        for (0..surface.size.height) |row_index| {
            var cells: std.Io.Writer.Allocating = .init(self.arena.allocator());
            for (3..surface.size.width) |col| try cells.writer.writeAll(surface.readCell(@intCast(col), @intCast(row_index)).char.grapheme);
            try text.writer.writeAll(std.mem.trimEnd(u8, cells.written(), " "));
        }
        return std.mem.indexOf(u8, text.written(), request) != null;
    }

    fn row(self: *TestDriver, label: []const u8) !void {
        const surface = try self.frame(46, 30);
        try self.send(try clickOn(surface, label));
        _ = try self.frame(46, 30);
    }

    fn clickOn(surface: vxfw.Surface, label: []const u8) !vxfw.Event {
        for (0..surface.size.height) |y| {
            var buffer: [140]u8 = @splat(' ');
            const line_bytes = buffer[0..surface.size.width];
            for (line_bytes, 0..) |*byte, x| {
                const grapheme = surface.readCell(@intCast(x), @intCast(y)).char.grapheme;
                if (grapheme.len == 1) byte.* = grapheme[0];
            }
            if (std.mem.indexOf(u8, line_bytes, label)) |x| {
                return .{ .mouse = .{ .row = @intCast(y), .col = @intCast(x), .button = .left, .type = .press, .mods = .{} } };
            }
        }
        return error.ControlNotDrawn;
    }
};

const TestBackend = struct {
    want_name: []const u8 = "edge-1",
    want: host.ConnectionChange,
    taken: []const []const u8 = &.{},
    submitted: usize = 0,
    cancelled: usize = 0,
    checks: usize = 0,
    cancelled_checks: usize = 0,
    refuse: bool = false,

    fn checkDraft(raw: *anyopaque, request: *Request) !void {
        const self: *TestBackend = @ptrCast(@alignCast(raw));
        try self.expect(request);
        request.destroy(std.testing.allocator);
        self.checks += 1;
    }

    fn cancelCheck(raw: *anyopaque) void {
        const self: *TestBackend = @ptrCast(@alignCast(raw));
        self.cancelled_checks += 1;
    }

    fn submit(raw: *anyopaque, request: *Request) !void {
        const self: *TestBackend = @ptrCast(@alignCast(raw));
        try self.expect(request);
        if (self.refuse) return error.ConnectionSettingsBusy;
        request.destroy(std.testing.allocator);
        self.submitted += 1;
    }

    fn expect(self: *const TestBackend, request: *const Request) !void {
        try std.testing.expectEqualStrings(self.want_name, request.name.slice());
        try std.testing.expectEqualDeep(self.want, request.change.?);
    }

    fn cancel(raw: *anyopaque) void {
        const self: *TestBackend = @ptrCast(@alignCast(raw));
        self.cancelled += 1;
    }

    fn free(raw: *anyopaque, name: connection.Name) bool {
        const self: *TestBackend = @ptrCast(@alignCast(raw));
        for (self.taken) |taken| if (std.mem.eql(u8, taken, name.slice())) return false;
        return true;
    }
};

fn testTarget() !form_core.Target {
    return .{ .name = connection.Name.parse("edge-1").?, .label = try .from("Gateway"), .revision = @splat(42) };
}

test "Connection editor adds each Host credential mode from a visible form, and keeps the typed credential when the save is refused" {
    const cases: []const struct { name: []const u8, input: []const u8, credential: host.CredentialEdit } = &.{
        .{ .name = "No credentials", .input = "", .credential = .keyless },
        .{ .name = "API key", .input = "example-secret-key\n", .credential = .{ .pasted_key = "example-secret-key" } },
        .{ .name = "Key file", .input = "/var/keys/gateway", .credential = .{ .file = "/var/keys/gateway" } },
        .{ .name = "Environment variable", .input = "GATEWAY_KEY", .credential = .{ .environment = "GATEWAY_KEY" } },
        .{ .name = "Command", .input = "read-gateway-key --account work", .credential = .{ .command = "read-gateway-key --account work" } },
    };
    for (cases) |case| {
        const url = if (case.credential == .keyless) "http://localhost:8700/v1" else "https://gateway.example/v1";
        var fixture: TestBackend = .{ .want_name = "gateway", .want = .{ .add = .{ .label = "Gateway", .base_url = url, .credential = case.credential, .dialect = .@"open-responses/1" } } };
        var drive = try TestDriver.init(.add, &fixture);
        defer drive.deinit();
        _ = try drive.frame(46, 30);
        try drive.paste("Gateway");
        try drive.key(vaxis.Key.enter);
        try drive.paste(url);
        try drive.key(vaxis.Key.tab);
        try drive.key(vaxis.Key.enter);
        try drive.row(case.name);
        if (case.credential != .keyless) {
            try drive.key(vaxis.Key.tab);
            try drive.paste(case.input);
        }
        if (case.credential == .pasted_key or case.credential == .command) {
            for ([_]u16{ 46, 140 }) |width| {
                const surface = try drive.frame(width, 30);
                const row = drive.editor.panel.fieldRow(@backingInt(Field.source)).?;
                try std.testing.expectEqualStrings("*", surface.readCell(Panel.value_column, row).char.grapheme);
            }
        }
        fixture.refuse = true;
        try std.testing.expectError(error.ConnectionSettingsBusy, drive.row("Save connection"));
        try std.testing.expectEqual(@as(usize, 0), fixture.submitted);
        try std.testing.expect(!drive.editor.form.submitted);
        try std.testing.expectEqualStrings(case.input, drive.editor.source.text());
        fixture.refuse = false;
        try drive.row("Save connection");
        try drive.key(vaxis.Key.enter);
        try std.testing.expectEqual(@as(usize, 1), fixture.submitted);
        try std.testing.expectEqualSlices(u8, &@as([connection.max_document_bytes]u8, @splat(0)), &drive.editor.source_bank);
    }
}

test "Connection editor saves the request format it shows: Open Responses for a new endpoint unless the person picks another" {
    for (std.enums.values(RequestFormat)) |picked| {
        var fixture: TestBackend = .{ .want_name = "gateway", .want = .{ .add = .{ .label = "Gateway", .base_url = "http://localhost:8700/v1", .credential = .keyless, .dialect = picked.dialect() } } };
        var drive = try TestDriver.init(.add, &fixture);
        defer drive.deinit();
        _ = try drive.frame(46, 30);
        try drive.paste("Gateway");
        try drive.key(vaxis.Key.tab);
        try drive.paste("http://localhost:8700/v1");
        try std.testing.expectEqual(@as(?RequestFormat, .open_responses), drive.editor.form.format);
        if (picked != .open_responses) {
            try drive.row("Open Responses");
            try drive.row(RequestFormat.labels[@backingInt(picked)]);
            try std.testing.expectEqual(@as(?RequestFormat, picked), drive.editor.form.format);
        }
        try drive.row("Save connection");
        try std.testing.expectEqual(@as(usize, 1), fixture.submitted);
    }
}

test "Connection editor saves, keeps, replaces and clears an optional models.dev provider" {
    const base_url = "http://localhost:8700/v1";
    var add_fixture: TestBackend = .{ .want_name = "gateway", .want = .{ .add = .{
        .label = "Gateway",
        .base_url = base_url,
        .credential = .keyless,
        .dialect = .@"open-responses/1",
        .catalog_provider = "wafer.ai",
    } } };
    var add = try TestDriver.init(.add, &add_fixture);
    defer add.deinit();
    _ = try add.frame(46, 30);
    try add.paste("Gateway");
    try add.key(vaxis.Key.tab);
    try add.paste(base_url);
    try add.row("Model catalog");
    try add.paste("two words");
    try add.row("Save connection");
    try std.testing.expectEqual(0, add_fixture.submitted);
    const erase: vxfw.Event = .{ .key_press = .{ .codepoint = 'u', .mods = .{ .ctrl = true } } };
    try add.send(erase);
    try add.paste("wafer.ai");
    try add.row("Save connection");
    try std.testing.expectEqual(1, add_fixture.submitted);

    const target = try testTarget();
    for ([_]host.ConnectionPatch{ .{}, .{ .catalog_provider = .clear }, .{ .catalog_provider = .{ .set = "another" } } }) |patch| {
        var fixture: TestBackend = .{ .want = .{ .edit = .{ .expected = target.revision, .patch = patch } } };
        var edit_form = try TestDriver.init(.{ .edit = .{
            .target = target,
            .base_url = try .from(base_url),
            .catalog_provider = try .from("wafer.ai"),
        } }, &fixture);
        defer edit_form.deinit();
        try std.testing.expect(try edit_form.previewDraws(46, "wafer.ai"));
        if (patch.catalog_provider != .keep) {
            try edit_form.row("Model catalog");
            try edit_form.send(erase);
            if (patch.catalog_provider == .set) try edit_form.paste("another");
        }
        try edit_form.row("Save changes");
        try std.testing.expectEqual(1, fixture.submitted);
    }
}

test "Connection editor changes a saved connection's request format only when picked, and a new pick needs a new Test" {
    const target = try testTarget();
    var fixture: TestBackend = .{ .want = .{ .edit = .{ .expected = target.revision, .patch = .{ .dialect = .@"open-responses/1" } } } };
    var drive = try TestDriver.init(.{ .edit = .{ .target = target, .base_url = try .from("https://gateway.example/v1"), .dialect = .@"openai-responses/3" } }, &fixture);
    defer drive.deinit();
    drive.editor.backend.check = .{ .submit = TestBackend.checkDraft, .cancel = TestBackend.cancelCheck };
    _ = try drive.frame(46, 30);
    try std.testing.expectEqual(@as(?RequestFormat, .openai_responses), drive.editor.form.format);
    try std.testing.expectEqual(@as(?connection.Codec, null), drive.editor.form.dialectChange());
    try drive.row("OpenAI Responses");
    try drive.row("Open Responses");
    try drive.row("Test connection");
    try std.testing.expectEqual(@as(usize, 1), fixture.checks);
    try std.testing.expect(drive.editor.form.check == .pending);
    try drive.row("Open Responses");
    try drive.row("OpenAI Responses");
    try std.testing.expectEqual(@as(usize, 1), fixture.cancelled_checks);
    try std.testing.expect(drive.editor.form.check == .idle);
    try drive.row("OpenAI Responses");
    try drive.row("Open Responses");
    try drive.row("Save changes");
    try std.testing.expectEqual(@as(usize, 1), fixture.submitted);
}

test "Connection editor shows format rules as read-only and saves other changes" {
    const target = try testTarget();
    var fixture: TestBackend = .{ .want = .{ .edit = .{ .expected = target.revision, .patch = .{ .catalog_provider = .{ .set = "example" } } } } };
    var drive = try TestDriver.init(.{ .edit = .{ .target = target, .base_url = try .from("https://gateway.example/v1") } }, &fixture);
    defer drive.deinit();
    try std.testing.expect(try drive.previewDraws(90, "Per model (read-only)"));
    try drive.row("Request format");
    try drive.row("Model catalog");
    try drive.paste("example");
    try drive.row("Save changes");
    try std.testing.expectEqual(1, fixture.submitted);
}

test "Connection editor previews the default or preserved request path while the URL changes" {
    var fixture: TestBackend = .{ .want = undefined };
    var add = try TestDriver.init(.add, &fixture);
    defer add.deinit();
    _ = try add.frame(46, 30);
    try add.key(vaxis.Key.tab);
    try add.paste("http://localhost:8700/v1/");
    try std.testing.expect(try add.previewDraws(46, "http://localhost:8700/v1/responses"));
    try add.key(vaxis.Key.tab);
    try add.key(vaxis.Key.enter);
    try add.row("API key");
    try std.testing.expect(!try add.previewDraws(140, "Request URL:"));

    var saved = try TestDriver.init(.{ .edit = .{
        .target = try testTarget(),
        .base_url = try .from("https://gateway.example/v1"),
        .request_path = try .from("/custom/respond"),
    } }, &fixture);
    defer saved.deinit();
    try std.testing.expect(try saved.previewDraws(46, "https://gateway.example/v1/custom/respond"));
    try saved.key(vaxis.Key.tab);
    try saved.send(.{ .key_press = .{ .codepoint = 'u', .mods = .{ .ctrl = true } } });
    try saved.paste("https://other.example/edge/");
    try std.testing.expect(try saved.previewDraws(140, "https://other.example/edge/custom/respond"));
    try std.testing.expectEqual(@as(usize, 0), fixture.submitted);
}

test "Connection editor tabs to a newly selected key source before redraw" {
    const target = try testTarget();
    var fixture: TestBackend = .{ .want = .{ .edit = .{ .expected = target.revision, .patch = .{
        .credential = .{ .pasted_key = "example-secret-key" },
    } } } };
    var drive = try TestDriver.init(.{ .edit = .{ .target = target, .base_url = try .from("https://gateway.example/v1") } }, &fixture);
    defer drive.deinit();
    _ = try drive.frame(46, 30);
    for ([_]u21{ vaxis.Key.tab, vaxis.Key.tab, vaxis.Key.enter, vaxis.Key.down, vaxis.Key.down }) |key| try drive.key(key);
    try drive.send(.{ .key_press = .{ .codepoint = vaxis.Key.enter } });
    try drive.send(.{ .key_press = .{ .codepoint = vaxis.Key.tab } });
    try drive.paste("example-secret-key");
    try drive.row("Save changes");
    try std.testing.expectEqual(@as(usize, 1), fixture.submitted);
}

test "Connection editor edits one drawn revision, preserving an unchanged endpoint and credential" {
    const target = try testTarget();
    var fixture: TestBackend = .{ .want = .{ .edit = .{ .expected = target.revision, .patch = .{ .label = "Gateway 2" } } } };
    var drive = try TestDriver.init(.{ .edit = .{ .target = target, .base_url = try .from("https://gateway.example/v1") } }, &fixture);
    defer drive.deinit();
    _ = try drive.frame(46, 30);
    try drive.paste(" 2");
    _ = try drive.frame(1, 1);
    try drive.row("Save changes");
    try std.testing.expectEqual(@as(usize, 1), fixture.submitted);
}

test "Connection editor truncates an unfocused URL from the end" {
    const target = try testTarget();
    const url = "http://localhost:8800/v1/long-prefix-example";
    var fixture: TestBackend = .{ .want = .{ .edit = .{ .expected = target.revision, .patch = .{} } } };
    var drive = try TestDriver.init(.{ .edit = .{ .target = target, .base_url = try .from(url) } }, &fixture);
    defer drive.deinit();
    const width = comptime Panel.valueWidth(46);
    for ([_]u16{ 46, 140 }) |columns| {
        const surface = try drive.frame(columns, 30);
        const row = drive.editor.panel.fieldRow(@backingInt(Field.url)).?;
        const kept: []const u8 = if (columns == 46) url[0 .. width - 1] else url;
        for (kept, 0..) |byte, col| {
            try std.testing.expectEqualStrings(&.{byte}, surface.readCell(Panel.value_column + @as(u16, @intCast(col)), row).char.grapheme);
        }
        if (columns == 46) try std.testing.expectEqualStrings("…", surface.readCell(Panel.value_column + width - 1, row).char.grapheme);
    }
    try drive.key(vaxis.Key.tab);
    const focused = try drive.frame(46, 30);
    const row = drive.editor.panel.fieldRow(@backingInt(Field.url)).?;
    try std.testing.expectEqual(row, focused.cursor.?.row);
    try std.testing.expectEqual(Panel.value_column + width - 1, focused.cursor.?.col);
    try std.testing.expectEqualStrings("e", focused.readCell(focused.cursor.?.col - 1, row).char.grapheme);
}

test "Connection editor removes only after confirmation and carries the displayed revision" {
    const target = try testTarget();
    var fixture: TestBackend = .{ .want = .{ .remove = target.revision } };
    {
        var drive = try TestDriver.init(.{ .remove = target }, &fixture);
        defer drive.deinit();
        _ = try drive.frame(46, 30);
        try drive.key(vaxis.Key.enter);
        try std.testing.expectEqual(@as(usize, 0), fixture.submitted);
        try std.testing.expectEqual(@as(usize, 1), fixture.cancelled);
    }
    var drive = try TestDriver.init(.{ .remove = target }, &fixture);
    defer drive.deinit();
    _ = try drive.frame(46, 30);
    try drive.key(vaxis.Key.tab);
    try drive.key(vaxis.Key.enter);
    try std.testing.expectEqual(@as(usize, 1), fixture.submitted);
}

test "Connection editor requires the drawn removal question before keyboard or pointer confirmation" {
    const target = try testTarget();
    const screen: form_core.Screen = .{ .edit = .{ .target = target, .base_url = try .from("https://gateway.example/v1") } };
    const tab: vxfw.Event = .{ .key_press = .{ .codepoint = vaxis.Key.tab } };
    const enter: vxfw.Event = .{ .key_press = .{ .codepoint = vaxis.Key.enter } };
    for ([_]bool{ true, false }) |with_check| for ([_]u16{ 46, 140 }) |width| for ([_]bool{ true, false }) |pointer| {
        var fixture: TestBackend = .{ .want = .{ .remove = target.revision } };
        var drive = try TestDriver.init(screen, &fixture);
        defer drive.deinit();
        if (with_check) drive.editor.backend.check = .{ .submit = TestBackend.checkDraft, .cancel = TestBackend.cancelCheck };
        const edit_frame = try drive.frame(width, 30);
        if (pointer) {
            const remove = try TestDriver.clickOn(edit_frame, "Remove");
            try drive.send(remove);
            try drive.send(remove);
        } else {
            for (0..5 + @as(usize, @intFromBool(with_check))) |_| try drive.send(tab);
            try drive.send(enter);
            try drive.send(tab);
            try drive.send(enter);
            try drive.send(enter);
        }
        try std.testing.expectEqual(@as(usize, 0), fixture.submitted);
        try std.testing.expectEqual(@as(usize, 0), fixture.cancelled);
        try std.testing.expectEqualStrings("Remove connection?", drive.editor.title());

        const confirmation = try drive.frame(width, 30);
        if (pointer) {
            try drive.send(try TestDriver.clickOn(confirmation, "Remove connection"));
        } else {
            try drive.send(tab);
            try drive.send(enter);
        }
        try std.testing.expectEqual(@as(usize, 1), fixture.submitted);
    };
}

test "Connection editor retires confirmation input when returning to edit" {
    const target = try testTarget();
    for ([_]bool{ false, true }) |with_check| {
        var fixture: TestBackend = .{ .want = .{ .edit = .{ .expected = target.revision, .patch = .{} } } };
        var drive = try TestDriver.init(.{ .edit = .{ .target = target, .base_url = try .from("https://gateway.example/v1") } }, &fixture);
        defer drive.deinit();
        if (with_check) drive.editor.backend.check = .{ .submit = TestBackend.checkDraft, .cancel = TestBackend.cancelCheck };
        try drive.row("Remove");
        const confirmation = try drive.frame(46, 30);
        try drive.send(try TestDriver.clickOn(confirmation, "Cancel"));
        try drive.send(try TestDriver.clickOn(confirmation, "Remove connection"));
        try std.testing.expectEqualStrings("Edit connection", drive.editor.title());
        try drive.send(.{ .key_press = .{ .codepoint = vaxis.Key.tab } });
        try drive.send(.{ .key_press = .{ .codepoint = vaxis.Key.enter } });
        try std.testing.expectEqualStrings("Edit connection", drive.editor.title());
        try std.testing.expectEqual(@as(usize, 0), fixture.submitted);
        try std.testing.expectEqual(@as(usize, 0), fixture.checks);

        _ = try drive.frame(46, 30);
        try drive.key(vaxis.Key.enter);
        try std.testing.expectEqualStrings("Remove connection?", drive.editor.title());
        try std.testing.expectEqual(@as(usize, 0), fixture.submitted);
    }
}

test "Connection editor ignores confirmation input while the question is clipped to zero size" {
    const target = try testTarget();
    for ([_]vxfw.Size{ .{ .width = 0, .height = 30 }, .{ .width = 46, .height = 0 } }) |size| {
        var fixture: TestBackend = .{ .want = .{ .remove = target.revision } };
        var drive = try TestDriver.init(.{ .remove = target }, &fixture);
        defer drive.deinit();
        const remove = try TestDriver.clickOn(try drive.frame(46, 30), "Remove connection");
        _ = try drive.frame(size.width, size.height);
        try drive.send(remove);
        try drive.send(.{ .key_press = .{ .codepoint = vaxis.Key.tab } });
        try drive.send(.{ .key_press = .{ .codepoint = vaxis.Key.enter } });
        try std.testing.expectEqual(@as(usize, 0), fixture.submitted);
        try std.testing.expectEqual(@as(usize, 0), fixture.cancelled);

        _ = try drive.frame(46, 30);
        try drive.key(vaxis.Key.enter);
        try std.testing.expectEqual(@as(usize, 1), fixture.cancelled);
        try std.testing.expectEqual(@as(usize, 0), fixture.submitted);
    }
}

test "Esc or Cancel on the removal question goes back to the edit form it came from, which keeps what was typed; opened on its own, it closes" {
    const target = try testTarget();
    for ([_]u21{ vaxis.Key.escape, vaxis.Key.enter }) |leave| {
        var fixture: TestBackend = .{ .want = .{ .remove = target.revision } };
        var drive = try TestDriver.init(.{ .edit = .{ .target = target, .base_url = try .from("https://gateway.example/v1") } }, &fixture);
        defer drive.deinit();
        _ = try drive.frame(46, 30);
        try drive.send(.{ .key_press = .{ .codepoint = '2', .text = "2" } });
        try drive.row("Remove");
        try std.testing.expectEqualStrings("Remove connection?", drive.editor.title());
        _ = try drive.frame(46, 30);
        try drive.key(leave);
        try std.testing.expectEqualStrings("Edit connection", drive.editor.title());
        try std.testing.expectEqual(@as(usize, 0), fixture.cancelled);
        try std.testing.expectEqualStrings("Gateway2", drive.editor.label.text());
        _ = try drive.frame(46, 30);
        try drive.key(vaxis.Key.escape);
        try std.testing.expectEqual(@as(usize, 1), fixture.cancelled);
    }
}

test "the edit form keeps a typed key across the removal question, left at once or after the removal failed" {
    const target = try testTarget();
    for ([_]bool{ false, true }) |failed| {
        var fixture: TestBackend = .{ .want = .{ .remove = target.revision } };
        var drive = try TestDriver.init(.{ .edit = .{ .target = target, .base_url = try .from("https://gateway.example/v1") } }, &fixture);
        defer drive.deinit();
        _ = try drive.frame(46, 30);
        for ([_]u21{ vaxis.Key.tab, vaxis.Key.tab, vaxis.Key.enter, vaxis.Key.down, vaxis.Key.down }) |key| try drive.key(key);
        try drive.send(.{ .key_press = .{ .codepoint = vaxis.Key.enter } });
        try drive.send(.{ .key_press = .{ .codepoint = vaxis.Key.tab } });
        try drive.paste("example-secret-key");
        try drive.row("Remove");
        try std.testing.expectEqualStrings("Remove connection?", drive.editor.title());
        if (failed) {
            _ = try drive.frame(46, 30);
            try drive.key(vaxis.Key.tab);
            try drive.key(vaxis.Key.enter);
            try std.testing.expectEqual(@as(usize, 1), fixture.submitted);
            drive.editor.reject(.init(.settings_invalid, "Could not remove the connection."));
        }
        _ = try drive.frame(46, 30);
        try drive.key(vaxis.Key.escape);
        try std.testing.expectEqualStrings("Edit connection", drive.editor.title());
        try std.testing.expectEqual(Authentication.pasted_key, drive.editor.form.authentication);
        try std.testing.expectEqualStrings("example-secret-key", drive.editor.source.text());
    }
}

test "Connection editor keeps a refused replacement paste from saving the old value" {
    const target = try testTarget();
    var fixture: TestBackend = .{ .want = .{ .edit = .{ .expected = target.revision, .patch = .{ .label = "Gateway v2" } } } };
    var drive = try TestDriver.init(.{ .edit = .{ .target = target, .base_url = try .from("https://gateway.example/v1") } }, &fixture);
    defer drive.deinit();
    _ = try drive.frame(46, 30);
    try drive.paste(&@as([connection.max_label_bytes]u8, @splat('a')));
    try drive.row("Save changes");
    try std.testing.expectEqual(@as(usize, 0), fixture.submitted);
    try drive.send(.{ .key_press = .{ .codepoint = ' ', .text = " v2" } });
    try drive.row("Save changes");
    try std.testing.expectEqual(@as(usize, 1), fixture.submitted);
}

test "Connection editor preserves a CLI label outside the terminal editor’s text domain" {
    var target = try testTarget();
    try target.label.set("\u{301}Gateway");
    const changed_url = "https://gateway.example/v12";
    var fixture: TestBackend = .{ .want = .{ .edit = .{ .expected = target.revision, .patch = .{ .base_url = changed_url } } } };
    var drive = try TestDriver.init(.{ .edit = .{ .target = target, .base_url = try .from("https://gateway.example/v1") } }, &fixture);
    defer drive.deinit();
    _ = try drive.frame(46, 30);
    try drive.key(vaxis.Key.tab);
    try drive.paste("2");
    try drive.row("Save changes");
    try std.testing.expectEqual(@as(usize, 1), fixture.submitted);
}

test "Connection draft Test uses the Save candidate and cancels when the draft changes" {
    const target = try testTarget();
    var fixture: TestBackend = .{ .want = .{ .edit = .{ .expected = target.revision, .patch = .{
        .label = "Gateway revised",
    } } } };
    var drive = try TestDriver.init(.{ .edit = .{ .target = target, .base_url = try .from("https://gateway.example/v1") } }, &fixture);
    defer drive.deinit();
    drive.editor.backend.check = .{ .submit = TestBackend.checkDraft, .cancel = TestBackend.cancelCheck };
    _ = try drive.frame(46, 30);
    try drive.paste(" revised");
    try drive.row("Test connection");
    try std.testing.expectEqual(@as(usize, 1), fixture.checks);
    try std.testing.expectEqual(@as(usize, 0), fixture.submitted);
    try drive.row("Testing");
    try std.testing.expectEqual(@as(usize, 1), fixture.checks);
    try drive.row("Name");
    try drive.key(vaxis.Key.left);
    try std.testing.expect(drive.editor.form.check == .pending);
    try drive.paste(" ");
    try std.testing.expectEqual(@as(usize, 1), fixture.cancelled_checks);
    drive.editor.checked("Model list available.");
    try std.testing.expect(drive.editor.form.check == .idle);
    try drive.key(vaxis.Key.backspace);
    try drive.row("Test connection");
    try std.testing.expectEqual(@as(usize, 2), fixture.checks);
    drive.editor.checked("Model list available.");
    try std.testing.expectEqualStrings("Model list available.", drive.editor.form.check.finished);
    try drive.row("Save changes");
    try std.testing.expectEqual(@as(usize, 1), fixture.submitted);
}

test "Connection editor saves a new connection under a free name made from its Name, and asks for a letter" {
    const Case = struct { label: []const u8, taken: []const []const u8 = &.{}, want: ?[]const u8 };
    for ([_]Case{
        .{ .label = "My Gateway", .want = "my-gateway" },
        .{ .label = "My Gateway", .taken = &.{"my-gateway"}, .want = "my-gateway-2" },
        .{ .label = "OpenAI", .taken = &.{"openai"}, .want = "openai-2" },
        .{ .label = "42", .want = null },
    }) |case| {
        var fixture: TestBackend = .{ .want_name = case.want orelse "", .taken = case.taken, .want = .{ .add = .{ .label = case.label, .base_url = "http://localhost:8700/v1", .credential = .keyless, .dialect = .@"open-responses/1" } } };
        var drive = try TestDriver.init(.add, &fixture);
        defer drive.deinit();
        const first = try drive.frame(46, 30);
        try std.testing.expectEqual(@as(?u16, first.cursor.?.row), drive.editor.panel.fieldRow(@backingInt(Field.label)));
        try drive.paste(case.label);
        try drive.key(vaxis.Key.tab);
        try drive.paste("http://localhost:8700/v1");
        try drive.row("Save connection");
        try std.testing.expectEqual(@as(usize, @intFromBool(case.want != null)), fixture.submitted);
        if (case.want == null) {
            try std.testing.expectEqualStrings("Give the connection a name with a letter from a to z.", drive.editor.issue.?);
            try std.testing.expectEqual(@as(usize, @backingInt(Field.label)), drive.editor.panel.selectedIndex());
        }
    }
}

test "Connection editor ignores a system shortcut in a text field and still takes typing" {
    var fixture: TestBackend = .{ .want = .{ .remove = @splat(0) } };
    var drive = try TestDriver.init(.add, &fixture);
    defer drive.deinit();
    _ = try drive.frame(46, 30);
    for ([_]vaxis.Key{ .{ .codepoint = '4', .mods = .{ .super = true, .shift = true } }, .{ .codepoint = 'x', .mods = .{ .alt = true } } }) |shortcut| {
        try drive.send(.{ .key_press = shortcut });
        _ = try drive.frame(46, 30);
        try std.testing.expectEqual(@as(?[]const u8, null), drive.editor.issue);
    }
    try drive.send(.{ .key_press = .{ .codepoint = 'e', .text = "e" } });
    try std.testing.expectEqualStrings("e", drive.editor.label.text());
    try std.testing.expectEqual(@as(?[]const u8, null), drive.editor.issue);
}

test "Connection editor Anthropic takes text and paste on opening without enabling actions" {
    var fixture: TestBackend = .{ .want = .{ .anthropic = "" } };
    var drive = try TestDriver.init(.anthropic, &fixture);
    defer drive.deinit();
    try drive.send(.{ .key_press = .{ .codepoint = 'a', .text = "a" } });
    try drive.send(.{ .key_press = .{ .codepoint = vaxis.Key.enter } });
    try drive.paste("bc");
    try std.testing.expectEqual(@as(usize, 3), drive.editor.source.text().len);
    try std.testing.expect(!drive.editor.form.submitted);
}

test "Connection editor Anthropic cancels the entire paste when focus changes" {
    for ([_]bool{ false, true }) |blur| {
        var fixture: TestBackend = .{ .want = .{ .anthropic = "" } };
        var drive = try TestDriver.init(.anthropic, &fixture);
        defer drive.deinit();
        try drive.send(.paste_start);
        const text: vxfw.Event = .{ .key_press = .{ .codepoint = 'a', .text = "abc" } };
        try drive.send(text);
        _ = try drive.frame(100, 30);
        var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = drive.arena.allocator(), .cmds = .empty };
        try drive.editor.widget().handleEvent(&events, .mouse_leave);
        try std.testing.expect(!events.consume_event);
        if (blur) try drive.send(.focus_out) else drive.editor.panel.place(drive.editor.fields.len);
        try drive.send(text);
        try drive.send(.paste_end);
        try std.testing.expectEqual(@as(usize, 0), drive.editor.source.text().len);
        try std.testing.expect(try drive.previewDraws(100, "Paste cancelled"));
        try std.testing.expectEqual(@as(usize, 0), fixture.submitted);
        try drive.send(.{ .key_press = .{ .codepoint = vaxis.Key.escape } });
        try std.testing.expectEqual(@as(usize, 1), fixture.cancelled);
    }
}

test "Connection editor Anthropic asks only for a masked API key and tests the same connection it saves" {
    var fixture: TestBackend = .{ .want_name = "anthropic-2", .taken = &.{"anthropic"}, .want = .{ .anthropic = "example-key" } };
    var drive = try TestDriver.init(.anthropic, &fixture);
    defer drive.deinit();
    drive.editor.backend.check = .{ .submit = TestBackend.checkDraft, .cancel = TestBackend.cancelCheck };
    const first = try drive.frame(46, 30);
    try std.testing.expectEqual(@as(?u16, first.cursor.?.row), drive.editor.panel.fieldRow(@backingInt(Field.source)));
    _ = try TestDriver.clickOn(first, "api.anthropic.com");
    _ = try TestDriver.clickOn(first, "API key");
    for ([_][]const u8{ "Name", "Base URL", "Authentication", "Request format", "Model catalog" }) |hidden| {
        try std.testing.expectError(error.ControlNotDrawn, TestDriver.clickOn(first, hidden));
    }
    try drive.row("Test connection");
    try std.testing.expectEqual(@as(usize, 0), fixture.checks);
    try std.testing.expect(try drive.previewDraws(46, "Enter a valid Anthropic API key."));
    try drive.paste("example-key\n");
    try std.testing.expect(try drive.previewDraws(46, "***********"));
    try std.testing.expect(!try drive.previewDraws(140, "example-key"));
    try drive.row("Test connection");
    try std.testing.expectEqual(@as(usize, 1), fixture.checks);
    drive.editor.checked("Model list available.");
    try drive.row("Save connection");
    try std.testing.expectEqual(@as(usize, 1), fixture.submitted);
    try std.testing.expectEqualStrings("", drive.editor.source.text());
}
