const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const glyphs = @import("widgets/glyphs.zig");
const keypress = @import("keypress.zig");
const Panel = @import("widgets/Panel.zig");
const Caps = @import("terminal.zig").Caps;
const form = @import("mcp_form.zig");
const Bounded = @import("bounded.zig").Bounded;
const settings = @import("host_settings.zig");
const Self = @This();

pub const heading = "MCP servers";
pub const Backend = struct {
    clipboard: *const @import("Clipboard.zig") = &.{},
    allocator: std.mem.Allocator,
    context: *anyopaque,
    submit: *const fn (*anyopaque, []const u8) anyerror!void,
    open_link: *const fn (*anyopaque, []const u8) anyerror!void,
};

const Server = struct {
    name: []const u8,
    enabled: bool,
    transport: form.Transport,
    url: ?[]const u8 = null,
    command: ?[]const u8 = null,
    status: enum { connected, connecting, disconnected, disabled, authentication_required },
    auth: form.Auth,
    tools: usize,
    left_out: usize,
    tool_names: []const []const u8 = &.{},
    @"error": ?[]const u8 = null,
    config: ?form.Config = null,

    fn state(self: Server) []const u8 {
        return switch (self.status) {
            .authentication_required => "Sign in required",
            .connected => "Connected",
            .connecting => "Connecting",
            .disconnected => "Disconnected",
            .disabled => "Disabled",
        };
    }
};
const Reply = struct {
    servers: []const Server = &.{},
    authorization_url: ?[]const u8 = null,
    @"error": ?[]const u8 = null,
};
const Snapshot = std.json.Parsed(Reply);
const Operation = enum { list, get, add, update, disable, enable, reload, remove, sign_in, sign_out };
const View = union(enum) { list, detail, tools: Panel.KeyList, edit: *form.Draft, confirm: Operation };
const Action = union(enum) {
    server,
    add,
    review,
    advanced,
    edit,
    tools,
    run: Operation,
    confirm: Operation,
    save,
    cancel,
    browser,
    copy,
};

backend: ?Backend = null,
panel: Panel = .{},
view: View = .list,
pending: ?Operation = null,
list: ?Snapshot = null,
detail: ?Snapshot = null,
link: ?[]const u8 = null,
name: Bounded(settings.max_mcp_name_bytes) = .{},
notice: ?[]const u8 = null,
problem: Bounded(1024) = .{},
changed: bool = false,
last_read: ?u64 = null,
pasting: bool = false,
fields: []Panel.Field = &.{},
actions: []?Action = &.{},
count: usize = 0,
restore_action: ?Action = null,

pub fn open(self: *Self, backend: ?Backend) void {
    self.backend = backend;
    self.ask(.list);
}

pub fn close(self: *Self) void {
    if (self.list) |snapshot| snapshot.deinit();
    if (self.detail) |snapshot| snapshot.deinit();
    if (self.view == .edit) self.view.edit.destroy(self.backend.?.allocator);
    self.clearLink();
    self.* = .{ .pending = self.pending };
}

fn clearLink(self: *Self) void {
    if (self.link) |url| self.backend.?.allocator.free(url);
    self.link = null;
}

fn servers(self: *const Self) []const Server {
    return if (self.list) |snapshot| snapshot.value.servers else &.{};
}

fn selected(self: *const Self) ?Server {
    if (self.detail) |detail| return detail.value.servers[0];
    for (self.servers()) |server| if (self.name.eql(server.name)) return server;
    return null;
}

fn selectName(self: *Self) void {
    for (self.servers(), 0..) |server, at| if (self.name.eql(server.name)) return self.panel.place(at);
    self.panel.place(0);
}

fn show(self: *Self, view: View) void {
    if (self.view == .edit) self.view.edit.destroy(self.backend.?.allocator);
    self.view = view;
    self.panel = .{};
    self.pasting = false;
    self.notice = null;
    self.count = 0;
    self.restore_action = null;
    if (view == .list) {
        if (self.detail) |detail| detail.deinit();
        self.detail = null;
        self.clearLink();
        self.selectName();
    }
}

const Availability = enum { ready, refreshing, waiting };

fn availability(self: *const Self) Availability {
    return switch (self.pending orelse return .ready) {
        .list, .get => .refreshing,
        else => .waiting,
    };
}

pub fn back(self: *Self) bool {
    if (self.availability() == .waiting) return true;
    switch (self.view) {
        .list => return false,
        .detail => {
            self.show(.list);
            self.ask(.list);
        },
        .edit => |draft| self.show(if (draft.replacing) .detail else .list),
        .tools, .confirm => self.show(.detail),
    }
    return true;
}

pub fn title(self: *const Self) []const u8 {
    return switch (self.view) {
        .list => heading,
        .tools => "Server tools",
        .detail => self.name.slice(),
        .edit => |draft| if (draft.replacing) "Edit MCP server" else if (draft.transport == null) "Add MCP server" else "Review server",
        .confirm => |op| if (op == .remove) "Remove server?" else "Sign out?",
    };
}

fn send(self: *Self, op: Operation, bytes: []const u8) void {
    const backend = self.backend.?;
    backend.submit(backend.context, bytes) catch {
        backend.allocator.free(bytes);
        self.notice = "Host busy. Try again.";
        return;
    };
    self.notice = null;
    self.pending = op;
}

fn ask(self: *Self, op: Operation) void {
    if (self.pending != null) return;
    const backend = self.backend orelse {
        self.notice = "Host unavailable. Try Refresh.";
        return;
    };
    const name: ?[]const u8 = if (self.view == .list) null else self.name.slice();
    const bytes = std.json.Stringify.valueAlloc(backend.allocator, .{ .operation = @tagName(op), .name = name }, .{ .emit_null_optional_fields = false }) catch {
        self.notice = "Could not prepare request.";
        return;
    };
    self.send(op, bytes);
}

