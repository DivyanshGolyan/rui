//! Settings' custom endpoint form. The caller owns the local target, worker, and publication outcome.
const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const Panel = @import("widgets/Panel.zig");
const Editor = @import("DraftEditor.zig");
const panel_editor = @import("panel_editor.zig");
const line = @import("widgets/cell_line.zig");
const connection = @import("connection.zig");
const host = @import("host_start.zig");
const Bounded = @import("bounded.zig").Bounded;
const endpoint_bytes = @import("endpoint_value.zig").max_endpoint_bytes;
const Failure = @import("start_report.zig").Failure;
const Self = @This();

pub const Target = struct {
    name: connection.Name,
    label: Bounded(connection.max_label_bytes),
    revision: host.SavedRevision,
};

pub const Screen = union(enum) {
    add,
    edit: struct {
        target: Target,
        base_url: Bounded(endpoint_bytes),
        responses_path: ?Bounded(endpoint_bytes) = null,
        keyless: bool = false,
    },
    remove: Target,

    fn target(self: *const Screen) ?*const Target {
        return switch (self.*) {
            .add => null,
            .edit => &self.edit.target,
            .remove => &self.remove,
        };
    }
};

pub const Backend = struct {
    context: *anyopaque,
    /// Copy the change synchronously into the caller's worker. Pasted keys need wipe-on-release custody.
    /// A successful return transfers custody to the worker. The form clears its credential input then.
    submit: *const fn (*anyopaque, connection.Name, host.ConnectionChange) anyerror!void,
    cancel: *const fn (*anyopaque) void,
    check: ?struct {
        submit: *const fn (*anyopaque, connection.Name, host.ConnectionChange) anyerror!void,
        cancel: *const fn (*anyopaque) void,
    } = null,
};

pub const Look = struct { style: Panel.Style = .{}, unicode: bool = true };

const Field = enum { id, label, url, authentication, source };
const Authentication = enum {
    keep,
    keyless,
    pasted_key,
    file,
    environment,
    command,

    const labels = [_][]const u8{ "Keep current source", "No credentials", "API key", "Key file", "Environment variable", "Command" };

    fn sourceLabel(self: Authentication) ?[]const u8 {
        return switch (self) {
            .keep, .keyless => null,
            .pasted_key => "API key",
            .file => "Absolute path",
            .environment => "Variable name",
            .command => "Key command",
        };
    }

    fn masked(self: Authentication) bool {
        return self == .pasted_key or self == .command;
    }
};

screen: Screen,
backend: Backend,
look: Look,
panel: Panel = .{},
fields: [std.enums.values(Field).len]Panel.Field = undefined,
action_words: [3][]const u8 = undefined,
id_bank: [connection.max_name_bytes]u8 = undefined,
label_bank: [connection.max_label_bytes]u8 = undefined,
url_bank: [endpoint_bytes]u8 = undefined,
// Descriptor text is bounded by the Host's whole entry. Pasted keys are validated by the save owner.
source_bank: [connection.max_document_bytes]u8 = undefined,
id: Editor = undefined,
label: Editor = undefined,
url: Editor = undefined,
source: Editor = undefined,
authentication: Authentication,
label_kept_outside_editor: bool = false,
paste: union(enum) { idle, discard, field: Field } = .idle,
submitted: bool = false,
check: union(enum) { idle, pending, finished: []const u8 } = .idle,
issue: ?[]const u8 = null,
failure: ?Failure = null,

pub fn create(gpa: std.mem.Allocator, screen: Screen, backend: Backend, look: Look) !*Self {
    const self = try gpa.create(Self);
    errdefer self.destroy(gpa);
    self.* = .{ .screen = screen, .backend = backend, .look = look, .authentication = if (screen == .add) .keyless else .keep };
    self.id = .initLocked(&self.id_bank, .pastes_only);
    self.label = .initLocked(&self.label_bank, .pastes_only);
    self.url = .initLocked(&self.url_bank, .pastes_only);
    self.wipeSource();
    if (self.screen.target()) |target| {
        self.panel.selected = if (screen == .remove) self.fields.len else @backingInt(Field.label);
        if (screen == .edit) {
            const label = target.label.slice();
            self.label_kept_outside_editor = self.label.set(label, label.len) != null;
        }
    }
    if (screen == .edit) {
        const url = self.screen.edit.base_url.slice();
        if (self.url.set(url, url.len) != null) return error.InvalidConnectionUrl;
    }
    return self;
}

pub fn destroy(self: *Self, gpa: std.mem.Allocator) void {
    self.updateCheck(.invalidate);
    self.wipeSource();
    gpa.destroy(self);
}

