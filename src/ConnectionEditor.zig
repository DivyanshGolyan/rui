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
const check_frame = @import("connection_check_frame.zig");
const Self = @This();

pub const SettingsFile = struct {
    init: std.process.Init,
    store: []const u8,
    named: bool,
    clipboard: *const @import("Clipboard.zig"),
};

pub const Backend = struct {
    file: ?SettingsFile = null,
    context: *anyopaque,
    submit: *const fn (*anyopaque, *Request) anyerror!void,
    cancel: *const fn (*anyopaque) void,
    free: *const fn (*anyopaque, connection.Name) bool,
    check: ?struct {
        submit: *const fn (*anyopaque, *Request) anyerror!void,
        cancel: *const fn (*anyopaque) void,
    } = null,
};

pub const Look = struct { style: Panel.Style = .{}, failure: vaxis.Style = .{}, unicode: bool = true };

const Field = form_core.Field;
const Row = form_core.Row;
const Authentication = form_core.Authentication;
const connection_rules = @import("connection_rules.zig");
const RequestFormat = connection_rules.RequestFormat;
const Rule = connection_rules.Rule;
const Action = enum { save, check, find, ask_removal, cancel_removal, remove, file, open, copy };
const Submission = enum { save, check, find, save_open };

form: form_core.State,
gpa: std.mem.Allocator,
backend: Backend,
look: Look,
panel: Panel = .{},
fields: []Panel.Field = &.{},
memory: std.heap.ArenaAllocator,
pattern_memory: std.heap.ArenaAllocator,
patterns: []Editor = &.{},
file: form_core.File = .hidden,
file_path: []const u8 = "",
command: []const u8 = "",
action_words: [5][]const u8 = undefined,
action_list: [5]Action = undefined,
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
    self.* = .{ .form = .opened(screen), .memory = .init(gpa), .pattern_memory = .init(gpa), .gpa = gpa, .backend = backend, .look = look };
    self.label = .initLocked(&self.label_bank, .pastes_only);
    self.url = .initLocked(&self.url_bank, .pastes_only);
    self.catalog_provider = .initLocked(&self.catalog_bank, .pastes_only);
    self.wipeSource();
    if (screen == .anthropic) {
        self.panel.place(@backingInt(Field.source));
        self.opening_key = true;
    }
    if (self.form.target()) |target| {
        self.panel.place(if (screen == .remove) Row.count(&self.form) else @backingInt(Field.label));
        if (screen == .edit) {
            const label = target.label.slice();
            self.label_kept_outside_editor = self.label.set(label, label.len) != null;
        }
    }
    if (screen == .edit) {
        const a = self.memory.allocator();
        self.form.screen.edit.rules = try Rule.copy(a, screen.edit.rules);
        try self.loadPatterns(self.form.screen.edit.rules);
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
    self.pattern_memory.deinit();
    self.memory.deinit();
    gpa.destroy(self);
}

pub fn reject(self: *Self, failure: Failure) void {
    self.issue = null;
    self.failure = failure;
    self.form.submitted = false;
    self.file.step(.close);
}

fn loadPatterns(self: *Self, source: []const Rule) !void {
    var memory: std.heap.ArenaAllocator = .init(self.gpa);
    errdefer memory.deinit();
    const a = memory.allocator();
    const rules = try a.dupe(Rule, source);
    const patterns = try a.alloc(Editor, rules.len);
    for (patterns, rules) |*input, *rule| {
        input.* = .initLocked(try a.alloc(u8, @max(@import("protocol.zig").max_model_bytes + 1, rule.pattern.len)), .pastes_only);
        const editable = input.set(rule.pattern, rule.pattern.len) == null;
        for (self.patterns) |*previous| {
            if (previous.text().ptr == rule.pattern.ptr) input.rejected = previous.rejected;
        }
        rule.pattern = if (editable) input.text() else try a.dupe(u8, rule.pattern);
    }
    self.pattern_memory.deinit();
    self.pattern_memory = memory;
    self.patterns = patterns;
    self.form.rules = rules;
    self.drawn_actions = null;
}

pub fn observed(self: *Self, result: @import("connection_check_frame.zig").Result) void {
    if (!self.form.check.running()) return;
    self.applyResults(result) catch self.checked("Could not apply the connection test.");
}

fn applyForm(self: *Self, next: form_core.State) !void {
    if (next.rules.ptr != self.form.rules.ptr or next.rules.len != self.form.rules.len) try self.loadPatterns(next.rules);
    const rules = self.form.rules;
    self.form = next;
    self.form.rules = rules;
}

fn applyResults(self: *Self, result: @import("connection_check_frame.zig").Result) !void {
    var scratch: std.heap.ArenaAllocator = .init(self.gpa);
    defer scratch.deinit();
    var next = self.form;
    try next.observe(scratch.allocator(), result);
    const choosing = self.panel.choosing() and self.choiceStands(&next);
    try self.applyForm(next);
    self.drawn_actions = null;
    if (choosing) return;
    self.panel.place(Row.count(&self.form) + self.actionIndex(if (form_core.Check.canFind(&self.form)) .find else .save));
}