pub fn refresh(self: *const Self) @import("settings_requests.zig").McpRefresh {
    return .{
        .ready = self.pending == null and self.notice == null and self.backend != null,
        .page = switch (self.view) {
            .detail => .detail,
            .list => .list,
            else => .other,
        },
        .last_read = self.last_read,
        .linking = self.link != null,
    };
}

pub fn refreshDue(self: *Self, ctx: *vxfw.EventContext, now: u64) void {
    if (self.changed) ctx.redraw = true;
    self.changed = false;
    const next = self.refresh().poll(now);
    if (next == .wait) return;
    self.last_read = now;
    if (next == .start) return;
    ctx.redraw = true;
    self.ask(if (next == .get) .get else .list);
}

pub fn receive(self: *Self, result: anyerror![]const u8) void {
    const op = self.pending orelse return;
    self.pending = null;
    const backend = self.backend orelse return;
    self.changed = true;
    self.last_read = null;
    if (self.view == .list and op != .list and op != .reload) return self.ask(.list);
    const bytes = result catch |err| {
        self.notice = if (err == error.HostAbsent) "Start the Host, then Refresh." else "No reply. Refresh to check the server.";
        return;
    };
    const snapshot = std.json.parseFromSlice(Reply, backend.allocator, bytes, .{ .allocate = .alloc_always, .ignore_unknown_fields = true }) catch {
        self.notice = "Unreadable Host reply. Try Refresh.";
        return;
    };
    var kept = false;
    defer if (!kept) snapshot.deinit();
    const reply = snapshot.value;
    if (reply.@"error") |message| {
        if (op == .get) self.show(.list);
        self.problem.set(message) catch {
            self.notice = "Host refused this request. Check the server settings.";
            return;
        };
        self.notice = self.problem.slice();
        return;
    }
    switch (op) {
        .list, .reload => {
            if (self.view == .detail) return self.ask(.get);
            if (self.count == 0 or self.servers().len == 0) self.restore_action = .server else self.rememberSelection();
            if (self.list) |old| old.deinit();
            self.list = snapshot;
            kept = true;
        },
        .get => {
            if (reply.servers.len != 1 or !self.name.eql(reply.servers[0].name)) {
                self.show(.list);
                self.notice = "Server unavailable. Refresh the list.";
                return;
            }
            if (self.detail) |old| old.deinit();
            self.detail = snapshot;
            kept = true;
            if (reply.servers[0].auth != .pending) self.clearLink();
            self.rememberSelection();
        },
        .add, .update, .remove => {
            if (self.view == .edit) self.name.set(self.view.edit.editors[0].text()) catch return self.invalidName();
            self.show(.list);
            if (self.list) |old| old.deinit();
            self.list = null;
            self.ask(.list);
        },
        .sign_in => {
            self.clearLink();
            if (reply.authorization_url) |url| {
                self.link = backend.allocator.dupe(u8, url) catch {
                    self.notice = "Cannot display sign-in link. Try again.";
                    return;
                };
            }
            self.ask(.get);
        },
        else => {
            self.show(.detail);
            self.ask(.get);
        },
    }
}

pub fn retireFrame(self: *Self) void {
    self.count = 0;
    self.fields = &.{};
    self.actions = &.{};
    self.panel.retireFrame();
    if (self.view == .tools) self.view.tools.retireFrame();
}

fn rememberSelection(self: *Self) void {
    const at = self.panel.selectedIndex();
    if (at >= self.count) return;
    self.restore_action = self.actions[at];
    const action = self.restore_action orelse return;
    if (action == .server) self.name.set(self.fields[at].label) catch self.invalidName();
}

fn invalidName(self: *Self) void {
    self.notice = "Invalid server name.";
}

fn activate(raw: *anyopaque, ctx: *vxfw.EventContext, at: usize) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (at >= self.count or self.availability() != .ready) return;
    const action = self.actions[at] orelse return;
    const backend = self.backend orelse return;
    if (self.view == .detail) {
        const server = self.selected() orelse return;
        for (self.detailButtons(server)) |maybe| {
            const offered = maybe orelse continue;
            if (std.meta.eql(offered.action, action)) break;
        } else return;
    }
    switch (action) {
        .server => {
            self.name.set(self.fields[at].label) catch return self.invalidName();
            if (self.selected() == null) return;
            self.show(.detail);
            self.ask(.get);
        },
        .add, .edit => {
            const server = if (action == .edit) self.selected() else null;
            const draft = form.Draft.create(backend.allocator, if (server) |s| s.transport else null, if (server) |s| s.name else "", if (server) |s| s.config else null) catch {
                self.notice = "Cannot load this configuration. Edit it with the CLI.";
                return;
            };
            self.show(.{ .edit = draft });
            if (draft.replacing) self.panel.place(1);
        },
        .review => self.review(),
        .advanced => {
            const draft = self.view.edit;
            self.panel.place(draft.fields().len);
            draft.advanced = true;
            self.notice = null;
        },
        .save => {
            const draft = self.view.edit;
            const bytes = draft.command(backend.allocator) catch |err| {
                self.notice = form.issue(err);
                return;
            };
            self.send(if (draft.replacing) .update else .add, bytes);
        },
        .cancel => _ = self.back(),
        .tools => self.show(.{ .tools = .{} }),
        .confirm => |op| self.show(.{ .confirm = op }),
        .run => |op| self.ask(op),
        .browser => backend.open_link(backend.context, self.link.?) catch {
            self.notice = "Browser unavailable. Use Copy URL.";
        },
        .copy => {
            try backend.clipboard.text(ctx, self.link.?);
            self.notice = null;
        },
    }
}