/// A definite refusal allows a correction. An ambiguous result stays with the caller's original publication.
pub fn reject(self: *Self, failure: Failure) void {
    self.issue = null;
    self.failure = failure;
    self.submitted = false;
}

pub fn checked(self: *Self, words: ?[]const u8) void {
    self.updateCheck(.{ .answered = words });
}

const CheckEvent = union(enum) { invalidate, submitted, failed_to_submit, answered: ?[]const u8 };

fn updateCheck(self: *Self, change: CheckEvent) void {
    self.check = switch (change) {
        .invalidate => clear: {
            if (self.check == .pending) self.backend.check.?.cancel(self.backend.context);
            break :clear .idle;
        },
        .submitted => .pending,
        .failed_to_submit => .{ .finished = "Could not start the connection test. Try again." },
        .answered => |words| if (self.check == .pending) if (words) |message| .{ .finished = message } else .idle else self.check,
    };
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
    if (self.submitted or self.screen == .remove) return null;
    return switch (field) {
        .id => if (self.screen == .add) &self.id else null,
        .label => &self.label,
        .url => &self.url,
        .authentication => null,
        .source => if (self.authentication.sourceLabel() != null) &self.source else null,
    };
}

fn activeEditor(self: *Self) ?Field {
    const selected = self.panel.selectedIndex();
    if (self.panel.choice != null or selected >= self.fields.len) return null;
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

fn cancel(self: *Self) void {
    self.updateCheck(.invalidate);
    self.wipeSource();
    self.backend.cancel(self.backend.context);
}

fn event(raw: *anyopaque, ctx: *vxfw.EventContext, input: vxfw.Event) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    switch (input) {
        .tick => return,
        .paste_start => {
            if (self.paste == .idle) {
                self.paste = if (self.activeEditor()) |field| .{ .field = field } else .discard;
                if (self.paste == .field) _ = self.edit(self.paste.field, input, true);
            }
            return ctx.consumeEvent();
        },
        .paste_end, .focus_out => {
            if (self.paste == .field) _ = self.edit(self.paste.field, input, false);
            if (input == .paste_end) self.paste = .idle else if (self.paste != .idle) self.paste = .discard;
            return ctx.consumeAndRedraw();
        },
        else => {},
    }
    if (self.paste != .idle) {
        if (input == .key_press and self.paste == .field) _ = self.edit(self.paste.field, input, true);
        return ctx.consumeAndRedraw();
    }
    if (self.submitted) return ctx.consumeEvent();
    if (input == .key_press) {
        const key = input.key_press;
        if (key.matchExact(vaxis.Key.escape, .{}) or key.matchExact('g', .{ .ctrl = true })) {
            if (self.panel.choice != null) self.panel.closeChoice() else self.cancel();
            return ctx.consumeAndRedraw();
        }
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
        // Enter acts on a control from the currently drawn frame, including its exact removal target.
        if (key.matchExact(vaxis.Key.enter, .{})) {
            const choice = self.panel.choice;
            const index = if (choice) |open| open.selected else self.panel.selectedIndex();
            for (self.panel.targets) |target| {
                if (target.index == index and target.choice == (choice != null)) break;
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
        const first: usize = if (self.screen == .add) 1 else 0;
        self.panel.openChoice(Authentication.labels[first..], @backingInt(self.authentication) - first);
    } else if (index >= self.fields.len) {
        const at = index - self.fields.len;
        const cancel_index: usize = if (self.screen == .remove) 0 else if (self.backend.check != null) 2 else 1;
        if (at == cancel_index) self.cancel() else try self.perform(if (self.screen != .remove and at == 1) .check else .save);
    }
}

fn pick(raw: *anyopaque, _: *vxfw.EventContext, _: usize, index: usize) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    const mode: Authentication = @fromBackingInt(@intCast(index + @as(usize, if (self.screen == .add) 1 else 0)));
    if (mode != self.authentication) {
        self.updateCheck(.invalidate);
        self.wipeSource();
        self.authentication = mode;
        // Tab can traverse the form before the selected source is painted.
        self.fields[@backingInt(Field.source)].visible = mode.sourceLabel() != null;
        self.issue = null;
        self.failure = null;
    }
}

const Action = enum { save, check };

fn perform(self: *Self, action: Action) !void {
    if (action == .check and self.check == .pending) return;
    if (self.screen != .remove) for ([_]Field{ .id, .label, .url, .source }) |field| {
        const input = self.editor(field) orelse continue;
        if (input.rejected != null) {
            self.panel.select(@backingInt(field));
            self.issue = "Review the refused input.";
            return;
        }
    };
    const name = if (self.screen.target()) |target| target.name else connection.Name.parse(self.id.text()) orelse {
        self.panel.select(@backingInt(Field.id));
        self.issue = "Use 1–16 lowercase letters, digits or hyphens, starting with a letter.";
        return;
    };
    const text = self.source.text();
    const credential: ?host.CredentialEdit = switch (self.authentication) {
        .keep => null,
        .keyless => .keyless,
        .pasted_key => .{ .pasted_key = @import("api_key.zig").trimNewline(text) },
        .file => .{ .file = text },
        .environment => .{ .environment = text },
        .command => .{ .command = text },
    };
    const label = self.labelValue();
    const url = self.url.text();
    const change: host.ConnectionChange = switch (self.screen) {
        .add => .{ .add = .{ .label = label, .base_url = url, .credential = credential.? } },
        .edit => |saved| .{ .edit = .{ .expected = saved.target.revision, .patch = .{
            .label = if (saved.target.label.eql(label)) null else label,
            .base_url = if (saved.base_url.eql(url)) null else url,
            .credential = credential,
        } } },
        .remove => |target| .{ .remove = target.revision },
    };
    self.updateCheck(.invalidate);
    self.issue = null;
    self.failure = null;
    switch (action) {
        .check => {
            const start_check = self.backend.check orelse return;
            start_check.submit(self.backend.context, name, change) catch {
                self.updateCheck(.failed_to_submit);
                return;
            };
            self.updateCheck(.submitted);
        },
        .save => {
            try self.backend.submit(self.backend.context, name, change);
            self.submitted = true;
            self.wipeSource();
        },
    }
}

fn labelValue(self: *const Self) []const u8 {
    const edited = self.label.text();
    if (self.screen == .remove or (self.label_kept_outside_editor and edited.len == 0)) return self.screen.target().?.label.slice();
    return edited;
}

fn view(ctx: vxfw.DrawContext, input: *const Editor, masked: bool, focused: bool, width: u16) !line.Viewport {
    if (width == 0) return .{ .text = "", .caret = 0 };
    if (!masked) {
        const text = input.text();
        if (focused) return line.viewport(ctx, text, input.cursor(), width, .codepoint);
        const visible = line.fit(ctx, text, width).text;
        if (visible.len == text.len) return .{ .text = visible, .caret = 0 };
        const ellipsis = "..."[0..@min(width, 3)];
        const prefix = line.fit(ctx, text, width - @as(u16, @intCast(ellipsis.len))).text;
        return .{ .text = try std.fmt.allocPrint(ctx.arena, "{s}{s}", .{ prefix, ellipsis }), .caret = 0 };
    }
    const caret: u16 = @intCast(@min(input.cursor(), width - 1));
    const start = input.cursor() - caret;
    const mask = try ctx.arena.alloc(u8, @min(width, input.text().len - start));
    @memset(mask, '*');
    return .{ .text = mask, .caret = caret };
}

fn requestPreview(self: *const Self, ctx: vxfw.DrawContext) std.mem.Allocator.Error!?[]const u8 {
    const path = switch (self.screen) {
        .add => connection.Family.responses.defaultPath(),
        .edit => if (self.screen.edit.responses_path) |*path| path.slice() else return null,
        .remove => return null,
    };
    const keyless = switch (self.authentication) {
        .keyless => true,
        .keep => self.screen.edit.keyless,
        else => false,
    };
    var buffer: [endpoint_bytes]u8 = undefined;
    const request = connection.previewResponsesUrl(&buffer, self.url.text(), path, keyless) orelse return null;
    const prefix = "Request URL: ";
    const width = ctx.max.size().width -| 3;
    if (width <= prefix.len) return null;
    // Keep room for the form even at the Host's full URL bound.
    const limit: u16 = @intCast(@min(@as(usize, width) * 2 - prefix.len, std.math.maxInt(u16)));
    const visible = line.fit(ctx, request, limit).text;
    if (visible.len == request.len) return try std.fmt.allocPrint(ctx.arena, "{s}{s}", .{ prefix, request });
    const ellipsis = "...";
    const suffix = line.viewport(ctx, request, request.len, limit - @as(u16, ellipsis.len) + 1, .codepoint).text;
    return try std.fmt.allocPrint(ctx.arena, "{s}{s}{s}", .{ prefix, ellipsis, suffix });
}

fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *Self = @ptrCast(@alignCast(raw));
    const width = Panel.valueWidth(ctx.max.size().width);
    const target = self.screen.target();
    const removing = self.screen == .remove;
    const source_label = self.authentication.sourceLabel();
    self.fields = .{
        .{ .label = "Route ID", .value = if (target) |saved| saved.name.slice() else "", .selectable = self.screen == .add },
        .{ .label = "Name", .value = self.labelValue(), .selectable = !removing },
        .{ .label = "Base URL", .value = self.url.text(), .visible = !removing },
        .{ .label = "Authentication", .value = Authentication.labels[@backingInt(self.authentication)], .visible = !removing },
        .{ .label = source_label orelse "", .value = "", .visible = !removing and source_label != null },
    };
    var caret: ?struct { field: usize, col: u16 } = null;
    const active = self.activeEditor();
    for (std.enums.values(Field), &self.fields) |field, *row| {
        if (self.submitted) row.selectable = false;
        if (self.editor(field)) |input| {
            const shown = try view(ctx, input, field == .source and self.authentication.masked(), active == field, width);
            if (field != .label or !self.label_kept_outside_editor or input.text().len != 0) row.value = shown.text;
            if (active == field and width > 0) caret = .{ .field = @backingInt(field), .col = Panel.value_column + shown.caret };
        }
    }
    const subtitle: ?[]const u8 = if (self.submitted) "Saving to Host settings..." else self.issue orelse if (self.failure) |*failure|
        failure.message.slice()
    else if (removing) @as(?[]const u8, "Chats stay readable. This route stops serving after the saved change is applied.") else switch (self.check) {
        .idle => try self.requestPreview(ctx),
        .pending => "Testing connection…",
        .finished => |message| message,
    };
    const save_label = if (self.screen == .add) "Save connection" else "Save changes";
    const offers_check = !removing and self.backend.check != null;
    const test_label = if (self.check == .pending) "Testing…" else "Test connection";
    self.action_words = if (removing) .{ "Cancel", "Remove connection", "" } else .{ save_label, if (offers_check) test_label else "Cancel", "Cancel" };
    const actions = self.action_words[0..if (self.submitted) @as(usize, 0) else if (offers_check) 3 else 2];
    // The action row starts at column 3 and leaves five cells between buttons.
    var action_width: usize = 3 + 5 * (actions.len -| 1);
    for (actions) |action| action_width += ctx.stringWidth(action);
    self.panel.present(.{
        .title = switch (self.screen) {
            .add => "Add custom endpoint",
            .edit => "Edit connection",
            .remove => "Remove connection?",
        },
        .subtitle = subtitle,
        .top_rule = false,
        .unicode = self.look.unicode,
        .style = self.look.style,
        .fields = &self.fields,
        .actions = actions,
        .stacked_actions = actions.len == 3 and action_width > ctx.max.size().width,
        .userdata = self,
        .on_activate = activate,
        .on_pick = pick,
    });
    var surface = try self.panel.widget().draw(ctx);
    surface.widget = self.widget();
    if (caret) |position| if (self.panel.fieldRow(position.field)) |row| {
        surface.cursor = .{ .row = row, .col = position.col };
    };
    return surface;
}

