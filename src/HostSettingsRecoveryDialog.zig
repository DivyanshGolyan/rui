const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const Dialog = @import("Dialog.zig");
const TerminalApp = @import("TerminalApp.zig");
const TerminalText = @import("TerminalText.zig");
const terminal = @import("terminal.zig");
const host_start = @import("host_start.zig");
const platform = @import("platform.zig");
const cell_line = @import("widgets/cell_line.zig");

const Self = @This();

pub const Action = enum { retry, restore, reset, existing_store, new_store, continue_to_store, back };
pub const Choice = struct { action: Action, label: []const u8 };
pub const Prompt = struct {
    title: []const u8,
    lines: []const []const u8,
    choices: []const Choice,
};

prompt: Prompt,
caps: terminal.Caps,
selected: usize = 0,
shown: ?HitRows = null,
pasting: bool = false,
answered: ?Action = null,

const HitRows = struct { row: i17, col: i17, width: u16 };

/// Runs recovery for one settings scope. The caller owns the original route
/// intent and uses the returned frozen candidate at the selected start boundary.
pub const Entry = enum { invalid, dispatch_changed };

pub fn recover(init: std.process.Init, first: host_start.InvalidSavedSettings, entry: Entry) !?host_start.RecoveryCandidate {
    return recoverUsing(init, first, entry, ask, @import("TerminalEditor.zig").readLine);
}

const Select = *const fn (std.process.Init, Prompt) anyerror!?Action;
const ReadPath = *const fn (std.Io, []u8, []const u8) anyerror!?[]const u8;