fn choiceStands(self: *const Self, next: *const form_core.State) bool {
    const at = self.panel.selectedIndex();
    if (at == @backingInt(Field.authentication)) return true;
    const row = Row.atIndex(next, at);
    if (!std.meta.eql(row, Row.atIndex(&self.form, at))) return false;
    if (row == .rule and !std.mem.eql(u8, next.rules[row.rule].pattern, self.form.rules[row.rule].pattern)) return false;
    return Row.selected(next, row) == Row.selected(&self.form, row);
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

fn editor(self: *Self, at: usize) ?*Editor {
    if (self.form.submitted or self.form.screen == .remove or self.file != .hidden) return null;
    const field = switch (Row.atIndex(&self.form, at)) {
        .rule => |i| return if (self.form.rules[i].pattern.ptr == self.patterns[i].text().ptr) &self.patterns[i] else null,
        .field => |field| field,
        else => return null,
    };
    if (self.form.screen == .anthropic and field != .source) return null;
    return switch (field) {
        .label => &self.label,
        .url => &self.url,
        .catalog_provider => &self.catalog_provider,
        .authentication, .format => null,
        .source => if (self.form.authentication.sourceLabel() != null) &self.source else null,
    };
}

fn activeEditor(self: *Self) ?usize {
    const selected = self.panel.selectedIndex();
    if (self.panel.choosing() or selected >= Row.count(&self.form)) return null;
    return if (self.editor(selected) != null) selected else null;
}

fn edit(self: *Self, field: usize, input: vxfw.Event, pasting: bool) Editor.KeyOutcome {
    const field_editor = self.editor(field).?;
    const edits = field_editor.edits;
    const change = panel_editor.event(field_editor, input, pasting, &self.issue);
    if (input == .paste_start or field_editor.edits != edits) {
        self.updateCheck(.invalidate);
        const slot = Row.atIndex(&self.form, field);
        if (slot == .rule) self.form.rules[slot.rule].pattern = field_editor.text();
    }
    switch (change) {
        .redraw, .append => self.failure = null,
        else => {},
    }
    return change;
}

pub fn back(self: *Self) void {
    if (self.file == .opening or self.form.submitted or self.form.paste != .idle) return;
    if (self.panel.choosing()) return self.panel.closeChoice();
    if (self.file != .hidden) {
        self.file.step(.close);
        self.drawn_actions = null;
        if (self.backend.file != null) self.panel.place(Row.count(&self.form) + self.actionIndex(.file));
        return;
    }
    const form = self.before_removal orelse return self.cancel();
    self.before_removal = null;
    self.replaceForm(form);
    self.panel.place(Row.count(&self.form) + self.actionIndex(.ask_removal));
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
        const focused = (self.opening_key or self.drawn_actions != null) and self.activeEditor() == @backingInt(Field.source);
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
    if (self.file == .opening or self.form.submitted) return ctx.consumeEvent();
    if (input == .key_press and (input.key_press.matchExact(vaxis.Key.escape, .{}) or input.key_press.matchExact('g', .{ .ctrl = true }))) {
        self.back();
        return ctx.consumeAndRedraw();
    }
    if (self.drawn_actions == null) {
        if (self.opening_key and input == .key_press and @import("keypress.zig").classify(input.key_press) == .text) {
            _ = self.edit(@backingInt(Field.source), input, false);
        }
        return ctx.consumeAndRedraw();
    }
    if (input == .key_press) {
        const key = input.key_press;
        if (key.matchExact(vaxis.Key.tab, .{}) or key.matchExact(vaxis.Key.tab, .{ .shift = true })) {
            if (self.panel.choosing()) return self.panel.traverse(ctx, key.mods.shift, @import("app_input.zig").tabNextValue);
            return self.move(ctx, key.mods.shift);
        }
        if (self.activeEditor()) |field| {
            if (key.matchExact(vaxis.Key.enter, .{}) and (Row.atIndex(&self.form, field) != .rule or self.editor(field).?.rejected != null)) {
                if (self.edit(field, input, false) == .submit) return self.move(ctx, false);
                return ctx.consumeAndRedraw();
            }
            if (!Panel.takesKey(key)) {
                _ = self.edit(field, input, false);
                return ctx.consumeAndRedraw();
            }
        }
        if (key.matches(vaxis.Key.enter, .{}) and !self.panel.cursorShown()) return ctx.consumeEvent();
    }
    if (input == .mouse and !self.panel.choosing() and input.mouse.button == .left and input.mouse.type == .press and input.mouse.col < Panel.value_column) {
        for (self.panel.targets) |target| {
            if (target.row == input.mouse.row and target.index < self.fields.len and Row.atIndex(&self.form, target.index) == .rule) {
                self.panel.select(target.index);
                return ctx.consumeAndRedraw();
            }
        }
    }
    try self.panel.widget().handleEvent(ctx, input);
    if (input == .key_press) ctx.consumeEvent();
}

fn move(self: *Self, ctx: *vxfw.EventContext, reverse: bool) !void {
    try self.panel.widget().handleEvent(ctx, .{ .key_press = .{ .codepoint = if (reverse) vaxis.Key.up else vaxis.Key.down } });
}

fn activate(raw: *anyopaque, ctx: *vxfw.EventContext, index: usize) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (index >= self.fields.len) {
        switch (self.drawn_actions.?[index - self.fields.len]) {
            .save, .remove => try self.perform(.save),
            .check => try self.perform(.check),
            .find => try self.perform(.find),
            .ask_removal => self.confirmRemoval(),
            .cancel_removal => self.back(),
            .file => self.showFile(null),
            .open => if (self.unsaved()) {
                self.file.step(.close);
                self.drawn_actions = null;
                self.panel.place(Row.count(&self.form));
                try self.perform(.save_open);
            } else {
                self.file.step(.{ .open = self.form.screen.edit.target.name });
            },
            .copy => {
                const copied = if (self.backend.file.?.clipboard.text(ctx, self.command)) |_| true else |_| false;
                self.file.step(.{ .show = if (copied) "Copied" else "Could not copy. Try again." });
            },
        }
    } else if (index == @backingInt(Field.authentication)) {
        const first: usize = if (self.form.screen == .add) 1 else 0;
        self.panel.openChoice(Authentication.labels[first..], @backingInt(self.form.authentication) - first);
    } else {
        const row = Row.atIndex(&self.form, index);
        if (row == .add) return self.pickFormat(index, 0);
        if (row == .field and row.field != .format) return;
        if (self.form.fallback != null) self.panel.openChoice(row.choices(), Row.selected(&self.form, row));
    }
}

fn pickFormat(self: *Self, at: usize, choice: usize) !void {
    var scratch: std.heap.ArenaAllocator = .init(self.gpa);
    defer scratch.deinit();
    var next = self.form;
    const focus = try next.pick(scratch.allocator(), at, choice);
    try self.applyForm(next);
    self.updateCheck(.invalidate);
    self.issue = null;
    self.failure = null;
    self.panel.place(focus);
}

fn pick(raw: *anyopaque, _: *vxfw.EventContext, field: usize, index: usize) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (field != @backingInt(Field.authentication)) return self.pickFormat(field, index);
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
    self.panel.place(Row.count(&self.form));
}

fn replaceForm(self: *Self, form: form_core.State) void {
    self.drawn_actions = null;
    self.form = form;
    self.issue = null;
    self.failure = null;
}

fn perform(self: *Self, action: Submission) !void {
    if (action == .check and self.form.check.running()) return;
    if (action == .find and !form_core.Check.canFind(&self.form)) return;
    if (self.form.blank()) |at| {
        self.panel.place(at);
        self.issue = "Enter a model name, such as claude-*";
        return;
    }
    if (self.form.screen != .remove) for (0..Row.count(&self.form)) |field| {
        const input = self.editor(field) orelse continue;
        if (input.rejected != null) {
            self.panel.place(field);
            self.issue = "Review the refused input.";
            return;
        }
    };
    const name = if (self.form.target()) |target| target.name else connection.Name.fromLabel(self.labelValue(), self.backend, freeName) orelse {
        if (self.form.screen == .anthropic) {
            self.issue = "No available Anthropic connection name.";
            return;
        }
        self.panel.place(@backingInt(Field.label));
        self.issue = "Give the connection a name with a letter from a to z.";
        return;
    };
    const provider = self.catalog_provider.text();
    if (self.form.screen != .remove and provider.len != 0 and !catalog.Key.validProvider(provider)) {
        self.panel.place(Row.count(&self.form) - 1);
        self.issue = "Enter a models.dev ID in visible ASCII without spaces, or leave it blank.";
        return;
    }
    const change: host.ConnectionChange = switch (self.form.screen) {
        .anthropic => blk: {
            const key = self.credential().?.pasted_key;
            if (!@import("api_key.zig").valid(key)) {
                self.panel.select(@backingInt(Field.source));
                self.issue = "Enter a valid Anthropic API key.";
                return;
            }
            break :blk .{ .anthropic = key };
        },
        .add => .{ .add = .{
            .label = self.labelValue(),
            .base_url = self.url.text(),
            .credential = self.credential().?,
            .formats = self.form.changes().?,
            .list = self.form.list,
            .catalog_provider = if (provider.len != 0) provider else null,
        } },
        .edit => |*saved| .{ .edit = .{ .expected = saved.target.revision, .patch = self.unsavedPatch() } },
        .remove => |target| .{ .remove = target.revision },
    };
    self.updateCheck(.invalidate);
    self.issue = null;
    self.failure = null;
    switch (action) {
        .check, .find => {
            const start_check = self.backend.check orelse return;
            const request = Request.forCheck(self.gpa, name, change, action == .find or (self.form.fallback != null and self.form.rules.len == 0)) catch {
                self.updateCheck(.failed_to_submit);
                return;
            };
            start_check.submit(self.backend.context, request) catch {
                request.destroy(self.gpa);
                self.updateCheck(.failed_to_submit);
                return;
            };
            self.updateCheck(if (action == .find) .finding else .submitted);
        },
        .save, .save_open => {
            const request = try Request.capture(self.gpa, name, change);
            errdefer request.destroy(self.gpa);
            try self.backend.submit(self.backend.context, request);
            self.form.submitted = true;
            if (action == .save_open) self.file.step(.{ .submitted = name });
            if (self.form.screen != .remove) self.wipeSource();
        },
    }
}

fn credential(self: *const Self) ?host.CredentialEdit {
    const text = self.source.text();
    return switch (self.form.authentication) {
        .keep => null,
        .keyless => .keyless,
        .pasted_key => .{ .pasted_key = @import("api_key.zig").trimNewline(text) },
        .file => .{ .file = text },
        .environment => .{ .environment = text },
        .command => .{ .command = text },
    };
}

fn unsavedPatch(self: *const Self) host.ConnectionPatch {
    const saved = &self.form.screen.edit;
    const label = self.labelValue();
    const url = self.url.text();
    const provider = self.catalog_provider.text();
    return .{
        .label = if (saved.target.label.eql(label)) null else label,
        .base_url = if (saved.base_url.eql(url)) null else url,
        .catalog_provider = if (saved.catalog_provider.eql(provider)) .keep else if (provider.len == 0) .clear else .{ .set = provider },
        .credential = self.credential(),
        .formats = self.form.changes(),
    };
}