fn review(self: *Self) void {
    const draft = self.view.edit.review(self.backend.?.allocator) catch |err| {
        self.notice = form.issue(err);
        return;
    };
    self.show(.{ .edit = draft });
}

pub fn event(self: *Self, ctx: *vxfw.EventContext, input: vxfw.Event) !void {
    if (self.view == .tools) return self.view.tools.widget().handleEvent(ctx, input);
    if (self.count == 0 or self.availability() == .waiting) return ctx.consumeAndRedraw();
    const at = self.panel.selectedIndex();
    defer if (self.restore_action != null) self.rememberSelection();
    const editor = if (self.view == .edit and at < self.view.edit.fields().len) &self.view.edit.editors[at] else null;
    if (input == .paste_start) self.pasting = true;
    if (self.pasting) {
        if (input == .paste_end or input == .focus_out) self.pasting = false;
        if (editor) |field| _ = @import("panel_editor.zig").event(field, input, self.pasting, &self.notice);
        return ctx.consumeAndRedraw();
    }
    if (input == .key_press) {
        const key = input.key_press;
        if (keypress.named(key)) |name| if (@import("tui_keys.zig").focus.get(name)) |direction| {
            return self.panel.traverse(ctx, direction == .previous, @import("app_input.zig").tabNextValue);
        };
        if (editor) |field| {
            if (!Panel.takesKey(key) or keypress.isEnter(key)) {
                if (@import("panel_editor.zig").event(field, input, false, &self.notice) == .submit) {
                    if (self.view.edit.transport == null) {
                        self.review();
                        return ctx.consumeAndRedraw();
                    }
                    return self.panel.widget().handleEvent(ctx, .{ .key_press = .{ .codepoint = vaxis.Key.down } });
                }
                return ctx.consumeAndRedraw();
            }
        }
    }
    try self.panel.widget().handleEvent(ctx, input);
}

fn row(self: *Self, label: []const u8, value: []const u8, action: ?Action) void {
    self.fields[self.count] = .{ .label = label, .value = value, .selectable = action != null };
    self.actions[self.count] = action;
    self.count += 1;
}

fn button(self: *Self, label: []const u8, action: Action) void {
    self.row(label, "", action);
}

fn drawList(self: *Self, ctx: vxfw.DrawContext, separator: []const u8) !void {
    for (self.servers(), 0..) |s, index| {
        self.row(try ctx.arena.dupe(u8, s.name), s.state(), .server);
        if (ctx.max.size().width >= 64) {
            self.fields[index].value = try std.fmt.allocPrint(ctx.arena, "{s}{s}{s}{s}{d} tool{s}", .{ s.state(), separator, @tagName(s.transport), separator, s.tools, if (s.tools == 1) "" else "s" });
        }
    }
    if (self.servers().len != 0) self.row("", "", null);
    self.button("Add server", .add);
    self.button("Refresh", .{ .run = .list });
    if (self.servers().len != 0) self.button("Reload all", .{ .run = .reload });
}

fn drawDetail(self: *Self, ctx: vxfw.DrawContext, s: Server, separator: []const u8) !void {
    self.row(s.transport.label(), s.url orelse s.command orelse "", null);
    self.row("Status", s.state(), null);
    self.row("Authentication", s.auth.label(), null);
    self.row("Tools", try std.fmt.allocPrint(ctx.arena, "{d} ready{s}{d} left out", .{ s.tools, separator, s.left_out }), null);
    self.row("", "", null);
    for (self.detailButtons(s)) |maybe| if (maybe) |item| self.button(item.label, item.action);
}

const Button = struct { label: []const u8, action: Action };

fn detailButtons(self: *const Self, s: Server) [9]?Button {
    return .{
        if (self.link != null) .{ .label = "Open browser", .action = .browser } else null,
        if (self.link != null) .{ .label = "Copy URL", .action = .copy } else null,
        if (s.transport == .http) switch (s.auth.action()) {
            .sign_in => if (s.enabled) .{ .label = "Sign in", .action = .{ .run = .sign_in } } else null,
            .sign_out => .{ .label = "Sign out", .action = .{ .confirm = .sign_out } },
            .none => null,
        } else null,
        if (s.tool_names.len != 0) .{ .label = "View tools", .action = .tools } else null,
        .{ .label = "Refresh", .action = .{ .run = .get } },
        if (s.enabled) .{ .label = "Reload", .action = .{ .run = .reload } } else null,
        if (s.config != null) .{ .label = "Edit", .action = .edit } else null,
        if (s.enabled) .{ .label = "Disable", .action = .{ .run = .disable } } else .{ .label = "Enable", .action = .{ .run = .enable } },
        .{ .label = "Remove", .action = .{ .confirm = .remove } },
    };
}