fn recoverUsing(init: std.process.Init, first: host_start.InvalidSavedSettings, entry: Entry, select: Select, read_path: ReadPath) !?host_start.RecoveryCandidate {
    var incident = first;
    var write: ?host_start.RecoveryWrite = null;
    var notice: []const u8 = "Edit the file, then Retry to check it again.";
    var recheck = entry == .dispatch_changed;
    while (true) {
        var arena: std.heap.ArenaAllocator = .init(init.gpa);
        defer arena.deinit();
        const gpa = arena.allocator();
        if (recheck) switch (try host_start.checkRecoveryRetry(init, &incident)) {
            .invalid => |current| {
                incident = current;
                notice = "Edit the file, then Retry to check it again.";
                recheck = false;
            },
            .checked => |admitted| {
                var candidate = admitted;
                errdefer candidate.deinit(init.gpa);
                switch (try confirmPlacement(init, gpa, &candidate, entry, select)) {
                    .confirmed => |target| {
                        candidate.target = target;
                        return candidate;
                    },
                    .retry => {
                        candidate.deinit(init.gpa);
                        continue;
                    },
                    .cancel => {
                        candidate.deinit(init.gpa);
                        return null;
                    },
                }
            },
        };
        const settings_path = try std.fs.path.join(gpa, &.{ incident.directory.slice(), "host.json" });
        const point = try host_start.recoveryRestorePoint(init, &incident);
        const path_line = try std.fmt.allocPrint(gpa, "Host settings folder  {s}", .{incident.directory.slice()});
        const durable_path = if (write) |saved| if (saved.kind == .reset and saved.kind.reset.published)
            try std.fs.path.join(gpa, &.{ incident.directory.slice(), &saved.kind.reset.name })
        else
            null else null;
        var lines: std.ArrayList([]const u8) = .empty;
        try lines.appendSlice(gpa, &.{ path_line, incident.failure.message.slice(), notice });
        if (point) |proved| {
            const location = try placementLines(gpa, &proved.paths);
            try lines.appendSlice(gpa, &location);
        }
        if (durable_path) |path| try lines.append(gpa, try std.fmt.allocPrint(gpa, "Backup  {s}", .{path}));
        const retry: Choice = .{ .action = .retry, .label = "Retry" };
        const reset: Choice = .{ .action = .reset, .label = "Reset Host settings" };
        const choices: []const Choice = if (write != null or incident.revision == null) &.{retry} else if (point == null) &.{ retry, reset } else &.{
            retry,
            .{ .action = .restore, .label = "Restore last working settings" },
            reset,
        };
        const choice = try select(init, .{ .title = "Rui couldn’t start", .lines = lines.items, .choices = choices }) orelse return null;
        switch (choice) {
            .restore => write = .{ .placement = .{ .checkpoint = point.? }, .kind = .restore },
            .reset => {
                const placement: host_start.RecoveryPlacement = if (point) |proved| .{ .checkpoint = proved } else location: {
                    const choice_ = try select(init, .{
                        .title = "Choose a Store location",
                        .lines = &.{ path_line, "Rui couldn’t determine which Store this Host uses. Choose an existing Store or a separate location for a new one." },
                        .choices = &.{
                            .{ .action = .back, .label = "Cancel" },
                            .{ .action = .existing_store, .label = "Choose an existing SQLite Store" },
                            .{ .action = .new_store, .label = "Choose a new Store location" },
                        },
                    });
                    const use: @FieldType(host_start.SelectedRecoveryStore, "use") = switch (choice_ orelse return null) {
                        .existing_store => .existing,
                        .new_store => .new,
                        .back => continue,
                        else => unreachable,
                    };
                    var buffer: [@import("protocol.zig").max_store_bytes]u8 = undefined;
                    const chosen = (read_path(init.io, &buffer, "Absolute Store directory (blank to cancel): ") catch |err| switch (err) {
                        error.StreamTooLong => {
                            notice = "The Store directory is too long. Choose a shorter absolute path.";
                            continue;
                        },
                        else => return err,
                    }) orelse continue;
                    if (chosen.len == 0) continue;
                    const selected = host_start.selectRecoveryStore(init.io, incident.directory.slice(), chosen, use) catch null;
                    break :location .{ .selected = selected orelse {
                        notice = "Rui couldn’t verify the chosen Store and interface. Check the location and try again.";
                        continue;
                    } };
                };
                const backup = try host_start.RecoveryWrite.Backup.choose(init.io);
                const backup_path = try std.fs.path.join(gpa, &.{ incident.directory.slice(), &backup.name });
                const summary = try placementLines(gpa, placement.paths());
                const confirmed = try select(init, .{
                    .title = "Reset Host settings?",
                    .lines = &.{
                        try std.fmt.allocPrint(gpa, "Settings  {s}", .{settings_path}),
                        summary[0],
                        summary[1],
                        try std.fmt.allocPrint(gpa, "Backup  {s}", .{backup_path}),
                        "Custom connections and Host settings reset. Chats and saved credentials stay in place.",
                    },
                    .choices = &.{ .{ .action = .back, .label = "Cancel" }, .{ .action = .reset, .label = "Back up and reset" } },
                });
                if (confirmed != .reset) continue;
                write = .{ .placement = placement, .kind = .{ .reset = backup } };
            },
            .retry => {},
            .existing_store, .new_store, .continue_to_store, .back => unreachable,
        }
        if (write) |*pending| {
            const outcome = host_start.saveRecovery(init, &incident, pending) catch {
                notice = "Rui couldn’t confirm the private write. Retry to check the same recovery.";
                continue;
            };
            if (outcome != .saved) {
                switch (outcome) {
                    .document_changed, .checkpoint_changed, .scope_changed, .placement_changed => {
                        // Leave a published backup on screen when the edit was superseded.
                        if (pending.kind == .reset and pending.kind.reset.published) {
                            _ = try select(init, .{
                                .title = "Recovery settings changed",
                                .lines = &.{try std.fmt.allocPrint(gpa, "Backup  {s}/{s}", .{ incident.directory.slice(), &pending.kind.reset.name })},
                                .choices = &.{.{ .action = .retry, .label = "Check current settings" }},
                            }) orelse return null;
                        }
                        write = null;
                        notice = "Settings changed. Retry to check the current file.";
                    },
                    .backup_occupied => {
                        write = null;
                        notice = "The backup name is occupied. Choose Reset to confirm a new backup.";
                    },
                    .backup_changed => notice = "Rui couldn’t verify the retained backup. Check the backup before retrying.",
                    .unreadable => {
                        write = null;
                        notice = "The settings file needs to be readable and private before it can be repaired.";
                    },
                    .saved => unreachable,
                }
                continue;
            }
            if (pending.kind == .reset) @import("stderr.zig").diagnostic("Rui backed up Host settings at {s}/{s}.\n", .{ incident.directory.slice(), &pending.kind.reset.name });
            write = null;
        }
        recheck = true;
    }
}

fn placementLines(gpa: std.mem.Allocator, paths: *const platform.Paths) ![2][]const u8 {
    return .{
        try std.fmt.allocPrint(gpa, "Store  {s}", .{if (paths.store_identity.len == 0) "Unconfirmed" else paths.store_identity.slice()}),
        try std.fmt.allocPrint(gpa, "Interface  {s}", .{paths.socket.slice()}),
    };
}

const PlacementChoice = union(enum) { confirmed: host_start.RecoveryTarget, retry, cancel };