fn unsaved(self: *const Self) bool {
    if (self.form.screen != .edit) return true;
    const change = self.unsavedPatch();
    return change.label != null or change.base_url != null or change.credential != null or change.formats != null or change.catalog_provider != .keep;
}

fn labelValue(self: *const Self) []const u8 {
    if (self.form.screen == .anthropic) return "Anthropic";
    const edited = self.label.text();
    if (self.form.screen == .remove or (self.label_kept_outside_editor and edited.len == 0)) return self.form.target().?.label.slice();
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
    if (self.form.rules.len != 0) return null;
    const family = self.form.fallback orelse return null;
    const path = switch (self.form.screen) {
        .add => family.defaultPath(),
        .edit => |*saved| if (saved.endpoints.getPtrConst(family)) |endpoint| endpoint.path.slice() else family.defaultPath(),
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

pub fn committed(self: *Self) bool {
    self.file.step(.committed);
    return self.file == .opening;
}

pub const FileEdit = struct {
    config: SettingsFile,
    name: connection.Name,
};

pub fn fileEdit(self: *const Self) ?FileEdit {
    if (self.file != .opening) return null;
    return .{ .config = self.backend.file.?, .name = self.file.opening };
}

pub fn showFile(self: *Self, notice: ?[]const u8) void {
    self.prepareFile() catch {
        self.issue = "Could not show the settings file.";
        self.file.step(.close);
        self.form.submitted = false;
        self.drawn_actions = null;
        return;
    };
    self.updateCheck(.invalidate);
    self.file.step(.{ .show = notice });
    self.form.submitted = false;
    self.drawn_actions = null;
    self.panel.place(0);
}

fn prepareFile(self: *Self) !void {
    const config = self.backend.file.?;
    if (self.command.len == 0) {
        const a = self.memory.allocator();
        self.file_path = try host.savedPath(config.init, a, config.store);
        var command: std.Io.Writer.Allocating = .init(a);
        try command.writer.writeAll("rui host settings --edit");
        if (config.named) {
            try command.writer.writeAll(" --store ");
            try writeStore(&command.writer, config.store);
        }
        self.command = command.written();
    }
}

fn writeStore(writer: *std.Io.Writer, store: []const u8) !void {
    for (store) |c| switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '/', '.', '-', '_', ':', '+', ',', '@', '%', '=' => {},
        else => return @import("TerminalText.zig").writeShellWord(writer, store),
    };
    try writer.writeAll(store);
}

fn offeredActions(self: *Self) []const Action {
    if (self.form.submitted) return &.{};
    if (self.file != .hidden) return &.{ .open, .copy };
    if (self.form.screen == .remove) return &.{ .cancel_removal, .remove };
    var count: usize = 0;
    for ([_]?Action{
        .save,
        if (self.backend.check != null) .check else null,
        if (self.backend.file != null and self.form.screen != .anthropic) .file else null,
        if (self.form.screen == .edit) .ask_removal else null,
        if (form_core.Check.canFind(&self.form)) .find else null,
    }) |maybe| {
        self.action_list[count] = maybe orelse continue;
        count += 1;
    }
    return self.action_list[0..count];
}

fn actionIndex(self: *Self, action: Action) usize {
    return std.mem.indexOfScalar(Action, self.offeredActions(), action).?;
}

fn actionWord(self: *const Self, action: Action) []const u8 {
    return switch (action) {
        .save => if (self.form.target() == null) "Save connection" else "Save changes",
        .check => "Test connection",
        .find => "Find formats",
        .file => "Edit settings file",
        .open => if (!self.unsaved()) "Open file" else if (self.form.screen == .add) "Save connection and open file" else "Save changes and open file",
        .copy => "Copy command",
        .ask_removal => "Remove",
        .cancel_removal => "Cancel",
        .remove => "Remove connection",
    };
}

fn actionFooter(self: *const Self, ctx: vxfw.DrawContext, offered: []const Action, reserve_find: bool) !Panel.Footer {
    const places = try ctx.arena.alloc(Panel.Footer.Place, offered.len);
    const fixed = std.mem.cutSuffix(Action, offered, &.{.find}) orelse offered;
    const width = ctx.max.size().width;
    const gap = 3;
    var col: u16 = 3;
    for (fixed, 0..) |action, i| {
        places[i] = .{ .col = col };
        col += @intCast(self.actionWord(action).len + gap);
    }
    var height: u16 = 1;
    const stacked = col - gap > width;
    if (stacked) {
        height = @intCast(fixed.len);
        for (places[0..fixed.len], 0..) |*place, row| place.* = .{ .row = @intCast(row) };
        const remove_col = 3 + self.actionWord(.file).len + gap;
        if (std.mem.endsWith(Action, fixed, &.{ .file, .ask_removal }) and remove_col + self.actionWord(.ask_removal).len <= width) {
            height -= 1;
            places[fixed.len - 1] = .{ .row = height - 1, .col = @intCast(remove_col) };
        }
    }
    const wrap_find = stacked or col + self.actionWord(.find).len > width;
    if (fixed.len < offered.len) places[fixed.len] = if (wrap_find) .{ .row = height } else .{ .col = col };
    if (wrap_find and (reserve_find or fixed.len < offered.len)) height += 1;
    return .{ .places = places, .height = height };
}

const Status = struct {
    ctx: vxfw.DrawContext,
    look: Look,
    spans: std.ArrayList(vaxis.Segment) = .empty,

    fn add(self: *Status, text: []const u8, style: vaxis.Style) !void {
        const a = self.ctx.arena;
        try self.spans.append(a, .{ .text = try Panel.displayText(a, text, self.look.unicode), .style = style });
    }

    fn width(self: Status) usize {
        return Panel.valueEnd(self.ctx.max.size().width) -| 3;
    }

    fn fitted(self: Status, text: []const u8, room: usize) ![]const u8 {
        const shown = try Panel.displayText(self.ctx.arena, text, self.look.unicode);
        return text_cut.fit(shown, room, .head, .of(self.look.unicode), self.ctx.widthMethod()).text(self.ctx.arena);
    }

    fn answerText(a: std.mem.Allocator, answer: *const check_frame.Answer) ![]const u8 {
        return switch (answer.*) {
            .accepted => "Accepted",
            .no_answer => "No answer",
            .rejected => |*refusal| blk: {
                var buffer: [@import("outcome_code.zig").max_report_bytes]u8 = undefined;
                const reason = refusal.report.joined(&buffer);
                break :blk try std.fmt.allocPrint(a, "HTTP {d}{s}{s}", .{ refusal.status, if (reason.len == 0) "" else " ", reason });
            },
        };
    }

    fn results(self: *Status, form: *const form_core.State) !void {
        const a = self.ctx.arena;
        const observation = &form.check.observed;
        const result = &observation.result;
        const style = self.look.style;
        if (observation.found) {
            var out: std.Io.Writer.Allocating = .init(a);
            for (form.rules) |rule| try out.writer.print("{s} uses {s}. ", .{ rule.pattern, form.dialects.formatFor(rule.family).label() });
            try out.writer.print("{s} models use {s}.", .{ if (form.rules.len == 0) "All" else "Other", form.dialects.formatFor(form.fallback.?).label() });
            try self.add(try self.fitted(out.written(), self.width() * 3), style.ground);
        }
        if (result.listing != .available) {
            if (self.spans.items.len != 0) try self.add("\n", style.quiet);
            try self.add(form_core.Check.listingWords(result.listing), if (result.listing == .failed) self.look.failure else style.quiet);
        }
        var longest: usize = 0;
        for (result.rows()) |*request| longest = @max(longest, RequestFormat.of(request.codec).label().len);
        const format_col = Panel.value_column - 3;
        const wide = self.width() >= format_col + longest + 2 + "No answer".len;
        const answer_col = if (wide) format_col + longest + 2 else @min(format_col, self.width() -| @min(21, self.width() * 2 / 3));
        for ([_]bool{ false, true }) |accepted| for (result.rows()) |*request| {
            if ((request.answer == .accepted) != accepted) continue;
            var row: std.Io.Writer.Allocating = .init(a);
            if (self.spans.items.len != 0) try row.writer.writeByte('\n');
            const model = try self.fitted(request.model.slice(), (if (wide) format_col else answer_col) -| 2);
            try row.writer.writeAll(model);
            try row.writer.splatByteAll(' ', (if (wide) format_col else answer_col) -| self.ctx.stringWidth(model));
            if (wide) {
                const format = RequestFormat.of(request.codec).label();
                try row.writer.writeAll(format);
                try row.writer.splatByteAll(' ', longest - format.len + 2);
            }
            try self.add(row.written(), style.ground);
            const answer = try answerText(a, &request.answer);
            try self.add(try self.fitted(answer, self.width() - answer_col), if (accepted) style.quiet else self.look.failure);
        };
    }
};

fn statusWords(self: *Self, status: *Status, active: ?usize) !?[]const u8 {
    const ctx = status.ctx;
    if (self.file != .hidden) {
        const name = std.fs.path.basename(self.file_path);
        const directory = self.file_path[0 .. self.file_path.len - name.len];
        const split = ctx.stringWidth(self.file_path) > status.width();
        try status.add(try std.fmt.allocPrint(ctx.arena, "{s}{s}{s}\n\n", .{ directory, if (split) "\n" else "", name }), self.look.style.quiet);
        try status.add(self.command, self.look.style.ground);
        return switch (self.file) {
            .saving => "\n\nSaving to Host settings…",
            .dialog => |notice| if (notice) |text| try std.fmt.allocPrint(ctx.arena, "\n\n{s}", .{text}) else null,
            else => null,
        };
    }
    if (self.form.submitted) return glyphs.text(self.look.unicode, "Saving to Host settings…");
    if (self.panel.choosing()) return null;
    if (self.issue) |issue| return issue;
    if (self.failure) |*failure| return failure.message.slice();
    if (self.form.screen == .remove) return "Chats stay readable. The Host restarts to stop serving it.";
    if (active) |at| if (Row.atIndex(&self.form, at) == .rule) return "Use * to cover several models";
    return switch (self.form.check) {
        .idle => if (active == Row.count(&self.form) - 1) "Optional models.dev provider ID" else try self.requestPreview(ctx),
        .pending => "Testing connection…",
        .finding => "Finding the format for each model…",
        .finished => |message| message,
        .observed => blk: {
            try status.results(&self.form);
            break :blk null;
        },
    };
}

fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *Self = @ptrCast(@alignCast(raw));
    self.opening_key = false;
    self.drawn_actions = null;
    const width = Panel.valueWidth(ctx.max.size().width);
    const removing = self.form.screen == .remove;
    const preset = self.form.screen == .anthropic;
    const configurable = !removing and !preset and self.file == .hidden;
    const source_label = self.form.authentication.sourceLabel();
    self.fields = try ctx.arena.alloc(Panel.Field, if (self.file == .hidden) Row.count(&self.form) else 0);
    var caret: ?struct { field: usize, col: u16 } = null;
    const active = self.activeEditor();
    for (self.fields, 0..) |*row, at| {
        const slot = Row.atIndex(&self.form, at);
        row.* = switch (slot) {
            .field => |field| switch (field) {
                .label => .{ .label = "Name", .value = self.labelValue(), .selectable = !removing, .visible = !preset },
                .url => if (preset) .{ .label = "Destination", .value = @import("provider_name.zig").anthropic_host, .selectable = false } else .{ .label = "Base URL", .value = self.url.text(), .visible = !removing },
                .authentication => .{ .label = "Authentication", .value = Authentication.labels[@backingInt(self.form.authentication)], .visible = configurable },
                .source => .{ .label = source_label orelse "Key source", .value = "", .visible = !removing, .selectable = source_label != null, .quiet = source_label == null },
                .format => .{ .label = "Request format", .value = if (self.form.rules.len != 0) "By model" else if (self.form.fallback) |family| self.form.dialects.formatFor(family).label() else "", .visible = configurable },
                .catalog_provider => .{ .label = "Model catalog", .value = self.catalog_provider.text(), .visible = configurable },
            },
            .rule => |i| .{ .label = self.form.rules[i].pattern, .value = self.form.dialects.formatFor(self.form.rules[i].family).label() },
            .other => .{ .label = "Other models", .value = self.form.dialects.formatFor(self.form.fallback.?).label() },
            .add => .{ .label = "Add rule", .value = "" },
        };
        if (self.form.submitted) row.selectable = false;
        if (self.editor(at)) |input| {
            const pattern = slot == .rule;
            const room = if (pattern) Panel.value_column - 4 else width;
            row.reserve = width;
            const shown = try view(ctx, input, at == @backingInt(Field.source) and self.form.authentication.masked(), active == at, room, self.look.unicode);
            if (pattern) row.label = if (shown.text.len == 0 and active != at) "Model name" else shown.text else if (at != @backingInt(Field.label) or !self.label_kept_outside_editor or input.text().len != 0) {
                row.value = shown.text;
            }
            if (active == at and room > 0 and ctx.max.size().width > Panel.value_column) caret = .{ .field = at, .col = (if (pattern) @as(u16, 3) else Panel.value_column) + shown.caret };
        }
    }
    var bounds = ctx;
    if (self.file != .hidden) {
        bounds.min.width = @min(ctx.max.size().width, 60);
        bounds.max.width = bounds.min.width;
    }
    if (configurable) bounds.max.height = @min(ctx.max.size().height, 22);
    var status: Status = .{ .ctx = bounds, .look = self.look };
    if (self.statusWords(&status, active) catch return error.OutOfMemory) |words| try status.add(words, self.look.style.quiet);
    const offered = self.offeredActions();
    const actions = self.action_words[0..offered.len];
    for (offered, actions) |action, *word| word.* = self.actionWord(action);
    const footer = try self.actionFooter(bounds, offered, configurable and self.backend.check != null);

    self.panel.present(.{
        .title = self.title(),
        .show_title = false,
        .status = if (status.spans.items.len == 0) "" else null,
        .status_spans = status.spans.items,
        .status_gap = @intFromBool(self.file == .hidden),
        .overlay_choices = true,
        .choice_divider = if (self.panel.choosing() and self.panel.selectedIndex() != @backingInt(Field.authentication) and Row.atIndex(&self.form, self.panel.selectedIndex()) != .other) RequestFormat.labels.len else null,
        .reserve_rows = if (!configurable) 0 else 22,
        .min_status_height = if (configurable) 5 else 1,
        .action_gap = 1,
        .footer = footer,
        .top_rule = false,
        .unicode = self.look.unicode,
        .style = self.look.style,
        .fields = self.fields,
        .actions = actions,
        .stacked_actions = footer.height > 1,
        .userdata = self,
        .on_activate = activate,
        .on_pick = pick,
    });
    var surface = try self.panel.widget().draw(bounds);
    if (surface.size.width != 0 and surface.size.height != 0) self.drawn_actions = offered;
    surface.widget = self.widget();
    if (caret) |position| if (self.panel.fieldRow(position.field)) |row| {
        surface.cursor = .{ .row = row, .col = position.col };
    };
    return surface;
}