pub fn draw(self: *Self, ctx: vxfw.DrawContext, caps: Caps) std.mem.Allocator.Error!vxfw.Surface {
    const look = @import("Dialog.zig").Look.of(caps);
    self.count = 0;
    const capacity = switch (self.view) {
        .list => self.servers().len + 4,
        .detail => 14,
        .edit => |draft| draft.fields().len + 3,
        .confirm => 3,
        .tools => 0,
    };
    self.fields = try ctx.arena.alloc(Panel.Field, capacity);
    self.actions = try ctx.arena.alloc(?Action, capacity);
    var status: ?[]const u8 = null;
    var caret: ?u16 = null;
    const at = self.panel.selectedIndex();
    const width = Panel.valueWidth(ctx.max.size().width);
    switch (self.view) {
        .list => {
            try self.drawList(ctx, glyphs.of(caps.unicode).separator);
            if (self.servers().len == 0) status = "No MCP servers configured.";
        },
        .detail => if (self.selected()) |s| {
            try self.drawDetail(ctx, s, glyphs.of(caps.unicode).separator);
            status = if (self.link != null) "Finish signing in in your browser." else s.@"error";
        },
        .tools => |*tools| {
            var rows: std.ArrayList(Panel.Field) = .empty;
            for (self.selected().?.tool_names) |tool| {
                var rest = tool;
                while (rest.len != 0) {
                    const part = vxfw.cell_line.fit(ctx, rest, ctx.max.size().width -| 1).text;
                    if (part.len == 0) break;
                    try rows.append(ctx.arena, .{ .label = "", .value = part });
                    rest = rest[part.len..];
                }
            }
            tools.present(.{ .fields = rows.items, .single_column = true, .style = .{ .ground = look.ground } }, .{});
            return tools.widget().draw(ctx);
        },
        .confirm => |op| {
            self.row("Server", self.name.slice(), null);
            self.button("Cancel", .cancel);
            self.button(if (op == .remove) "Remove" else "Sign out", .{ .run = op });
        },
        .edit => |draft| {
            for (draft.fields(), 0..) |field, i| {
                const editor = &draft.editors[i];
                var value = editor.text();
                if (at == i and width > 0) {
                    const shown = vxfw.cell_line.viewport(ctx, value, editor.cursor(), width, .codepoint);
                    value = shown.text;
                    caret = shown.caret + Panel.value_column;
                }
                self.row(field.label, if (value.len == 0) field.hint else value, null);
                self.fields[i].selectable = i != 0 or !draft.replacing;
                self.fields[i].quiet = value.len == 0;
            }
            if (draft.transport == null) {
                self.button("Review server", .review);
                status = "Paste a server URL or startup command.";
            } else if (draft.replacing) {
                self.button("Replace server", .save);
                status = "Replaces the full configuration. Blank credentials are removed.";
            } else {
                const effect = draft.transport.?.review();
                self.button(effect.action, .save);
                if (!draft.advanced) self.button("Advanced", .advanced);
                status = effect.hint;
            }
            self.button("Cancel", .cancel);
        },
    }
    if (self.restore_action) |wanted| {
        self.restore_action = null;
        if (wanted == .server) self.selectName() else for (self.actions[0..self.count], 0..) |action, i| {
            if (action != null and std.meta.eql(action.?, wanted)) {
                self.panel.place(i);
                break;
            }
        } else self.panel.place(0);
    }
    if (self.panel.selectedIndex() >= self.count or !self.fields[self.panel.selectedIndex()].selectable) {
        for (self.fields[0..self.count], 0..) |field, i| if (field.selectable) {
            self.panel.place(i);
            break;
        };
    }
    const progress: ?struct { value: []const u8, message: []const u8 } = switch (self.availability()) {
        .ready => null,
        .refreshing => .{ .value = glyphs.text(caps.unicode, "Refreshing…"), .message = "Actions paused during refresh." },
        .waiting => .{ .value = "Busy", .message = glyphs.text(caps.unicode, "Waiting for the Host…") },
    };
    var header: ?[]const u8 = null;
    status = self.notice orelse status;
    if (progress) |busy| {
        const selected_at = self.panel.selectedIndex();
        if (width < ctx.stringWidth(busy.value)) {
            header = busy.value;
            status = null;
        } else if (selected_at < self.count and self.actions[selected_at] != null) {
            self.fields[selected_at].value = busy.value;
            status = busy.message;
        } else status = busy.value;
    }
    self.panel.present(.{
        .show_title = header != null,
        .title = header orelse "",
        .top_rule = false,
        .unicode = caps.unicode,
        .style = .{ .ground = look.ground, .selection = look.selection, .hover = look.hover, .title = look.title, .quiet = look.quiet },
        .fields = self.fields[0..self.count],
        .status = status,
        .userdata = self,
        .on_activate = activate,
    });
    var surface = try self.panel.widget().draw(ctx);
    if (caret) |col| if (self.panel.fieldRow(at)) |r| {
        surface.cursor = .{ .row = r, .col = col };
    };
    return surface;
}