fn confirmPlacement(init: std.process.Init, gpa: std.mem.Allocator, candidate: *const host_start.RecoveryCandidate, entry: Entry, select: Select) !PlacementChoice {
    const paths = &candidate.paths;
    const target = host_start.recoveryTarget(init.io, paths) catch null;
    if (target != null and target.? != .create_store and candidate.previously_applied and entry == .invalid) return .{ .confirmed = target.? };
    const location = try placementLines(gpa, paths);
    const selected = try std.fmt.allocPrint(gpa, "Host settings folder  {s}", .{paths.selector()});
    const action = switch (target orelse {
        const choice = try select(init, .{
            .title = "Host placement could not be confirmed",
            .lines = &.{ selected, location[0], location[1], "Check the Store and interface, then Retry." },
            .choices = &.{ .{ .action = .back, .label = "Cancel" }, .{ .action = .retry, .label = "Retry" } },
        });
        return if (choice == .retry) .retry else .cancel;
    }) {
        .attach => "Connect to this Host",
        .open_store => "Open this existing Store",
        .create_store => "Create a new Store here",
    };
    var lines: std.ArrayList([]const u8) = .empty;
    if (entry == .dispatch_changed) try lines.append(gpa, "The previous Host or Store selection could not be confirmed.");
    try lines.appendSlice(gpa, &.{ selected, location[0], location[1] });
    if ((try select(init, .{
        .title = "Confirm Store location",
        .lines = lines.items,
        .choices = &.{ .{ .action = .back, .label = "Cancel" }, .{ .action = .continue_to_store, .label = action } },
    })) != .continue_to_store) return .cancel;
    return .{ .confirmed = target.? };
}

pub fn ask(init: std.process.Init, prompt: Prompt) !?Action {
    var app: TerminalApp = undefined;
    _ = try app.init(init.io, init.environ_map);
    defer app.deinit();
    var self: Self = .{ .prompt = prompt, .caps = terminal.Environment.read(init.environ_map).caps() };
    try app.run(self.widget(), .{});
    return self.answered;
}

fn widget(self: *Self) vxfw.Widget {
    return .{ .userdata = self, .eventHandler = event, .drawFn = draw };
}

fn event(raw: *anyopaque, ctx: *vxfw.EventContext, input: vxfw.Event) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    switch (input) {
        .init => try ctx.requestFocus(self.widget()),
        .winsize => self.shown = null,
        .paste_start => self.pasting = true,
        .paste_end, .focus_out => self.pasting = false,
        .key_press => |key| {
            if (self.pasting) return;
            if (key.matchExact(vaxis.Key.escape, .{}) or key.matchExact('c', .{ .ctrl = true })) {
                ctx.quit = true;
                return;
            }
            if (self.shown == null) return;
            if (key.matchExact(vaxis.Key.enter, .{})) return self.choose(ctx, self.selected);
            const count = self.prompt.choices.len;
            if (key.matchExact(vaxis.Key.down, .{}) or key.matchExact(vaxis.Key.tab, .{})) {
                self.selected = (self.selected + 1) % count;
            } else if (key.matchExact(vaxis.Key.up, .{}) or key.matchExact(vaxis.Key.tab, .{ .shift = true })) {
                self.selected = if (self.selected == 0) count - 1 else self.selected - 1;
            } else return;
            ctx.consumeAndRedraw();
        },
        .mouse => |mouse| {
            const hits = self.shown orelse return;
            if (mouse.type != .press or mouse.button != .left or mouse.row < hits.row or
                mouse.col < hits.col or mouse.col >= hits.col + hits.width) return;
            const index: usize = @intCast(mouse.row - hits.row);
            if (index < self.prompt.choices.len) self.choose(ctx, index);
        },
        else => {},
    }
}

fn choose(self: *Self, ctx: *vxfw.EventContext, index: usize) void {
    self.answered = self.prompt.choices[index].action;
    ctx.quit = true;
}

fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *Self = @ptrCast(@alignCast(raw));
    const size = ctx.max.size();
    self.shown = null;
    if (size.width == 0 or size.height == 0) return .empty(self.widget());
    const framed = Dialog.framed(size);
    const fit = Dialog.bound(size);
    const look = Dialog.Look.of(self.caps);
    const title_rows: u16 = if (framed or fit.height < 2) 0 else 1;
    const reserved = title_rows + 1;
    var body: std.Io.Writer.Allocating = .init(ctx.arena);
    for (self.prompt.lines, 0..) |line, index| {
        if (index != 0) body.writer.writeByte('\n') catch return error.OutOfMemory;
        var safe: TerminalText = .{ .mode = .line };
        safe.feed(&body.writer, line) catch return error.OutOfMemory;
        safe.finish(&body.writer) catch return error.OutOfMemory;
    }
    const text: vxfw.Text = .{ .text = body.written(), .width_basis = .parent, .style = look.ground };
    const body_limit = fit.height -| reserved;
    const content = try text.draw(ctx.withConstraints(.{}, .{ .width = fit.width, .height = body_limit + 1 }));
    const action_rows: u16 = @intCast(self.prompt.choices.len);
    const body_rows = @min(content.size.height, body_limit);
    var full = action_rows > 0 and content.size.height +| action_rows <= body_limit;
    for (self.prompt.choices) |choice| full = full and ctx.stringWidth(choice.label) <= fit.width;
    const row_count = reserved + body_rows + if (full) action_rows else @as(u16, 0);
    const drawing: vxfw.Widget = .{ .userdata = self, .drawFn = draw };
    const surface = try vxfw.Surface.init(ctx.cell_arena, drawing, .{ .width = fit.width, .height = row_count });
    @memset(surface.buffer, .{ .style = look.ground });
    const width: usize = fit.width;
    @memcpy(surface.buffer[width * title_rows ..][0 .. width * body_rows], content.buffer[0 .. width * body_rows]);
    if (title_rows != 0) _ = cell_line.paint(ctx, surface, self.prompt.title, 0, 0, look.title, fit.width);
    if (full) {
        const first_row = title_rows + body_rows;
        const origin = Dialog.origin(size, surface.size);
        self.shown = .{ .row = origin.row + first_row, .col = origin.col, .width = fit.width };
        for (self.prompt.choices, 0..) |choice, i| {
            const style = if (i == self.selected) look.selection else look.ground;
            _ = cell_line.paint(ctx, surface, choice.label, 0, first_row + @as(u16, @intCast(i)), style, fit.width);
        }
    }
    const footer = if (full) "Enter Select    Esc Cancel" else "Enlarge terminal    Esc Cancel";
    _ = cell_line.paint(ctx, surface, footer, 0, row_count - 1, look.quiet, fit.width);
    var cover = try Dialog.lay(ctx, drawing, look, surface, size, .{ .title = self.prompt.title });
    cover.widget = self.widget();
    return cover;
}

test "Host recovery prompt requires visible placement and a visible action" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prompt: Self = .{
        .caps = .{ .unicode = true },
        .prompt = .{
            .title = "Reset Host settings?",
            .lines = &.{ "Host settings folder /tmp/settings", "Store /other/selected/store", "Backup /tmp/settings/host.json.invalid-0123456789abcdef" },
            .choices = &.{ .{ .action = .back, .label = "Cancel" }, .{ .action = .reset, .label = "Back up and reset" } },
        },
    };
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = a, .cmds = .empty };
    _ = try draw(&prompt, .{ .arena = a, .cell_arena = a, .min = .{}, .max = .{ .width = 22, .height = 5 }, .cell_size = .{} });
    try event(&prompt, &events, .{ .key_press = .{ .codepoint = vaxis.Key.enter } });
    try std.testing.expectEqual(null, prompt.answered);
    _ = try draw(&prompt, .{ .arena = a, .cell_arena = a, .min = .{}, .max = .{ .width = 46, .height = 30 }, .cell_size = .{} });
    try event(&prompt, &events, .{ .key_press = .{ .codepoint = vaxis.Key.down } });
    try event(&prompt, &events, .{ .key_press = .{ .codepoint = vaxis.Key.enter } });
    try std.testing.expectEqual(Action.reset, prompt.answered.?);
}

test "Host recovery can leave an unreadable settings incident without any write" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const init: std.process.Init = .{ .minimal = .{ .args = .{ .vector = &.{} }, .environ = .empty }, .arena = &arena, .gpa = gpa, .io = io, .environ_map = &environ, .preopens = .empty };
    var root = try @import("socket_fixture.zig").Directory.init();
    defer root.cleanup();
    try root.dir.symLink(io, "not-a-settings-file", "host.json", .{});
    const directory = root.root[0..root.root_len];
    const incident = (try host_start.invalidSavedSettings(init, directory)).?;
    try std.testing.expectEqual(null, incident.revision);
    const Cancel = struct {
        fn select(_: std.process.Init, prompt: Prompt) !?Action {
            try std.testing.expectEqualStrings("Rui couldn’t start", prompt.title);
            try std.testing.expectEqual(@as(usize, 1), prompt.choices.len);
            try std.testing.expectEqual(Action.retry, prompt.choices[0].action);
            return null;
        }
    };
    try std.testing.expect((try recoverUsing(init, incident, .invalid, Cancel.select, @import("TerminalEditor.zig").readLine)) == null);
    try std.testing.expectEqual(.sym_link, (try root.dir.statFile(io, "host.json", .{ .follow_symlinks = false })).kind);
    try std.testing.expectError(error.FileNotFound, root.dir.statFile(io, ".host.json.lock", .{}));
}