pub fn title(self: *const Self) []const u8 {
    if (self.file != .hidden) return "Settings file";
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
        var fixture: TestBackend = .{ .want_name = "gateway", .want = .{ .add = .{ .label = "Gateway", .base_url = url, .credential = case.credential } } };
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
        var fixture: TestBackend = .{ .want_name = "gateway", .want = .{ .add = .{ .label = "Gateway", .base_url = "http://localhost:8700/v1", .credential = .keyless, .formats = .single(picked.dialect()), .list = if (picked == .anthropic_messages) .anthropic else .openai } } };
        var drive = try TestDriver.init(.add, &fixture);
        defer drive.deinit();
        _ = try drive.frame(46, 30);
        try drive.paste("Gateway");
        try drive.key(vaxis.Key.tab);
        try drive.paste("http://localhost:8700/v1");
        try std.testing.expectEqual(@as(?RequestFormat, .open_responses), drive.editor.form.dialects.formatFor(drive.editor.form.fallback.?));
        if (picked != .open_responses) {
            try drive.row("Open Responses");
            try drive.row(RequestFormat.labels[@backingInt(picked)]);
            try std.testing.expectEqual(@as(?RequestFormat, picked), drive.editor.form.dialects.formatFor(drive.editor.form.fallback.?));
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
    var fixture: TestBackend = .{ .want = .{ .edit = .{ .expected = target.revision, .patch = .{ .formats = .{} } } } };
    var drive = try TestDriver.init(.{ .edit = .{ .target = target, .base_url = try .from("https://gateway.example/v1"), .endpoints = .init(.{ .responses = .{ .path = try .from("/responses"), .dialect = .@"openai-responses/3" } }) } }, &fixture);
    defer drive.deinit();
    drive.editor.backend.check = .{ .submit = TestBackend.checkDraft, .cancel = TestBackend.cancelCheck };
    _ = try drive.frame(46, 30);
    try std.testing.expectEqual(@as(?RequestFormat, .openai_responses), drive.editor.form.dialects.formatFor(drive.editor.form.fallback.?));
    try std.testing.expectEqual(null, drive.editor.form.changes());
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

test "Connection editor shows saved exact and wildcard patterns and saves unrelated changes without rewriting them" {
    const target = try testTarget();
    var fixture: TestBackend = .{ .want = .{ .edit = .{ .expected = target.revision, .patch = .{ .catalog_provider = .{ .set = "example" } } } } };
    var drive = try TestDriver.init(.{ .edit = .{ .target = target, .base_url = try .from("https://gateway.example/v1"), .rules = &.{
        .{ .pattern = "exact", .family = .messages, .assignment = 0 },
        .{ .pattern = "group-*", .family = .messages, .assignment = 0 },
    } } }, &fixture);
    defer drive.deinit();
    for ([_][]const u8{ "By model", "exact", "group-*", "Other models", "Add rule" }) |label| try std.testing.expect(try drive.previewDraws(90, label));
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
        .endpoints = .init(.{ .responses = .{ .path = try .from("/custom/respond"), .dialect = .@"open-responses/1" } }),
    } }, &fixture);
    defer saved.deinit();
    try std.testing.expect(try saved.previewDraws(46, "https://gateway.example/v1/custom/respond"));
    try saved.key(vaxis.Key.tab);
    try saved.send(.{ .key_press = .{ .codepoint = 'u', .mods = .{ .ctrl = true } } });
    try saved.paste("https://other.example/edge/");
    try std.testing.expect(try saved.previewDraws(140, "https://other.example/edge/custom/respond"));
    try std.testing.expectEqual(@as(usize, 0), fixture.submitted);
}