const Driver = struct {
    page: Self = .{},
    arena: std.heap.ArenaAllocator = .init(std.testing.allocator),
    sent: ?[]const u8 = null,
    requests: usize = 0,
    width: u16 = 40,
    opened: bool = false,

    fn start(self: *Driver) void {
        self.page.open(.{ .context = self, .allocator = std.testing.allocator, .submit = submit, .open_link = openLink });
    }
    fn openStdio(self: *Driver, cwd: ?[]const u8) !void {
        const a = self.arena.allocator();
        var reply: std.Io.Writer.Allocating = .init(a);
        try reply.writer.writeAll("{\"servers\":[" ++ local[0 .. local.len - 1] ++ ",\"tool_names\":[\"readDocs\"],\"config\":");
        try settings.testing.writeMcpStdioConfig(a, "helper", cwd, &reply.writer);
        try reply.writer.writeAll("}]}");
        self.start();
        self.page.receive("{\"servers\":[" ++ local ++ "]}");
        try self.keys("\r");
        self.page.receive(reply.written());
    }
    fn expectStdioUpdate(self: *Driver, command: []const u8, cwd_json: ?[]const u8) !void {
        const a = self.arena.allocator();
        const update = try std.json.parseFromSliceLeaky(std.json.Value, a, self.sent.?, .{});
        try std.testing.expectEqualStrings("update", update.object.get("operation").?.string);
        try std.testing.expectEqualStrings("local", update.object.get("name").?.string);
        try settings.testing.expectMcpStdioConfig(a, update.object.get("config").?, command, cwd_json);
    }
    fn deinit(self: *Driver) void {
        self.page.close();
        self.arena.deinit();
        if (self.sent) |sent| std.testing.allocator.free(sent);
    }
    fn submit(raw: *anyopaque, bytes: []const u8) !void {
        const self: *Driver = @ptrCast(@alignCast(raw));
        if (self.sent) |prior| std.testing.allocator.free(prior);
        self.requests += 1;
        self.sent = bytes;
    }
    fn openLink(raw: *anyopaque, link: []const u8) !void {
        const self: *Driver = @ptrCast(@alignCast(raw));
        self.opened = std.mem.eql(u8, link, "https://example.test/authorize");
    }
    fn frame(self: *Driver) ![]const u8 {
        const a = self.arena.allocator();
        var cells: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer cells.deinit();
        const surface = try self.page.draw(.{ .arena = a, .cell_arena = cells.allocator(), .min = .{ .width = self.width }, .max = .{ .width = self.width, .height = 24 }, .cell_size = .{} }, .{ .unicode = true });
        var out: std.Io.Writer.Allocating = .init(a);
        for (0..surface.size.height) |y| {
            for (0..surface.size.width) |x| try out.writer.writeAll(surface.readCell(@intCast(x), @intCast(y)).char.grapheme);
            try out.writer.writeByte('\n');
        }
        return out.written();
    }
    fn keys(self: *Driver, bytes: []const u8) !void {
        var events = @import("testing/app_events.zig").Events.init(bytes);
        while (events.next()) |input| {
            _ = try self.frame();
            try self.dispatch(input);
        }
    }
    fn dispatch(self: *Driver, input: vxfw.Event) !void {
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = self.arena.allocator(), .cmds = .empty };
        try self.page.event(&ctx, input);
    }
    fn choose(self: *Driver, click: bool) !void {
        if (!click) return self.dispatch(.{ .key_press = .{ .codepoint = vaxis.Key.enter } });
        const y = self.page.panel.fieldRow(self.page.panel.selectedIndex()) orelse return error.MissingRow;
        try self.dispatch(.{ .mouse = .{ .button = .left, .type = .press, .row = @intCast(y), .col = 3, .mods = .{} } });
    }
    fn expectText(self: *Driver, text: []const u8) !void {
        const shown = try self.frame();
        errdefer std.debug.print("Missing {s} in {s}\n", .{ text, shown });
        try std.testing.expect(std.mem.indexOf(u8, shown, text) != null);
    }
};

const docs =
    \\{"name":"docs","enabled":true,"transport":"http","url":"https://example.test","status":"authentication_required","auth":"signed_out","tools":0,"left_out":0,"config":{"url":"https://example.test"}}
;
const local =
    \\{"name":"local","enabled":true,"transport":"stdio","command":"helper","status":"connected","auth":"none","tools":2,"left_out":1}
;

test "MCP panel keeps selection by name on refresh and opens the Host authorization link" {
    var drive: Driver = .{};
    defer drive.deinit();
    drive.start();
    const page = &drive.page;
    page.receive("{\"servers\":[" ++ docs ++ "," ++ local ++ "]}");
    try drive.expectText("Sign in required");
    drive.width = 72;
    try drive.expectText("2 tools");
    page.ask(.list);
    page.receive("{\"servers\":[" ++ local ++ "," ++ docs ++ "]}");
    try drive.keys("\r");
    try std.testing.expectEqualStrings("{\"operation\":\"get\",\"name\":\"docs\"}", drive.sent.?);
    page.receive("{\"servers\":[" ++ docs ++ "]}");
    try drive.keys("\r");
    try std.testing.expectEqualStrings("{\"operation\":\"sign_in\",\"name\":\"docs\"}", drive.sent.?);
    page.receive("{\"servers\":[],\"authorization_url\":\"https://example.test/authorize\"}");
    page.receive(
        \\{"servers":[{"name":"docs","enabled":true,"transport":"http","status":"authentication_required","auth":"pending","tools":0,"left_out":0}]}
    );
    try drive.expectText("Copy URL");
    try drive.keys("\r");
    try std.testing.expect(drive.opened);
    page.ask(.get);
    page.receive(
        \\{"servers":[{"name":"docs","enabled":true,"transport":"http","status":"connected","auth":"signed_in","tools":1,"left_out":0,"tool_names":["lookup"]}]}
    );
    try drive.expectText("Signed in");
    try std.testing.expect(std.mem.indexOf(u8, try drive.frame(), "Copy URL") == null);
    try drive.keys("\t\r");
    try drive.expectText("lookup");
}