const TestDriver = struct {
    editor: *Self,
    arena: std.heap.ArenaAllocator,

    fn init(screen: Screen, fixture: *TestBackend) !TestDriver {
        return .{
            .editor = try create(std.testing.allocator, screen, .{ .context = fixture, .submit = TestBackend.submit, .cancel = TestBackend.cancel }, .{}),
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
        for (surface.children) |child| {
            var text: std.Io.Writer.Allocating = .init(self.arena.allocator());
            for (0..child.surface.size.height) |row_index| {
                for (0..child.surface.size.width) |col| {
                    try text.writer.writeAll(child.surface.readCell(@intCast(col), @intCast(row_index)).char.grapheme);
                }
            }
            if (std.mem.indexOf(u8, text.written(), request) != null) return true;
        }
        return false;
    }

    fn row(self: *TestDriver, label: []const u8) !void {
        const surface = try self.frame(46, 30);
        for (0..surface.size.height) |y| {
            var line_bytes: [46]u8 = @splat(' ');
            for (&line_bytes, 0..) |*byte, x| {
                const grapheme = surface.readCell(@intCast(x), @intCast(y)).char.grapheme;
                if (grapheme.len == 1) byte.* = grapheme[0];
            }
            if (std.mem.indexOf(u8, &line_bytes, label)) |x| {
                try self.send(.{ .mouse = .{ .row = @intCast(y), .col = @intCast(x), .button = .left, .type = .press, .mods = .{} } });
                _ = try self.frame(46, 30);
                return;
            }
        }
        return error.ControlNotDrawn;
    }
};

const TestBackend = struct {
    want_name: []const u8 = "edge-1",
    want: host.ConnectionChange,
    submitted: usize = 0,
    cancelled: usize = 0,
    checks: usize = 0,
    cancelled_checks: usize = 0,

    fn checkDraft(raw: *anyopaque, name: connection.Name, change: host.ConnectionChange) !void {
        const self: *TestBackend = @ptrCast(@alignCast(raw));
        try std.testing.expectEqualStrings(self.want_name, name.slice());
        try std.testing.expectEqualDeep(self.want, change);
        self.checks += 1;
    }

    fn cancelCheck(raw: *anyopaque) void {
        const self: *TestBackend = @ptrCast(@alignCast(raw));
        self.cancelled_checks += 1;
    }

    fn submit(raw: *anyopaque, name: connection.Name, change: host.ConnectionChange) !void {
        const self: *TestBackend = @ptrCast(@alignCast(raw));
        try std.testing.expectEqualStrings(self.want_name, name.slice());
        try std.testing.expectEqualDeep(self.want, change);
        self.submitted += 1;
    }

    fn cancel(raw: *anyopaque) void {
        const self: *TestBackend = @ptrCast(@alignCast(raw));
        self.cancelled += 1;
    }
};

fn testTarget() !Target {
    return .{ .name = connection.Name.parse("edge-1").?, .label = try .from("Gateway"), .revision = @splat(42) };
}

test "Connection editor adds each Host credential mode from a visible form" {
    const cases: []const struct { name: []const u8, input: []const u8, credential: host.CredentialEdit } = &.{
        .{ .name = "No credentials", .input = "", .credential = .keyless },
        .{ .name = "API key", .input = "example-secret-key\n", .credential = .{ .pasted_key = "example-secret-key" } },
        .{ .name = "Key file", .input = "/var/keys/gateway", .credential = .{ .file = "/var/keys/gateway" } },
        .{ .name = "Environment variable", .input = "GATEWAY_KEY", .credential = .{ .environment = "GATEWAY_KEY" } },
        .{ .name = "Command", .input = "read-gateway-key --account work", .credential = .{ .command = "read-gateway-key --account work" } },
    };
    for (cases) |case| {
        const url = if (case.credential == .keyless) "http://localhost:8700/v1" else "https://gateway.example/v1";
        var fixture: TestBackend = .{ .want = .{ .add = .{ .label = "Gateway", .base_url = url, .credential = case.credential } } };
        var drive = try TestDriver.init(.add, &fixture);
        defer drive.deinit();
        _ = try drive.frame(46, 30);
        try drive.paste("edge-1");
        try drive.key(vaxis.Key.tab);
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
        try drive.row("Save connection");
        try drive.key(vaxis.Key.enter);
        try std.testing.expectEqual(@as(usize, 1), fixture.submitted);
        try std.testing.expectEqualSlices(u8, &@as([connection.max_document_bytes]u8, @splat(0)), &drive.editor.source_bank);
    }
}

test "Connection editor previews the default or preserved request path while the URL changes" {
    var fixture: TestBackend = .{ .want = undefined };
    var add = try TestDriver.init(.add, &fixture);
    defer add.deinit();
    _ = try add.frame(46, 30);
    try add.key(vaxis.Key.tab);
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
        .responses_path = try .from("/custom/respond"),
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
    const truncated = url[0 .. width - 3] ++ "...";
    for ([_]u16{ 46, 140 }) |columns| {
        const surface = try drive.frame(columns, 30);
        const row = drive.editor.panel.fieldRow(@backingInt(Field.url)).?;
        const expected: []const u8 = if (columns == 46) truncated else url;
        for (expected, 0..) |byte, col| {
            try std.testing.expectEqualStrings(&.{byte}, surface.readCell(Panel.value_column + @as(u16, @intCast(col)), row).char.grapheme);
        }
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
    try std.testing.expect(drive.editor.check == .pending);
    try drive.paste(" ");
    try std.testing.expectEqual(@as(usize, 1), fixture.cancelled_checks);
    drive.editor.checked("Model list available.");
    try std.testing.expect(drive.editor.check == .idle);
    try drive.key(vaxis.Key.backspace);
    try drive.row("Test connection");
    try std.testing.expectEqual(@as(usize, 2), fixture.checks);
    drive.editor.checked("Model list available.");
    try std.testing.expectEqualStrings("Model list available.", drive.editor.check.finished);
    try drive.row("Save changes");
    try std.testing.expectEqual(@as(usize, 1), fixture.submitted);
}