test "Connection preview uses the saved path when switching from By model to one family" {
    const target = try testTarget();
    var backend: TestBackend = .{ .want = .{ .edit = .{ .expected = target.revision, .patch = .{ .formats = .{ .fallback = .messages } } } } };
    var drive = try TestDriver.init(.{ .edit = .{
        .target = target,
        .base_url = try .from("https://gateway.example/v1"),
        .endpoints = .init(.{ .responses = .{ .path = try .from("/custom/respond"), .dialect = .@"open-responses/1" }, .messages = .{ .path = try .from("/custom/send"), .dialect = .@"anthropic-messages/1" } }),
        .rules = &.{.{ .pattern = "group-*", .family = .messages }},
    } }, &backend);
    defer drive.deinit();
    try drive.row("By model");
    try drive.row("Anthropic Messages");
    try std.testing.expect(try drive.previewDraws(140, "https://gateway.example/v1/custom/send"));
    try drive.row("Save changes");
    try std.testing.expectEqual(1, backend.submitted);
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
            for (0..6 + @as(usize, @intFromBool(with_check))) |_| try drive.send(tab);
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
    try std.testing.expect(try drive.previewDraws(46, glyphs.text(true, "Testing connection…")));
    try drive.row("Test connection");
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
        var fixture: TestBackend = .{ .want_name = case.want orelse "", .taken = case.taken, .want = .{ .add = .{ .label = case.label, .base_url = "http://localhost:8700/v1", .credential = .keyless } } };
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
    try drive.send(.mouse_enter);
    try drive.send(.mouse_leave);
    try drive.send(.{ .key_press = .{ .codepoint = 'a', .text = "a" } });
    try drive.send(.{ .key_press = .{ .codepoint = vaxis.Key.enter } });
    try drive.paste("bc");
    try std.testing.expectEqualStrings("abc", drive.editor.source.text());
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

test "Connection draft Test shows each model's format, listing failure and provider evidence" {
    const frame = @import("connection_check_frame.zig");
    var backend: TestBackend = .{ .want = undefined };
    var drive = try TestDriver.init(.add, &backend);
    defer drive.deinit();
    var result: frame.Result = .{ .listing = .{ .failed = .not_found } };
    result.append(.{ .model = try .from("first"), .codec = .@"anthropic-messages/1", .answer = .accepted });
    result.append(.{ .model = try .from("second"), .codec = .@"open-responses/1", .answer = .no_answer });
    result.append(.{ .model = try .from("third"), .codec = .@"open-responses/1", .answer = .{ .rejected = .{ .status = 401, .report = .{} } } });
    result.append(.{ .model = try .from("fourth"), .codec = .@"open-responses/1", .answer = .{ .rejected = .{ .status = 400, .report = .ofMessage("`input[3]` did not match any supported type") } } });
    drive.editor.updateCheck(.submitted);
    drive.editor.observed(result);
    try std.testing.expect(try drive.previewDraws(140, "Model list address returned 404. Enter a model ID manually."));
    const wide = try drive.frame(140, 30);
    for ([_]struct { model: []const u8, format: []const u8, result: []const u8 }{
        .{ .model = "second", .format = "Open Responses", .result = "No answer" },
        .{ .model = "third", .format = "Open Responses", .result = "HTTP 401" },
        .{ .model = "fourth", .format = "Open Responses", .result = "HTTP 400 `input[3]` did not match any supported type" },
        .{ .model = "first", .format = "Anthropic Messages", .result = "Accepted" },
    }, 0..) |case, i| {
        const row = (try TestDriver.clickOn(wide, case.model)).mouse.row;
        try std.testing.expectEqual((try TestDriver.clickOn(wide, "second")).mouse.row + @as(i16, @intCast(i)), row);
        const answer = (try TestDriver.clickOn(wide, case.result)).mouse;
        try std.testing.expectEqual(row, answer.row);
        try std.testing.expectEqual(@as(i16, Panel.value_column + "Anthropic Messages".len + 2), answer.col);
        for (case.format, 0..) |c, col| try std.testing.expectEqualStrings(&.{c}, wide.readCell(@intCast(Panel.value_column + col), @intCast(row)).char.grapheme);
    }
}

test "Connection editor keeps Enter and Tab on the drawn choice rows" {
    var backend: TestBackend = .{ .want = undefined };
    var drive = try TestDriver.init(.add, &backend);
    defer drive.deinit();
    const tab: vxfw.Event = .{ .key_press = .{ .codepoint = vaxis.Key.tab } };
    const previous: vxfw.Event = .{ .key_press = .{ .codepoint = vaxis.Key.tab, .mods = .{ .shift = true } } };
    const fields = try drive.frame(46, 30);
    try drive.send(try TestDriver.clickOn(fields, "Authentication"));
    try drive.send(.{ .key_press = .{ .codepoint = vaxis.Key.enter } });
    try std.testing.expect(drive.editor.panel.choosing());
    try drive.send(tab);
    try std.testing.expectEqual(0, drive.editor.panel.listCursor(@backingInt(Field.authentication)));
    try drive.send(.{ .key_press = .{ .codepoint = vaxis.Key.down } });
    try drive.send(previous);
    try std.testing.expectEqual(1, drive.editor.panel.listCursor(@backingInt(Field.authentication)));

    _ = try drive.frame(46, 30);
    try drive.send(previous);
    try drive.send(previous);
    try drive.key(vaxis.Key.enter);
    try std.testing.expect(!drive.editor.panel.choosing());
    try std.testing.expectEqual(Authentication.command, drive.editor.form.authentication);
    try drive.row("Authentication");
    try drive.send(tab);
    try drive.key(vaxis.Key.enter);
    try std.testing.expectEqual(Authentication.keyless, drive.editor.form.authentication);
}

test "Connection rule rows validate, scroll and remove through the drawn picker" {
    var backend: TestBackend = .{ .want = undefined };
    var drive = try TestDriver.init(.add, &backend);
    defer drive.deinit();
    const page = drive.editor;
    page.backend.check = .{ .submit = TestBackend.checkDraft, .cancel = TestBackend.cancelCheck };
    try drive.row("Request format");
    try drive.row("By model");
    try std.testing.expect(try drive.previewDraws(46, "Use * to cover several models"));
    for ([_][]const u8{ "Save connection", "Test connection" }) |action| {
        try drive.row(action);
        try std.testing.expectEqual(form_core.first_rule, page.panel.selectedIndex());
        try std.testing.expect(try drive.previewDraws(46, "Enter a model name, such as claude-*"));
    }
    try std.testing.expectEqual(0, backend.checks + backend.submitted);
    try drive.paste("group-*");
    try drive.key(vaxis.Key.enter);
    try std.testing.expect(try drive.previewDraws(46, "Remove rule"));
    try drive.key(vaxis.Key.escape);
    try std.testing.expectEqual(0, backend.cancelled);
    for (0..16) |_| {
        try drive.key(vaxis.Key.down);
        try drive.key(vaxis.Key.down);
        try drive.row("Add rule");
        try drive.paste("exact");
    }
    _ = try drive.frame(40, 26);
    try std.testing.expect(page.panel.scroll > 0);
    try drive.key(vaxis.Key.enter);
    try drive.key(vaxis.Key.down);
    try drive.key(vaxis.Key.down);
    try drive.key(vaxis.Key.enter);
    try std.testing.expectEqual(16, page.form.rules.len);
    try std.testing.expectEqualStrings("group-*", page.form.rules[0].pattern);
}

test "Connection editor keeps a refused pattern paste blocked when another rule is removed" {
    const target = try testTarget();
    var backend: TestBackend = .{ .want = .{ .edit = .{ .expected = target.revision, .patch = .{ .formats = .{ .rules = &.{.{ .pattern = "kept-*", .family = .messages }} } } } } };
    var drive = try TestDriver.init(.{ .edit = .{ .target = target, .base_url = try .from("https://gateway.example"), .rules = &.{
        .{ .pattern = "gone-*", .family = .messages },
        .{ .pattern = "kept-*", .family = .messages },
    } } }, &backend);
    defer drive.deinit();
    const page = drive.editor;
    _ = try drive.frame(46, 30);
    try drive.row("kept-*");
    try drive.paste(&@as([@import("protocol.zig").max_model_bytes + 2]u8, @splat('a')));
    try std.testing.expect(page.patterns[1].rejected != null);
    try page.pickFormat(form_core.first_rule, RequestFormat.labels.len);
    try std.testing.expectEqual(1, page.form.rules.len);
    try drive.row("Save changes");
    try std.testing.expectEqual(0, backend.submitted);
    try std.testing.expectEqualStrings("Review the refused input.", page.issue.?);
    try drive.key(vaxis.Key.enter);
    try std.testing.expect(!page.panel.choosing());
    try std.testing.expectEqualStrings("kept-*", page.form.rules[0].pattern);
    try drive.row("Save changes");
    try std.testing.expectEqual(1, backend.submitted);
}

test "Connection editor keeps an open picker when a test finishes, except a format picker the test changed" {
    const target = try testTarget();
    for ([_]struct { []const u8, bool, usize }{ .{ "Authentication", true, 1 }, .{ "Request format", false, 1 }, .{ "Request format", true, 0 } }) |case| {
        var backend: TestBackend = .{ .want = .{ .edit = .{ .expected = target.revision, .patch = .{} } } };
        var drive = try TestDriver.init(.{ .edit = .{ .target = target, .base_url = try .from("https://gateway.example") } }, &backend);
        defer drive.deinit();
        const page = drive.editor;
        page.backend.check = .{ .submit = TestBackend.checkDraft, .cancel = TestBackend.cancelCheck };
        try drive.row("Test connection");
        try drive.row(case[0]);
        try std.testing.expect(page.panel.choosing());
        var result: check_frame.Result = .{ .listing = .available };
        result.append(.{ .model = try .from("a-one"), .codec = .@"open-responses/1", .answer = .accepted });
        if (case[2] == 1) result.append(.{ .model = try .from("b-two"), .codec = .@"anthropic-messages/1", .answer = .accepted });
        page.observed(result);
        try std.testing.expectEqual(case[2], page.form.rules.len);
        try std.testing.expectEqual(case[1], page.panel.choosing());
    }
}

test "Connection editor closes a rule's format picker only when Find formats changed that rule" {
    const target = try testTarget();
    for ([_]connection.Codec{ .@"anthropic-messages/1", .@"open-responses/1" }) |found| {
        var backend: TestBackend = .{ .want = .{ .edit = .{ .expected = target.revision, .patch = .{} } } };
        var drive = try TestDriver.init(.{ .edit = .{ .target = target, .base_url = try .from("https://gateway.example"), .rules = &.{.{ .pattern = "group-*", .family = .messages }} } }, &backend);
        defer drive.deinit();
        const page = drive.editor;
        page.backend.check = .{ .submit = TestBackend.checkDraft, .cancel = TestBackend.cancelCheck };
        try drive.row("Anthropic Messages");
        try std.testing.expect(page.panel.choosing());
        _ = page.form.updateCheck(.finding);
        var result: check_frame.Result = .{ .listing = .available };
        result.append(.{ .model = try .from("group-a"), .codec = found, .answer = .accepted });
        result.append(.{ .model = try .from("new-a"), .codec = .@"openai-chat-completions/1", .answer = .accepted });
        result.append(.{ .model = try .from("plain-a"), .codec = .@"open-responses/1", .answer = .accepted });
        page.observed(result);
        try std.testing.expectEqual(2, page.form.rules.len);
        try std.testing.expectEqual(found == .@"anthropic-messages/1", page.panel.choosing());
        if (found == .@"anthropic-messages/1") try std.testing.expectEqual(form_core.first_rule, page.panel.selectedIndex());
    }
}

test "Connection editor opens and keeps a saved pattern its input cannot hold" {
    const target = try testTarget();
    const rules = [_]Rule{ .{ .pattern = "odd\u{200b}-*", .family = .messages, .assignment = 0 }, .{ .pattern = " ", .family = .messages, .assignment = 1 } };
    var backend: TestBackend = .{ .want = .{ .edit = .{ .expected = target.revision, .patch = .{ .label = "Gateway v2" } } } };
    var drive = try TestDriver.init(.{ .edit = .{ .target = target, .base_url = try .from("https://gateway.example"), .rules = &rules } }, &backend);
    defer drive.deinit();
    _ = try drive.frame(46, 30);
    try drive.paste(" v2");
    drive.editor.panel.place(form_core.first_rule);
    try drive.send(.{ .key_press = .{ .codepoint = 'x', .text = "x" } });
    try std.testing.expectEqualStrings(rules[0].pattern, drive.editor.form.rules[0].pattern);
    try drive.row("Save changes");
    try std.testing.expectEqual(1, backend.submitted);
    drive.editor.form.submitted = false;
    try drive.editor.pickFormat(form_core.first_rule + 1, RequestFormat.labels.len);
    try std.testing.expectEqualStrings(rules[0].pattern, drive.editor.form.rules[0].pattern);
}

test "Connection editor keeps a catalog paste on its row when Find formats answers late" {
    const target = try testTarget();
    var backend: TestBackend = .{ .want = .{ .edit = .{ .expected = target.revision, .patch = .{} } } };
    var drive = try TestDriver.init(.{ .edit = .{ .target = target, .base_url = try .from("https://gateway.example"), .rules = &.{.{ .pattern = "*", .family = .responses }} } }, &backend);
    defer drive.deinit();
    const page = drive.editor;
    page.backend.check = .{ .submit = TestBackend.checkDraft, .cancel = TestBackend.cancelCheck };
    try drive.row("Test connection");
    var result: check_frame.Result = .{ .listing = .available };
    result.append(.{ .model = try .from("a-one"), .codec = .@"open-responses/1", .answer = .no_answer });
    page.observed(result);
    try drive.row("Find formats");
    try drive.row("Model catalog");
    try std.testing.expect(page.form.check == .finding);
    try drive.send(.paste_start);
    result.requests[0].answer = .accepted;
    result.append(.{ .model = try .from("b-two"), .codec = .@"anthropic-messages/1", .answer = .accepted });
    page.observed(result);
    try drive.send(.{ .key_press = .{ .codepoint = 'x', .text = "x" } });
    try drive.send(.paste_end);
    try std.testing.expectEqual(1, backend.cancelled_checks);
    try std.testing.expectEqual(null, page.form.changes());
    try std.testing.expectEqualStrings("x", page.catalog_provider.text());
}

test "Editing the URL before redraw retires Find formats but keeps Save changes" {
    const target = try testTarget();
    var backend: TestBackend = .{ .want = .{ .edit = .{ .expected = target.revision, .patch = .{} } } };
    var drive = try TestDriver.init(.{ .edit = .{
        .target = target,
        .base_url = try .from("http://127.0.0.1:410"),
        .keyless = true,
        .rules = &.{.{ .pattern = "*", .family = .responses }},
    } }, &backend);
    defer drive.deinit();
    drive.editor.backend.check = .{ .submit = TestBackend.checkDraft, .cancel = TestBackend.cancelCheck };
    try drive.row("Test connection");
    var result: check_frame.Result = .{ .listing = .available };
    result.append(.{ .model = try .from("one"), .codec = .@"open-responses/1", .answer = .no_answer });
    drive.editor.observed(result);
    try drive.row("Base URL");
    const surface = try drive.frame(46, 30);
    const find = try TestDriver.clickOn(surface, "Find formats");
    const save = try TestDriver.clickOn(surface, "Save changes");
    backend.want.edit.patch.base_url = "http://127.0.0.1:41017";
    try drive.send(.{ .key_press = .{ .codepoint = '1', .text = "1" } });
    try drive.send(.{ .key_press = .{ .codepoint = '7', .text = "7" } });
    try drive.send(find);
    try std.testing.expectEqual(1, backend.checks);
    try drive.send(save);
    try std.testing.expectEqual(1, backend.submitted);
}

test "Connection rule failure keeps the draft until Find formats and a successful answer" {
    const frame = @import("connection_check_frame.zig");
    const target = try testTarget();
    var backend: TestBackend = .{ .want = .{ .edit = .{ .expected = target.revision, .patch = .{} } } };
    var drive = try TestDriver.init(.{ .edit = .{ .target = target, .base_url = try .from("https://gateway.example"), .rules = &.{.{ .pattern = "group-*", .family = .messages }} } }, &backend);
    defer drive.deinit();
    const page = drive.editor;
    page.backend.check = .{ .submit = TestBackend.checkDraft, .cancel = TestBackend.cancelCheck };
    const size = (try drive.frame(40, 26)).size;
    try drive.row("Test connection");
    try std.testing.expectEqual(size, (try drive.frame(40, 26)).size);
    var result: frame.Result = .{ .listing = .available };
    result.append(.{ .model = try .from("group-a"), .codec = .@"anthropic-messages/1", .answer = .{ .rejected = .{ .status = 404, .report = .{} } } });
    page.observed(result);
    try std.testing.expectEqual(size, (try drive.frame(40, 26)).size);
    try std.testing.expectEqual(null, page.form.changes());
    try drive.row("Find formats");
    try std.testing.expect(page.form.check == .finding);
    result.requests[0].codec = .@"open-responses/1";
    result.requests[0].answer = .accepted;
    page.observed(result);
    try std.testing.expectEqual(1, page.form.changes().?.rules.len);
    try std.testing.expect(try drive.previewDraws(46, "group-* uses Open Responses."));
    try std.testing.expectEqual(2, backend.checks);
}

test "Settings file validates and saves an unsaved draft before opening the default Store" {
    const url = "http://localhost:8700/v1";
    var fixture: TestBackend = .{ .want_name = "gateway", .want = .{ .add = .{ .label = "Gateway", .base_url = url, .credential = .keyless } } };
    var drive = try TestDriver.init(.add, &fixture);
    defer drive.deinit();
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = home_buf[0..try tmp.dir.realPath(std.testing.io, &home_buf)];
    var store_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const store = try @import("preference_values.zig").defaultStore(home, &store_buf);
    const page = drive.editor;
    page.backend.file = .{
        .init = .{ .minimal = .{ .args = .{ .vector = &.{} }, .environ = .empty }, .arena = &drive.arena, .gpa = std.testing.allocator, .io = std.testing.io, .environ_map = &env, .preopens = .empty },
        .named = false,
        .store = store,
        .clipboard = &.{},
    };
    try drive.row("Edit settings file");
    try std.testing.expectEqualStrings("rui host settings --edit", page.command);
    page.backend.file.?.named = true;
    page.command = "";
    try page.prepareFile();
    try std.testing.expect(std.mem.startsWith(u8, page.command, "rui host settings --edit --store "));
    try std.testing.expect(std.mem.indexOf(u8, page.command, "/.local/share/rui/store") != null);
    page.backend.file.?.named = false;
    page.command = "";
    try page.prepareFile();
    try std.testing.expectEqualStrings(store, std.fs.path.dirname(page.file_path).?);
    try std.testing.expectEqualStrings("host.json", std.fs.path.basename(page.file_path));
    _ = try drive.frame(40, 26);
    try std.testing.expect(std.mem.indexOf(u8, page.panel.props.status_spans[0].text, "/\nhost.json\n") != null);
    var tiny: [8]u8 = undefined;
    var full: std.Io.Writer = .{ .buffer = &tiny, .vtable = &.{ .drain = std.Io.Writer.failingDrain, .flush = std.Io.Writer.noopFlush } };
    page.backend.file.?.clipboard = &.{ .out = &full };
    try drive.row("Copy command");
    try std.testing.expectEqualStrings("Could not copy. Try again.", page.file.dialog.?);
    page.backend.file.?.clipboard = &.{};
    try drive.row("Copy command");
    try std.testing.expectEqualStrings("Copied", page.file.dialog.?);
    try drive.key(vaxis.Key.escape);
    try std.testing.expect(page.file == .hidden);
    try std.testing.expectEqual(0, fixture.cancelled);
    try drive.row("Edit settings file");
    try drive.row("Save connection and open file");
    try std.testing.expect(page.file == .hidden);
    try std.testing.expectEqual(0, fixture.submitted);
    try std.testing.expectEqual(@backingInt(Field.label), page.panel.selectedIndex());
    try drive.paste("Gateway");
    try drive.key(vaxis.Key.enter);
    try drive.paste(url);
    try drive.row("Edit settings file");
    try drive.row("Save connection and open file");
    try std.testing.expectEqual(1, fixture.submitted);
    try std.testing.expect(page.file == .saving);
    try std.testing.expectEqualStrings("gateway", page.file.saving.slice());
}

test "Settings file saves unsaved changes to a saved connection before opening" {
    const target = try testTarget();
    var backend: TestBackend = .{ .want = .{ .edit = .{ .expected = target.revision, .patch = .{ .label = "Gateway v2" } } } };
    var drive = try TestDriver.init(.{ .edit = .{ .target = target, .base_url = try .from("https://gateway.example") } }, &backend);
    defer drive.deinit();
    const page = drive.editor;
    try std.testing.expect(!page.unsaved());
    try std.testing.expectEqualStrings("Open file", page.actionWord(.open));
    _ = try drive.frame(46, 30);
    try drive.paste(" v2");
    try std.testing.expectEqualStrings("Save changes and open file", page.actionWord(.open));
    try page.perform(.save_open);
    try std.testing.expectEqual(1, backend.submitted);
    try std.testing.expect(page.committed());
    try std.testing.expect(page.file == .opening);
}

test "Connection results keep action positions, shorten long names and paint only failures in the failure role" {
    var backend: TestBackend = .{ .want = undefined };
    var drive = try TestDriver.init(.{ .edit = .{ .target = try testTarget(), .base_url = try .from("https://gateway.example"), .rules = &.{.{ .pattern = "long-*", .family = .messages }} } }, &backend);
    defer drive.deinit();
    const page = drive.editor;
    page.backend.check = .{ .submit = TestBackend.checkDraft, .cancel = TestBackend.cancelCheck };
    page.look.failure = .{ .bold = true };
    page.look.style.quiet = .{ .dim = true };
    var result: check_frame.Result = .{ .listing = .available };
    result.append(.{ .model = try .from("plain"), .codec = .@"open-responses/1", .answer = .accepted });
    result.append(.{ .model = try .from("long-model-identifier-with-many-characters"), .codec = .@"anthropic-messages/1", .answer = .{ .rejected = .{ .status = 404, .report = .ofMessage("Unknown path") } } });
    for ([_]u16{ 40, 72 }) |width| {
        page.updateCheck(.invalidate);
        const before = (try TestDriver.clickOn(try drive.frame(width, 26), "Save changes")).mouse;
        page.updateCheck(.submitted);
        const running = try drive.frame(width, 26);
        try std.testing.expectEqual(before.row, (try TestDriver.clickOn(running, "Save changes")).mouse.row);
        page.observed(result);
        const shown = try drive.frame(width, 26);
        try std.testing.expectEqual(before.row, (try TestDriver.clickOn(shown, "Save changes")).mouse.row);
        const failed = (try TestDriver.clickOn(shown, "HTTP 404 Unknown path")).mouse;
        const ok = (try TestDriver.clickOn(shown, "Accepted")).mouse;
        try std.testing.expectEqual(failed.row + 1, ok.row);
        try std.testing.expectEqual(failed.col, ok.col);
        try std.testing.expect(shown.readCell(@intCast(failed.col), @intCast(failed.row)).style.eql(page.look.failure));
        try std.testing.expect(shown.readCell(@intCast(ok.col), @intCast(ok.row)).style.eql(page.look.style.quiet));
        try std.testing.expect(shown.readCell(3, @intCast(failed.row)).style.eql(page.look.style.ground));
        try std.testing.expectEqualStrings(glyphs.of(true).ellipsis, shown.readCell(if (width == 40) 14 else 16, @intCast(failed.row)).char.grapheme);
        try std.testing.expect(!try drive.previewDraws(width, "Other models use"));
    }
}

test "Connection results stay in view under many saved rules" {
    var backend: TestBackend = .{ .want = undefined };
    var rules: [24]Rule = @splat(.{ .pattern = "some-longer-group-name-*", .family = .messages });
    rules[23].pattern = "late-*";
    for ([_]u16{ 40, 72 }) |width| {
        var drive = try TestDriver.init(.{ .edit = .{ .target = try testTarget(), .base_url = try .from("https://gateway.example"), .rules = &rules } }, &backend);
        defer drive.deinit();
        const page = drive.editor;
        page.backend.check = .{ .submit = TestBackend.checkDraft, .cancel = TestBackend.cancelCheck };
        var result: check_frame.Result = .{ .listing = .available };
        result.append(.{ .model = try .from("late-one"), .codec = .@"open-responses/1", .answer = .accepted });
        for ([_][]const u8{ "a", "b", "c", "d", "e" }) |id| {
            result.append(.{ .model = try .from(id), .codec = .@"open-responses/1", .answer = .{ .rejected = .{ .status = 404, .report = .{} } } });
        }
        _ = page.form.updateCheck(.finding);
        page.observed(result);
        const shown = try drive.frame(width, 26);
        _ = try TestDriver.clickOn(shown, "HTTP 404");
        _ = try TestDriver.clickOn(shown, "Accepted");
        _ = try TestDriver.clickOn(shown, "Save changes");
    }
}

test "Find formats takes focus after the fixed actions without moving any of them" {
    var backend: TestBackend = .{ .want = undefined };
    const Point = struct { i16, i16 };
    const Case = struct { width: u16, save: Point, check: Point, file: Point, remove: ?Point = null, find: Point };
    for ([_]Case{
        .{ .width = 40, .save = .{ 3, 18 }, .check = .{ 3, 19 }, .file = .{ 3, 20 }, .find = .{ 3, 21 } },
        .{ .width = 72, .save = .{ 3, 21 }, .check = .{ 21, 21 }, .file = .{ 39, 21 }, .find = .{ 60, 21 } },
        .{ .width = 40, .save = .{ 3, 18 }, .check = .{ 3, 19 }, .file = .{ 3, 20 }, .remove = .{ 24, 20 }, .find = .{ 3, 21 } },
        .{ .width = 72, .save = .{ 3, 20 }, .check = .{ 18, 20 }, .file = .{ 36, 20 }, .remove = .{ 57, 20 }, .find = .{ 3, 21 } },
        .{ .width = 80, .save = .{ 3, 21 }, .check = .{ 18, 21 }, .file = .{ 36, 21 }, .remove = .{ 57, 21 }, .find = .{ 66, 21 } },
    }) |case| {
        const saved = case.remove != null;
        var drive = try TestDriver.init(if (saved) .{ .edit = .{ .target = try testTarget(), .base_url = try .from("https://gateway.example") } } else .add, &backend);
        defer drive.deinit();
        const page = drive.editor;
        page.backend.check = .{ .submit = TestBackend.checkDraft, .cancel = TestBackend.cancelCheck };
        page.backend.file = .{ .init = undefined, .store = "/tmp/example", .named = false, .clipboard = &.{} };
        try page.loadPatterns(&.{.{ .pattern = "group-*", .family = .messages }});
        var result: check_frame.Result = .{ .listing = .available };
        result.append(.{ .model = try .from("group-x"), .codec = .@"anthropic-messages/1", .answer = .no_answer });
        for ([_]enum { idle, testing, failed }{ .idle, .testing, .failed }) |phase| {
            if (phase == .testing) page.updateCheck(.submitted);
            if (phase == .failed) page.observed(result);
            const surface = try drive.frame(case.width, 26);
            for ([_][]const u8{ if (saved) "Save changes" else "Save connection", "Test connection", "Edit settings file", "Remove", "Find formats" }, [_]?Point{ case.save, case.check, case.file, case.remove, if (phase == .failed) case.find else null }) |label, point| {
                if (point) |expected| {
                    const at = (try TestDriver.clickOn(surface, label)).mouse;
                    try std.testing.expectEqual(expected, Point{ at.col, at.row });
                } else try std.testing.expectError(error.ControlNotDrawn, TestDriver.clickOn(surface, label));
            }
            if (phase == .failed) {
                try std.testing.expectEqual(.single, surface.readCell(@intCast(case.find[0]), @intCast(case.find[1])).style.ul_style);
                try std.testing.expectEqual(Action.find, page.drawn_actions.?[page.panel.selectedIndex() - page.fields.len]);
            }
        }
    }
}

test "settings commands only quote Store paths with shell syntax" {
    for ([_]struct { path: []const u8, expected: []const u8 }{
        .{ .path = "/home/user/.rui-store", .expected = "/home/user/.rui-store" },
        .{ .path = "/tmp/my store", .expected = "$'/tmp/my store'" },
        .{ .path = "/tmp/$USER", .expected = "$'/tmp/$USER'" },
    }) |case| {
        var storage: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&storage);
        try writeStore(&writer, case.path);
        try std.testing.expectEqualStrings(case.expected, writer.buffered());
    }
}