test "MCP panel saves HTTP and stdio drafts and preserves fields after a refused save" {
    for ([_]form.Transport{ .http, .stdio }) |transport| {
        var drive: Driver = .{};
        defer drive.deinit();
        drive.start();
        drive.page.receive("{\"servers\":[]}");
        try drive.expectText("No MCP servers");
        try drive.keys("\r");
        try drive.expectText("URL or command");
        try drive.keys(if (transport == .stdio) "helper \"a b\"\r" else "https://x.test\r");
        try std.testing.expectEqualStrings("{\"operation\":\"list\"}", drive.sent.?);
        try drive.expectText(if (transport == .stdio) "Save and run" else "Save and connect");
        try std.testing.expect(std.mem.find(u8, try drive.frame(), if (transport == .stdio) "Environment" else "Bearer token") == null);
        try drive.keys(if (transport == .stdio) "\x15test\t\t\t\t\r" else "\x15test\t\t\t\r");
        try drive.keys(if (transport == .stdio) "/tmp\t{\"KEY\":{\"env\":\"KEY\"}}" else "env:TOKEN\t\t");
        try drive.keys("\t\r");
        const parsed = try std.json.parseFromSlice(struct { operation: []const u8, name: []const u8, config: form.Config }, std.testing.allocator, drive.sent.?, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings("add", parsed.value.operation);
        try std.testing.expectEqualStrings("test", parsed.value.name);
        if (transport == .stdio) {
            const proc = parsed.value.config.stdio.?;
            try std.testing.expectEqualStrings("a b", proc.args[0]);
            try std.testing.expectEqualStrings("/tmp", proc.cwd.?.string);
            try std.testing.expect(proc.env.?.object.contains("KEY"));
        } else try std.testing.expectEqualStrings("TOKEN", parsed.value.config.bearerToken.?.object.get("env").?.string);
        drive.page.receive("{\"servers\":[],\"error\":\"Already exists\"}");
        try drive.expectText("Already exists");
        try drive.expectText(if (transport == .stdio) "helper" else "https://x.test");
    }
}

test "MCP panel opens tools and preserves byte directories while editing stdio servers" {
    const longest = "/" ++ @as([settings.Path.max_bytes - 1]u8, @splat(0xff));
    const Case = struct { path: ?[]const u8, shown: []const u8, edit: []const u8 = "", want: ?[]const u8 };
    for ([_]Case{
        .{ .path = "/tmp/x", .shown = "/tmp/x", .edit = "-new", .want = "\"/tmp/x-new\"" },
        .{ .path = "/tmp/{x}  ", .shown = "/tmp/{x}", .want = "\"/tmp/{x}  \"" },
        .{ .path = null, .shown = "Host directory", .edit = "  {\"hex\":\"2fff\"}  ", .want = "{\"hex\":\"2fff\"}" },
        .{ .path = null, .shown = "Host directory", .edit = "/tmp/{x}", .want = "\"/tmp/{x}\"" },
        .{ .path = "/tmp/\xff", .shown = "2f746d702fff", .want = "{\"hex\":\"2f746d702fff\"}" },
        .{ .path = "/tmp/\xff", .shown = "2f746d702fff", .edit = "\x15/tmp/y", .want = "\"/tmp/y\"" },
        .{ .path = "/tmp/\xff", .shown = "2f746d702fff", .edit = "\x15", .want = null },
        .{ .path = "/tmp/\x1f", .shown = "2f746d702f1f", .want = "{\"hex\":\"2f746d702f1f\"}" },
        .{ .path = longest, .shown = "2fffffff", .want = "{\"hex\":\"2f" ++ @as([2 * (settings.Path.max_bytes - 1)]u8, @splat('f')) ++ "\"}" },
    }) |case| {
        var drive: Driver = .{ .width = 75 };
        defer drive.deinit();
        try drive.openStdio(case.path);
        try drive.expectText("Edit");
        try drive.keys("\r");
        try drive.expectText("readDocs");
        try std.testing.expect(drive.page.back());
        try drive.keys("\t\t\t\r");
        try drive.expectText(case.shown);
        try drive.keys("-new\t\t");
        try drive.keys(case.edit);
        try drive.keys("\t\t\r");
        try drive.expectStdioUpdate("helper-new", case.want);
    }
}

test "MCP panel retains invalid directories and sends only the corrected stdio edit" {
    const partial = "{\"hex\":\"2f746d702ffe\"";
    const corrected = partial ++ "}";
    const Case = struct { draft: []const u8, fix: []const u8 = "\x15" ++ corrected };
    for ([_]Case{
        .{ .draft = partial, .fix = "}" },
        .{ .draft = "  " ++ partial, .fix = "}" },
        .{ .draft = "{\"hex\":{\"hex\":\"2f\"}}" },
        .{ .draft = "{\"hex\":[50,102]}" },
        .{ .draft = "{\"hex\":\"2f\",\"other\":0}" },
        .{ .draft = "{\"hex\":\"2f\",\"hex\":\"2fff\"}" },
    }) |case| {
        var drive: Driver = .{ .width = 75 };
        defer drive.deinit();
        try drive.openStdio("/tmp/\xff");
        try drive.keys("\t\t\t\r");
        const before = drive.requests;
        try drive.keys("-new\t\t\x15\x1b[200~");
        try drive.keys(case.draft);
        try drive.keys("\x1b[201~\t\t\r");
        try std.testing.expectEqual(before, drive.requests);
        try drive.expectText("hex bytes");
        try drive.expectText("helper-new");
        try drive.expectText(case.draft);
        try drive.keys("\x1b[A\x1b[A");
        try drive.keys(case.fix);
        try drive.keys("\t\t\r");
        try std.testing.expectEqual(before + 1, drive.requests);
        try drive.expectStdioUpdate("helper-new", corrected);
    }
}

test "MCP panel edits the selected server, retains timeout and requires a replacement for redacted credentials" {
    var drive: Driver = .{};
    defer drive.deinit();
    drive.start();
    drive.page.receive("{\"servers\":[" ++ docs ++ "]}");
    try drive.keys("\r");
    drive.page.receive(
        \\{"servers":[{"name":"docs","enabled":false,"transport":"http","url":"https://x.test","status":"disabled","auth":"bearer_token","tools":0,"left_out":0,"config":{"url":"https://x.test","bearerToken":{"owner":true},"callTimeoutMs":666}}]}
    );
    try drive.expectText("Enable");
    try drive.keys("\t\r");
    try drive.expectText("https://x.test");
    try drive.keys("\t\t\t\t\r");
    try drive.expectText("Use env:VARIABLE");
    try drive.keys("\x1b[A\x1b[A\x1b[A\x15env:NEW\t\t\t\r");
    const update = try std.json.parseFromSlice(struct { operation: []const u8, name: []const u8, config: form.Config }, std.testing.allocator, drive.sent.?, .{});
    defer update.deinit();
    try std.testing.expectEqualStrings("docs", update.value.name);
    try std.testing.expectEqualStrings("update", update.value.operation);
    try std.testing.expectEqual(@as(?u32, 666), update.value.config.callTimeoutMs);
    try std.testing.expectEqualStrings("NEW", update.value.config.bearerToken.?.object.get("env").?.string);
}

test "MCP panel sends server actions once and makes removal cancelable" {
    var drive: Driver = .{};
    defer drive.deinit();
    drive.start();
    const reply = "{\"servers\":[" ++ local ++ "]}";
    drive.page.receive(reply);
    try drive.keys("\r");
    drive.page.receive(reply);
    try drive.keys("\t\r\r");
    try std.testing.expectEqualStrings("{\"operation\":\"reload\",\"name\":\"local\"}", drive.sent.?);
    drive.page.receive(reply);
    drive.page.receive(reply);
    try drive.keys("\t\r");
    try std.testing.expectEqualStrings("{\"operation\":\"disable\",\"name\":\"local\"}", drive.sent.?);
    drive.page.receive(reply);
    drive.page.receive(reply);
    try drive.keys("\t\t\t\r");
    try drive.expectText("Cancel");
    try drive.keys("\r");
    try drive.expectText("Disable");
    try drive.keys("\t\t\t\r\t\r");
    try std.testing.expectEqualStrings("{\"operation\":\"remove\",\"name\":\"local\"}", drive.sent.?);
    drive.page.receive("{\"servers\":[]}");
    try std.testing.expectEqualStrings("{\"operation\":\"list\"}", drive.sent.?);
    drive.page.close();
    drive.page.receive(reply);
    drive.start();
    drive.page.receive(error.HostAbsent);
    try drive.expectText("Start the Host");
}

test "MCP panel scrolls to and opens a server beyond the first screen" {
    var drive: Driver = .{};
    defer drive.deinit();
    drive.start();
    const arena = drive.arena.allocator();
    var reply: std.Io.Writer.Allocating = .init(arena);
    try reply.writer.writeAll("{\"servers\":[");
    for (0..32) |i| {
        try reply.writer.print("{{\"name\":\"server{d}\",", .{i});
        try reply.writer.writeAll(local["{\"name\":\"local\",".len..]);
        try reply.writer.writeByte(',');
    }
    try reply.writer.writeAll(docs ++ "]}");
    drive.page.receive(reply.written());
    try std.testing.expect(std.mem.indexOf(u8, try drive.frame(), "docs") == null);
    for (0..32) |_| try drive.keys("\x1b[B");
    try drive.expectText("docs");
    try drive.keys("\r");
    try std.testing.expectEqualStrings("{\"operation\":\"get\",\"name\":\"docs\"}", drive.sent.?);
}

test "MCP panel distinguishes reading status from reloading all servers" {
    var drive: Driver = .{};
    defer drive.deinit();
    drive.start();
    const reply = "{\"servers\":[" ++ local ++ "]}";
    drive.page.receive(reply);
    try drive.keys("\t\t\r");
    try std.testing.expectEqualStrings("{\"operation\":\"list\"}", drive.sent.?);
    drive.page.receive(reply);
    try drive.keys("\t\r");
    try std.testing.expectEqualStrings("{\"operation\":\"reload\"}", drive.sent.?);
    drive.page.receive(reply);
    try drive.expectText("Connected");
}

test "MCP panel shows server errors and pages through tool names on demand" {
    var drive: Driver = .{};
    defer drive.deinit();
    drive.start();
    drive.page.receive("{\"servers\":[" ++ local ++ "]}");
    try drive.keys("\r");
    var names: [31][]const u8 = @splat("lookup");
    names[names.len - 1] = "last_tool";
    const reply = try std.json.Stringify.valueAlloc(drive.arena.allocator(), Reply{ .servers = &.{.{
        .name = "local",
        .enabled = true,
        .transport = .stdio,
        .auth = .none,
        .status = .connected,
        .tools = names.len,
        .left_out = 1,
        .@"error" = "Tool list incomplete",
        .tool_names = &names,
    }} }, .{});
    drive.page.receive(reply);
    try drive.expectText("Tool list incomplete");
    try drive.keys("\r");
    try drive.expectText("lookup");
    try std.testing.expect(std.mem.indexOf(u8, try drive.frame(), "last_tool") == null);
    try drive.keys("\x1b[6~");
    try drive.expectText("last_tool");
}

test "MCP panel keeps an incomplete URL editable without launching a process" {
    var drive: Driver = .{};
    defer drive.deinit();
    drive.start();
    drive.page.receive("{\"servers\":[]}");
    try drive.keys("\rexample.org\r");
    try drive.expectText("example.org");
    try drive.expectText("Enter a complete");
    try drive.keys("\x15https://example.org\r");
    try drive.expectText("Save and connect");
    try std.testing.expectEqualStrings("{\"operation\":\"list\"}", drive.sent.?);
    try drive.keys("\t\t\r");
    try std.testing.expect(std.mem.find(u8, drive.sent.?, "\"url\":\"https://example.org\"") != null);
}

const both_servers = "{\"servers\":[" ++ docs ++ "," ++ local ++ "]}";
const docs_only = "{\"servers\":[" ++ docs ++ "]}";
const signed_in =
    \\{"servers":[{"name":"docs","enabled":true,"transport":"http","status":"connected","auth":"signed_in","tools":0,"left_out":0}]}
;

test "MCP panel resolves the drawn name through reorder, removal and rapid navigation" {
    for ([_]bool{ false, true }) |click| for (std.enums.values(enum { reorder, down, removed, repainted, survivor })) |scenario| {
        var d: Driver = .{};
        defer d.deinit();
        d.start();
        d.page.receive(both_servers);
        try d.expectText("docs");
        d.page.ask(.list);
        const shrink = scenario == .removed or scenario == .repainted or scenario == .survivor;
        d.page.receive(if (shrink) "{\"servers\":[" ++ local ++ "]}" else "{\"servers\":[" ++ local ++ "," ++ docs ++ "]}");
        if (scenario == .repainted) try d.expectText("local");
        if (scenario == .down or scenario == .survivor) try d.dispatch(.{ .key_press = .{ .codepoint = vaxis.Key.down } });
        try d.choose(click);
        if (scenario == .removed) {
            try std.testing.expectEqual(@as(usize, 2), d.requests);
            try d.expectText("local");
            try d.choose(click);
        }
        try std.testing.expectEqualStrings(if (scenario == .reorder) "{\"operation\":\"get\",\"name\":\"docs\"}" else "{\"operation\":\"get\",\"name\":\"local\"}", d.sent.?);
    };
}

test "MCP panel shows timed reads, permits movement and never replays held input" {
    for ([_]bool{ false, true }) |detail| for ([_]bool{ false, true }) |fails| {
        var d: Driver = .{};
        defer d.deinit();
        d.start();
        d.page.receive(both_servers);
        if (detail) {
            try d.keys("\r");
            d.page.receive(docs_only);
        }
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = d.arena.allocator(), .cmds = .empty };
        d.page.refreshDue(&ctx, 100);
        _ = try d.frame();
        ctx.redraw = false;
        d.page.refreshDue(&ctx, 104);
        try std.testing.expect(!ctx.redraw);
        d.page.refreshDue(&ctx, 105);
        try std.testing.expect(ctx.redraw);
        try d.expectText("Refreshing");
        const held = d.requests;
        try d.choose(false);
        try d.choose(true);
        try d.dispatch(.{ .key_press = .{ .codepoint = vaxis.Key.down } });
        if (fails) d.page.receive(error.HostAbsent) else d.page.receive(if (detail) docs_only else both_servers);
        try std.testing.expectEqual(held, d.requests);
        const done = try d.frame();
        try std.testing.expect(std.mem.indexOf(u8, done, "Refreshing") == null);
        if (fails) try std.testing.expect(std.mem.indexOf(u8, done, "Start the Host") != null);
        try d.choose(false);
        try std.testing.expectEqual(held + 1, d.requests);
        try std.testing.expectEqualStrings(if (detail) "{\"operation\":\"get\",\"name\":\"docs\"}" else "{\"operation\":\"get\",\"name\":\"local\"}", d.sent.?);
    };
}

test "MCP panel rejects retired detail actions and keeps confirmations bound through a held mutation" {
    for ([_]bool{ false, true }) |click| for ([_]bool{ false, true }) |remove| {
        var d: Driver = .{};
        defer d.deinit();
        d.start();
        d.page.receive(both_servers);
        try d.keys("\r");
        d.page.receive(signed_in);
        try d.expectText("Sign out");
        d.page.ask(.get);
        d.page.receive(docs_only);
        try d.choose(click);
        try d.expectText("Sign in");
        try std.testing.expectEqual(@as(usize, 3), d.requests);
        d.page.ask(.get);
        d.page.receive(signed_in);
        try d.expectText("Sign out");
        if (remove) try d.keys("\t\t\t\t");
        try d.choose(click);
        try d.expectText("Cancel");
        try d.expectText("docs");
        try d.dispatch(.{ .key_press = .{ .codepoint = vaxis.Key.down } });
        try d.choose(click);
        try std.testing.expectEqualStrings(if (remove) "{\"operation\":\"remove\",\"name\":\"docs\"}" else "{\"operation\":\"sign_out\",\"name\":\"docs\"}", d.sent.?);
        try d.expectText("Waiting for the Host");
        try d.choose(false);
        try d.choose(true);
        try std.testing.expectEqual(@as(usize, 5), d.requests);
        if (click) {
            d.page.receive(error.HostAbsent);
            try d.expectText("Start the Host");
            try std.testing.expectEqual(@as(usize, 5), d.requests);
        } else {
            d.page.receive("{}");
            try std.testing.expectEqualStrings(if (remove) "{\"operation\":\"list\"}" else "{\"operation\":\"get\",\"name\":\"docs\"}", d.sent.?);
        }
    };
}

test "MCP panel honors the drawn Remove button when detail actions shift" {
    for ([_]bool{ false, true }) |click| {
        var d: Driver = .{};
        defer d.deinit();
        d.start();
        d.page.receive(both_servers);
        try d.keys("\r");
        d.page.receive(signed_in);
        try d.keys("\t\t\t\t");
        try d.expectText("Remove");
        d.page.ask(.get);
        d.page.receive(docs_only);
        try d.choose(click);
        try d.expectText("Cancel");
        try d.expectText("docs");
        try std.testing.expectEqual(@as(usize, 3), d.requests);
    }
}

test "MCP panel retires detail controls on missing or mismatched server replies" {
    for ([_][]const u8{ "{\"servers\":[]}", "{\"servers\":[" ++ local ++ "]}", "{\"error\":\"Gone\"}" }) |reply| {
        var d: Driver = .{};
        defer d.deinit();
        d.start();
        d.page.receive(both_servers);
        try d.keys("\r");
        d.page.receive(signed_in);
        try d.expectText("Sign out");
        d.page.ask(.get);
        d.page.receive(reply);
        try d.choose(false);
        try std.testing.expectEqual(@as(usize, 3), d.requests);
        try d.expectText("Add server");
    }
}

test "MCP panel prioritizes a narrow refresh over the previous failure" {
    var d: Driver = .{ .width = 20 };
    defer d.deinit();
    d.start();
    d.page.receive(error.HostAbsent);
    try d.expectText("Start the Host");
    try d.keys("\t\r");
    try d.expectText("Refreshing");
    try std.testing.expectEqual(@as(usize, 2), d.requests);
    d.page.receive(both_servers);
    try d.expectText("docs");
}
