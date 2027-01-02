const frames = @import("tui_profile.zig");
const timing = @import("profile.zig");
const std = @import("std");
const stall = @import("tui_stall.zig");
const glyphs = @import("widgets/glyphs.zig");
const Caps = @import("terminal.zig").Caps;
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const SplitView = vxfw.SplitView;
const AppSettings = @import("app_settings.zig");
const Dialog = @import("Dialog.zig");
const TerminalApp = @import("TerminalApp.zig");
const app_input = @import("app_input.zig");
const tui_settle = @import("tui_settle.zig");
const ticket_ledger = @import("ticket_ledger.zig");
const Input = @import("SessionInput.zig");
const client_core = @import("client_core.zig");
const Self = @This();
const focus_place = @import("focus_place.zig");

const chat_open = @import("chat_open.zig");
const Switch = struct {
    handoff: chat_open.Handoff,
    projection: chat_open.Projection = .{},
    permission_row: ?focus_place.Rect = null,
    arena: std.heap.ArenaAllocator,
    cells: []const vaxis.Cell = &.{},
    size: vxfw.Size = .{ .width = 0, .height = 0 },
};

pub const list_width = 40;
pub const split_at = app_input.split_at;
const list_min_width = 24;
const chat_min_width = 48;

pub const Keys = struct {
    takes_text: ?*const fn (*anyopaque, vaxis.Key) bool = null,
    context: *anyopaque,
    take: *const fn (*anyopaque, *vxfw.EventContext, vxfw.Event, app_input.Effects.Delivery) anyerror!void,
};

pub const Activate = *const fn (*anyopaque, *vxfw.EventContext) anyerror!void;
pub const Candidate = struct {
    target: app_input.Target,
    widget: vxfw.Widget,
    pointer_cover: ?vxfw.Widget = null,
    activate: ?Activate = null,
    activation_context: ?*anyopaque = null,
};
const PointerRegion = struct {
    bounds: focus_place.Rect,
    cover: ?focus_place.Rect,

    fn contains(self: PointerRegion, row: i32, col: i32) bool {
        if (self.cover) |cover| if (cover.contains(row, col)) return false;
        return self.bounds.contains(row, col);
    }
};
pub const Projection = app_input.Projection;
pub const PermissionSelector = struct { widget: vxfw.Widget, origin: vxfw.RelativePoint };
pub const FocusOwner = struct {
    context: *anyopaque,
    changed: *const fn (*anyopaque) void,
    cancel_footer_choice: ?*const fn (*anyopaque) void = null,
    hidden_frame: ?*const fn (*anyopaque) void = null,
    cancel_pointer: ?*const fn (*anyopaque) void = null,
    accepts_tab: ?*const fn (*anyopaque) bool = null,
    modal: ?*const fn (*anyopaque) bool = null,
    permission_selector: ?*const fn (*anyopaque) ?PermissionSelector = null,
    cover: ?*const fn (*anyopaque) ?vxfw.Widget = null,
    candidates: *const fn (*anyopaque, *[std.enums.values(app_input.Target).len]Candidate) Projection,
    clipboard: ?struct {
        target: *const fn (*anyopaque) ?Input.Insertion,
        paste: *const fn (*anyopaque, *vxfw.EventContext, *vxfw.clipboard.Result) anyerror!void,
    } = null,
};

pub const Readiness = union(enum) {
    immediate,
    staged: *const fn (*anyopaque, ?@import("overview_search.zig").Activity) chat_open.Landing,
};

pub const Attachment = struct {
    widget: vxfw.Widget,
    readiness: Readiness,
    keys: ?Keys = null,
};

pub const MainPresentation = struct {
    context: *anyopaque,
    close: *const fn (*anyopaque) void,
};
clipboard_target: ?Input.PasteTarget = null,
tickets: ticket_ledger.Ledger = .{},

main_presentation: ?MainPresentation = null,
presentation_hold: ?struct { context: *anyopaque, held: *const fn (*anyopaque, u16) bool } = null,
pointer_free: ?struct { context: *anyopaque, free: *const fn (*anyopaque, *vxfw.EventContext, bool) bool } = null,
frame_drawn: ?struct { context: *anyopaque, drawn: *const fn (*anyopaque, ?chat_open.Visit) void } = null,
list_entered: ?struct { context: *anyopaque, entered: *const fn (*anyopaque, bool) anyerror!void } = null,
settle: ?struct { state: tui_settle.State = .{}, context: *anyopaque, report: *const fn (*anyopaque, u16) anyerror!void, explain: *const fn (*anyopaque, tui_settle.Explanation) anyerror!void } = null,

overview: vxfw.Widget,
overview_keys: ?Keys = null,
search: ?*const @import("overview_search.zig").Search = null,
session_focus: ?FocusOwner = null,
settings_control: ?vxfw.Widget = null,
settings_activate: ?Activate = null,
settings_activate_context: ?*anyopaque = null,
focus_frame: app_input.Frame = .{},
drawn_focus: [std.enums.values(app_input.Target).len]Candidate = undefined,
pointer_regions: [std.enums.values(app_input.Target).len]?PointerRegion = @splat(null),
list: vxfw.Widget,
sidebar: SplitView = .{
    .lhs = undefined,
    .rhs = undefined,
    .width = list_width,
    .min_width = list_min_width,
    .min_other_width = chat_min_width,
},
session: ?vxfw.Widget = null,
committed: chat_open.Visible = .none,
switching: ?Switch = null,
session_keys: ?Keys = null,
session_readiness: Readiness = .immediate,
settings_page: AppSettings = .{},
before_settings: WindowFocus = .{},
settings_hold: Dialog.Hold = .{},
sign_in: ?vxfw.Widget = null,
input: app_input.State = .{},
size: vxfw.Size = .{},

fn clipboardTarget(self: *const Self) ?Input.PasteTarget {
    if (self.session == null or self.switching != null) return null;
    const generation = self.input.clipboardDestination() orelse return null;
    const owner = self.session_focus orelse return null;
    const receiver = owner.clipboard orelse return null;
    return .{ .generation = generation, .insertion = receiver.target(owner.context) orelse return null };
}

pub fn clipboardGeneration(root: vxfw.Widget) ?u64 {
    const self: *Self = @ptrCast(@alignCast(root.userdata));
    const target = self.clipboardTarget();
    if (!std.meta.eql(target, self.clipboard_target)) {
        self.clipboard_target = target;
        self.tickets.supersede(.clipboard_paste);
    }
    return if (target != null) self.tickets.issue(.clipboard_paste).epoch else null;
}

fn deliverClipboard(self: *Self, ctx: *vxfw.EventContext, result: *vxfw.clipboard.Result) !void {
    if (self.clipboard_target == null or !std.meta.eql(self.clipboard_target, self.clipboardTarget()) or
        self.tickets.admit(.{ .slot = .clipboard_paste, .epoch = result.generation }, .read) != .apply) return;
    const owner = self.session_focus.?;
    try owner.clipboard.?.paste(owner.context, ctx, result);
}

pub fn widget(self: *Self) vxfw.Widget {
    return .{ .userdata = self, .captureHandler = capture, .eventHandler = event, .drawFn = draw };
}

pub const Link = struct {
    context: *anyopaque,

    pub fn of(shown: *Self) Link {
        return .{ .context = shown };
    }

    fn root(self: Link) *Self {
        return @ptrCast(@alignCast(self.context));
    }

    pub fn input(self: Link) *app_input.State {
        return &self.root().input;
    }

    pub fn coverSize(self: Link) vxfw.Size {
        return self.root().size;
    }

    pub fn openMcp(self: Link, ctx: *vxfw.EventContext) !void {
        try self.root().openSettings(ctx);
        self.root().settings_page.openMcp();
    }

    pub fn sessionMain(self: Link) bool {
        const shown = self.root();
        return shown.switching == null and shown.chooseLayout(.front).pane == .session;
    }

    pub fn temporaryPermission(self: Link) bool {
        const pending = self.root().switching orelse return false;
        return pending.projection.showing() == .permission;
    }

    pub fn canInstall(self: Link) bool {
        const shown = self.root();
        return client_core.Navigation.canInstall(shown.input, shown.residentMatches());
    }

    pub fn listVisible(self: Link) bool {
        return self.root().listVisible();
    }

    pub fn focusInput(self: Link, ctx: *vxfw.EventContext) !void {
        return self.root().focusInput(ctx);
    }

    pub fn enterOverview(self: Link, ctx: *vxfw.EventContext) !void {
        return self.root().navigate(ctx, .back_to_list);
    }

    pub fn ownSessionFocus(self: Link, owner: FocusOwner) void {
        self.root().session_focus = owner;
    }
};

pub fn listVisible(self: *const Self) bool {
    return self.size.width > 0 and self.size.height > 0 and self.chooseLayout(.front).showsList();
}

const Layout = app_input.Layout;

fn chooseLayout(self: *const Self, plane: enum { front, background }) Layout {
    std.debug.assert(!self.input.signInOpen() or self.sign_in != null);
    const wide = app_input.sideBySide(self.size.width);
    if (plane == .front and !self.input.onMain()) return app_input.layout(self.input, self.session != null, wide);
    if (self.switching) |pending| switch (pending.projection.showing()) {
        .publish => {},
        .permission => return .{ .split = wide, .pane = .session },
        .held => return if (self.holdingList())
            .{ .split = false, .pane = .overview }
        else
            .{ .split = wide, .pane = .session },
    };
    return app_input.drawnLayout(self.input, self.session != null, wide);
}

fn closeMainPresentation(self: *Self) void {
    if (self.main_presentation) |owner| owner.close(owner.context);
}

pub fn closePresentations(self: *Self) void {
    self.closeMainPresentation();
    self.settings_page.cancelChoice();
}

pub fn keepBackgroundFocus(self: *const Self, ctx: *vxfw.EventContext, checkpoint: vxfw.EventContext.CommandCheckpoint) void {
    if (self.input.onMain() and self.input.mainFocused()) return;
    ctx.discardFocusRequestsSince(checkpoint);
}

pub fn openSession(self: *Self, ctx: *vxfw.EventContext, child: Attachment) !void {
    std.debug.assert(self.session == null);
    self.focus_frame = .{};
    self.pointer_regions = @splat(null);
    self.session = child.widget;
    self.session_keys = child.keys;
    self.session_readiness = child.readiness;
    const checkpoint = ctx.commandCheckpoint();
    if (self.switching == null or self.input.onMain()) try self.showMain(ctx);
    try child.widget.handleEvent(ctx, .init);
    self.keepBackgroundFocus(ctx, checkpoint);
    ctx.redraw = true;
}

pub fn showMain(self: *Self, ctx: *vxfw.EventContext) !void {
    try self.navigate(ctx, .show_main);
}

pub fn focusChat(self: *Self, ctx: *vxfw.EventContext) !void {
    try self.navigate(ctx, .focus_chat);
}

pub fn focusInput(self: *Self, ctx: *vxfw.EventContext) !void {
    try self.navigate(ctx, .focus_input);
}

const WindowFocus = app_input.WindowFocus;

pub fn preferredWidth(self: *const Self) u16 {
    return self.sidebar.width;
}

pub fn restoreWidth(self: *Self, width: u16) void {
    if (width >= self.sidebar.min_width) self.sidebar.width = width;
}

pub fn windowFocus(self: *const Self) WindowFocus {
    if (self.input.settingsOpen()) return self.before_settings;
    return self.input.windowFocus();
}

pub fn resumeFocus(self: *Self, ctx: *vxfw.EventContext, saved: WindowFocus, draft: bool) !void {
    try self.navigate(ctx, .{ .restore_window = .{ .focus = saved, .draft = draft } });
}

pub fn openSettings(self: *Self, ctx: *vxfw.EventContext) !void {
    try self.settings_page.show();
    self.before_settings = self.windowFocus();
    self.closeMainPresentation();
    try self.navigate(ctx, .open_settings);
}

pub fn openingFile(self: *const Self) bool {
    return self.settings_page.openingFile();
}

pub fn editFile(self: *Self) void {
    self.settings_page.editFile();
}

pub fn closeSettingsReference(self: *Self) void {
    self.settings_page.closeReference();
}

pub fn updateConnections(self: *Self, update: AppSettings.ConnectionUpdate) void {
    self.settings_page.updateConnections(update);
}

pub fn openStartupModel(self: *Self, ctx: *vxfw.EventContext, provider: @import("connection_name.zig").Name) !void {
    try self.openSettings(ctx);
    self.settings_page.openStartupModel(provider);
}

pub fn openSignIn(self: *Self, ctx: *vxfw.EventContext) !void {
    self.closeMainPresentation();
    try self.navigate(ctx, .open_sign_in);
}

pub fn closeSignIn(self: *Self, ctx: *vxfw.EventContext) !void {
    try self.navigate(ctx, .close_sign_in);
}

pub fn addNamedConnection(self: *Self, ctx: *vxfw.EventContext, choice: @import("sign_in.zig").Named) !void {
    try self.closeSignIn(ctx);
    self.settings_page.addNamed(choice);
}

pub fn signedIn(self: *Self, ctx: *vxfw.EventContext, restore: @FieldType(client_core.Activation, "restore")) !void {
    switch (restore) {
        .settings => {
            self.settings_page.credentialsChanged();
            try self.closeSignIn(ctx);
        },
        .main => {
            self.recordFrame(.none);
            try self.navigate(ctx, .signed_in);
        },
    }
}

fn navigate(self: *Self, ctx: *vxfw.EventContext, request: app_input.Input) !void {
    const effects = app_input.step(&self.input, self.facts(null), request);
    std.debug.assert(effects.route == .pass);
    try self.apply(ctx, effects, null);
}

fn facts(self: *const Self, key: ?vaxis.Key) app_input.Facts {
    const session_open = self.session != null;
    var frame = self.focus_frame;
    frame.markModal(if (self.focusOwner()) |owner| if (owner.modal) |modal| modal(owner.context) else frame.isModal() else false);
    if (!self.input.settingsOpen()) return .{ .session_open = session_open, .wide = app_input.sideBySide(self.size.width), .frame = frame, .accepts_tab = if (self.focusOwner()) |owner| if (owner.accepts_tab) |accepts| accepts(owner.context) else false else false };
    return .{ .session_open = session_open and self.switching == null, .settings = self.settings_page.inputFacts(key) };
}

fn apply(self: *Self, ctx: *vxfw.EventContext, effects: app_input.Effects, routed: ?vxfw.Event) !void {
    switch (effects.page) {
        .keep => {},
        .close_reference => self.closeSettingsReference(),
        .back => self.settings_page.back(),
        .reset => {
            self.closePresentations();
            self.closeSettingsReference();
        },
    }
    if (effects.cancel_footer_choice) if (self.session_focus) |owner| {
        if (owner.cancel_footer_choice) |cancel| cancel(owner.context);
    };
    if (effects.field != null or effects.focus != null) if (self.session_focus) |owner| {
        if (owner.cancel_pointer) |cancel| cancel(owner.context);
        if (effects.field != null or routed != null) owner.changed(owner.context);
        ctx.redraw = true;
    };
    if (effects.activate) |target| for (self.drawn_focus[0..self.focus_frame.count()]) |candidate| {
        if (candidate.target == target) {
            if (candidate.activate) |activate| try activate(candidate.activation_context orelse candidate.widget.userdata, ctx);
            break;
        }
    };
    if (effects.focus) |focus| try ctx.requestFocus(switch (focus) {
        .main => self.session orelse if (self.input.listCaret() and self.search != null and self.search.?.presentation() != null) self.widget() else self.overview,
        .list, .current_chat, .pointed_list => self.widget(),
        .settings => self.settings_page.widget(),
        .sign_in => self.sign_in.?,
    });
    if (effects.focus == .list or effects.focus == .current_chat) {
        if (self.list_entered) |hook| try hook.entered(hook.context, effects.focus == .current_chat);
    }
    switch (effects.route) {
        .pass => {},
        .sign_in, .connection_editor => {
            const target = if (effects.route == .sign_in) self.sign_in.? else self.settings_page.widget();
            try target.handleEvent(ctx, routed.?);
            ctx.consumeEvent();
        },
        .overview => |delivery| {
            if (self.overview_keys) |keys| try keys.take(keys.context, ctx, routed.?, delivery) else try self.overview.handleEvent(ctx, routed.?);
            ctx.consumeEvent();
        },
        .session => |delivery| {
            if (self.session_keys) |keys| try keys.take(keys.context, ctx, routed.?, delivery) else try self.session.?.handleEvent(ctx, routed.?);
            ctx.consumeEvent();
        },
        .colors => {
            try self.overview.handleEvent(ctx, routed.?);
            ctx.consumeEvent();
        },
        .swallow => ctx.consumeEvent(),
    }
    if (effects.redraw) ctx.redraw = true;
}

pub fn focusList(self: *Self, ctx: *vxfw.EventContext) !bool {
    const effect = app_input.step(&self.input, self.facts(null), .{ .focus_sidebar = .enter });
    try self.apply(ctx, effect, null);
    return effect.focus == .list;
}

pub fn pressList(self: *Self, ctx: *vxfw.EventContext) !void {
    if (self.switching == null) try self.navigate(ctx, .{ .focus_sidebar = .point });
}

pub fn focusSearch(self: *Self, ctx: *vxfw.EventContext) !void {
    try self.navigate(ctx, .focus_search);
}

pub fn endSwitch(self: *Self) void {
    const interval = self.takeSwitch() orelse return;
    frames.switched(interval, .cancelled);
}

fn takeSwitch(self: *Self) ?chat_open.Handoff.Interval {
    const pending = if (self.switching) |*active| active else return null;
    const interval = pending.handoff.interval();
    pending.arena.deinit();
    self.switching = null;
    return interval;
}

pub fn beginSwitch(self: *Self, gpa: std.mem.Allocator, vx: *vaxis.Vaxis, from: ?[@import("session_id.zig").bytes]u8) !void {
    if (self.switching != null or !self.input.onMain()) return;
    const handoff = chat_open.Handoff.start(self.committed, self.input.listFocused(), from, timing.begin()) orelse return;
    self.focus_frame = .{};
    self.pointer_regions = @splat(null);
    self.clipboard_target = null;
    self.tickets.supersede(.clipboard_paste);
    self.switching = .{ .arena = .init(gpa), .handoff = handoff };
    errdefer self.endSwitch();
    const pending = &self.switching.?;
    if (self.committed != .chat) return;
    try self.captureCells(vx, pending);
}

fn captureCells(self: *Self, vx: *vaxis.Vaxis, pending: *Switch) !void {
    const last = &vx.screen_last;
    if (last.width != self.size.width or last.height != self.size.height) return;
    const width = if (app_input.sideBySide(last.width)) self.sidebar.geometry().rhs.width else last.width;
    if (width == 0 or width > last.width) return;
    const arena = pending.arena.allocator();
    const cells = try arena.alloc(vaxis.Cell, @as(usize, width) * last.height);
    @memset(cells, .{});
    const ascii = try arena.alloc(u8, cells.len);
    for (cells, 0..) |*cell, index| {
        const row = index / width;
        const col = last.width - width + index % width;
        const previous = last.buf[row * last.width + col];
        if (previous.skipped) continue;
        const glyph = previous.char.slice();
        cell.style = previous.style;
        cell.default = previous.default;
        if (glyph.len == 1) {
            ascii[index] = glyph[0];
            cell.char = .{ .grapheme = ascii[index..][0..1] };
        } else cell.char = .{ .grapheme = try arena.dupe(u8, glyph), .width = 0 };
    }
    pending.cells = cells;
    pending.size = .{ .width = width, .height = last.height };
}

pub fn visit(self: *Self, change: chat_open.VisitEvent) void {
    if (self.switching) |*pending| pending.projection.update(&pending.handoff, change);
}

fn residentMatches(self: *const Self) bool {
    const pending = self.switching orelse return true;
    return pending.projection.matches(pending.handoff);
}

fn landing(self: *const Self) chat_open.Landing {
    if (self.switching == null or !self.residentMatches()) return .waiting;
    const session = self.session orelse return .waiting;
    const target = self.switching.?.handoff.view().visit orelse return .waiting;
    const activity = target.activity();
    return switch (self.session_readiness) {
        .immediate => if (activity == null) .ready else .unavailable,
        .staged => |report| report(session.userdata, activity),
    };
}

pub fn heldOrigin(self: *const Self) ?chat_open.Handoff.Origin {
    const pending = self.switching orelse return null;
    if (pending.projection.showing() != .held) return null;
    return pending.handoff.view().destination_on_cancel;
}

pub fn holdingList(self: *const Self) bool {
    const pending = self.switching orelse return false;
    return pending.projection.holdsList(pending.handoff, app_input.sideBySide(self.size.width));
}

pub fn switchNotice(self: *const Self, arena: std.mem.Allocator) std.mem.Allocator.Error!?[]const u8 {
    const pending = self.switching orelse return null;
    if (pending.projection.showing() != .held) return null;
    if (self.landing() == .unavailable) {
        const failed = pending.handoff.view().visit orelse return null;
        return try std.fmt.allocPrint(arena, "{s} unavailable. ctrl+r retry  Esc cancel", .{&failed.destination()});
    }
    return if (pending.handoff.view().show_rejection) @import("session_notice.zig").switch_rejection else null;
}

pub fn restoreSwitchFocus(self: *Self, ctx: *vxfw.EventContext) !void {
    if (!self.input.onMain() or self.input.inPaste()) return;
    const pending = self.switching orelse return;
    switch (self.landing()) {
        .waiting, .unavailable => if (pending.projection.showing() != .permission) return,
        .permission => if (pending.projection.allowed(.permission) == .permission) return else try ctx.requestFocus(self.session.?),
        .ready => switch (pending.handoff.view().visit.?.requestedFocus()) {
            .chat => try ctx.requestFocus(self.session.?),
            .list, .search => try ctx.requestFocus(self.widget()),
        },
    }
    ctx.redraw = true;
}

fn switchingPane(self: *Self) vxfw.Widget {
    return .{ .userdata = self, .drawFn = drawSwitch };
}

fn drawSwitch(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *Self = @ptrCast(@alignCast(raw));
    const pending = &self.switching.?;
    const size = ctx.max.size();
    const notice = try self.switchNotice(ctx.cell_arena);
    if (std.meta.eql(pending.size, size)) {
        const surface = try vxfw.Surface.init(ctx.cell_arena, self.switchingPane(), size);
        @memcpy(surface.buffer, pending.cells);
        if (notice) |words| {
            if (size.height == 0) return surface;
            for (surface.buffer[0..size.width], 0..) |*cell, i| {
                cell.* = .{ .char = .{ .grapheme = if (i < words.len) words[i..][0..1] else " " }, .style = .{ .reverse = true } };
            }
        }
        return surface;
    }
    const loading: vxfw.Text = .{ .text = notice orelse glyphs.text(self.appCaps().drawsUnicode(), "Opening…") };
    var surface = try loading.widget().draw(ctx);
    surface.widget = self.switchingPane();
    return surface;
}

pub fn closeSession(self: *Self, ctx: *vxfw.EventContext) !void {
    self.closeMainPresentation();
    self.focus_frame = .{};
    self.pointer_regions = @splat(null);
    self.session = null;
    self.visit(.unbound);
    self.session_keys = null;
    self.session_readiness = .immediate;
    self.session_focus = null;
    if (!self.input.settingsOpen()) self.settings_page.cancelChoice();
    try self.navigate(ctx, .session_closed);
    ctx.redraw = true;
}

fn routeSwitchControl(self: *Self, ctx: *vxfw.EventContext, routed: vxfw.Event) !bool {
    const projection = self.switching.?.projection;
    const controls = projection.allowed(self.landing());
    if (routed == .mouse) {
        if (projection.showing() == .permission or self.switching.?.permission_row != null) {
            if (self.sidebar.geometry().regionAt(routed.mouse) == .lhs) return true;
            if (controls == .permission) if (self.switching.?.permission_row) |row| {
                if (row.contains(routed.mouse.row, routed.mouse.col)) return true;
            };
            ctx.consumeEvent();
            return true;
        }
        return controls == .search and self.holdingList();
    }
    if (routed != .key_press) return false;
    const keypress = @import("keypress.zig");
    const key = keypress.named(routed.key_press);
    switch (controls) {
        .none => return false,
        .retry => if (key != .ctrl_r) return false,
        .search => if (!self.input.listFocused()) return false,
        .permission => {
            if (key != .left and key != .right and !keypress.isEnter(routed.key_press)) return false;
            try self.apply(ctx, .{ .route = .{ .session = .{ .under = .main, .pasted = false, .list_origin = false } } }, routed);
            ctx.consumeAndRedraw();
            return true;
        },
    }
    try self.apply(ctx, .{ .route = .{ .overview = .{ .under = .main, .pasted = false, .list_origin = controls == .search } } }, routed);
    ctx.consumeAndRedraw();
    return true;
}

fn capture(raw: *anyopaque, ctx: *vxfw.EventContext, routed: vxfw.Event) !void {
    _ = stall.mark(.input);
    const routing = switch (routed) {
        .key_press, .paste_start, .paste_end => timing.begin(),
        .mouse => |mouse| if (mouse.type == .press or mouse.type == .release) timing.begin() else 0,
        else => 0,
    };
    defer frames.finish(routing, .{ .input = .{ .redraw = ctx.redraw } });
    return routeInput(raw, ctx, routed);
}

fn routeInput(raw: *anyopaque, ctx: *vxfw.EventContext, routed: vxfw.Event) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (routed == .focus_out and self.input.signInOpen() and self.input.settingsOpen()) return self.sign_in.?.handleEvent(ctx, routed);
    if (self.settle) |*settle| if (routed == .key_press) switch (settle.state.take(routed.key_press.codepoint)) {
        .other => {},
        .fence => {
            ctx.consumeEvent();
            return;
        },
        .probe => {
            try settle.explain(settle.context, settle.state.explanation());
            ctx.consumeEvent();
            return;
        },
    };
    if (self.switching != null and self.input.onMain() and !self.input.inPaste()) {
        if (try self.routeSwitchControl(ctx, routed)) return;
    }
    if (self.switching != null or self.input.inPaste()) {
        const input: chat_open.Handoff.Input = switch (routed) {
            .mouse => |mouse| .{ .pointer = self.sidebar.geometry().regionAt(mouse) == .lhs },
            .key_press => |key| .{ .key = @import("tui_keys.zig").intentOf(@import("keypress.zig").named(key)) },
            .paste_start => .paste_start,
            .paste_end => .paste_end,
            else => .other,
        };
        switch (chat_open.Handoff.route(&self.input, if (self.switching) |*held| &held.handoff else null, input)) {
            .list => return,
            .pass => {},
            .ignore => return ctx.consumeEvent(),
            .reject => return ctx.consumeAndRedraw(),
            .cancel => {
                try self.overview.handleEvent(ctx, routed);
                return ctx.consumeAndRedraw();
            },
            .drain => {
                try self.restoreSwitchFocus(ctx);
                return ctx.consumeAndRedraw();
            },
        }
    }
    if (routed == .key_press) {
        @import("widgets/Hover.zig").keyPressed();
        ctx.redraw = true;
    }
    if (routed == .mouse and routed.mouse.button == .left and routed.mouse.type == .press) if (self.settings_hold.leave) |spot| if (spot.contains(routed.mouse.row, routed.mouse.col))
        return routeInput(raw, ctx, .{ .key_press = .{ .codepoint = vaxis.Key.escape } });
    const searching = if (self.search) |search| search.presentation() != null else false;
    if (searching and self.input.onMain() and !self.input.listFocused() and self.session != null and !self.input.inPaste() and routed == .key_press and !self.facts(routed.key_press).frame.isModal() and @import("keypress.zig").named(routed.key_press) == .escape) {
        if (self.overview_keys) |keys| {
            try keys.take(keys.context, ctx, routed, .{ .under = .main, .pasted = self.input.inPaste(), .list_origin = self.input.listFocused() or self.session == null });
            ctx.consumeEvent();
            return;
        }
    }
    if (routed == .mouse) if (try self.captureSelection(ctx, routed.mouse)) return;
    const interrupt = switch (routed) {
        .mouse => |mouse| mouse.type == .press or mouse.type == .motion,
        .key_press => |key| !self.input.inPaste() and switch (@import("keypress.zig").classify(key)) {
            .key, .enter, .edit, .text => true,
            .chord, .control, .none => false,
        },
        .focus_out, .paste_start => true,
        else => false,
    };
    var input: app_input.Input = switch (routed) {
        .key_press => |key| .{ .key = .{ .intent = @import("tui_keys.zig").intentOf(@import("keypress.zig").named(key)), .enter = @import("keypress.zig").isEnter(key), .printable = @import("keypress.zig").classify(key) == .text } },
        .paste_start => .paste_start,
        .paste_end => .paste_end,
        .mouse => |mouse| .{ .mouse = self.mouseInput(mouse) },
        .key_release => .key_release,
        .color_report, .color_scheme => .colors,
        else => .other,
    };
    if (interrupt) if (self.pointer_free) |hook| {
        const escape = input == .key and input.key.intent == .escape;
        if (hook.free(hook.context, ctx, escape)) return ctx.consumeAndRedraw();
    };
    const key = if (routed == .key_press) routed.key_press else null;
    var input_facts = self.facts(key);
    input_facts.search_open = searching;
    if (self.input.listFocused() and input == .key and input.key.printable) {
        if (self.overview_keys) |keys| if (keys.takes_text) |takes| {
            if (takes(keys.context, routed.key_press)) input.key.printable = false;
        };
    }
    if (routed == .mouse and input.mouse != .divider_press and routed.mouse.button == .left and routed.mouse.type == .press and !routed.mouse.mods.alt) {
        const target = self.pointerTarget(routed.mouse);
        if (target == .settings_row or listPanePress(input.mouse, target)) {
            input = .{ .mouse = .click };
        } else input_facts.mouse_target = target;
    }
    try self.apply(ctx, app_input.step(&self.input, input_facts, input), routed);
}

fn pointerTarget(self: *const Self, mouse: vaxis.Mouse) ?app_input.Target {
    var hit: ?app_input.Target = null;
    for (self.focus_frame.slice(), 0..) |target, i| if (self.pointer_regions[i]) |rect| {
        if (rect.contains(mouse.row, mouse.col)) hit = target;
    };
    return hit;
}

fn listPanePress(kind: app_input.Input.Mouse, target: ?app_input.Target) bool {
    return kind == .list_click and (target == null or target == .list);
}

fn mouseInput(self: *const Self, mouse: vaxis.Mouse) app_input.Input.Mouse {
    const pointer: app_input.Pointer = .{
        .wheel = @import("widgets/pointer.zig").isWheel(mouse.button),
        .motion = mouse.type == .motion,
        .left_press = mouse.type == .press and mouse.button == .left and !mouse.mods.alt,
        .inside = mouse.row >= 0 and mouse.col >= 0 and mouse.row < self.size.height and mouse.col < self.size.width,
        .side = if (self.sidebar.geometry().regionAt(mouse)) |region| switch (region) {
            .lhs => .list,
            .divider => .divider,
            .rhs => .chat,
        } else null,
        .list_pane = self.chooseLayout(.front).pane == .overview,
    };
    return pointer.mouse();
}

fn captureSelection(self: *Self, ctx: *vxfw.EventContext, mouse: vaxis.Mouse) !bool {
    if (self.session == null or self.switching != null) return false;
    const route = switch (mouse.type) {
        .press, .motion => true,
        .drag, .release => mouse.button == .left or mouse.button == .none,
    };
    if (!route) return false;
    const captured = self.sidebar.geometry().mouseFor(.rhs, mouse);
    try self.session.?.captureEvent(ctx, .{ .mouse = captured });
    if (!ctx.consume_event) return false;
    if (mouse.type == .release) if (self.pointer_free) |hook| {
        _ = hook.free(hook.context, ctx, false);
    };
    return true;
}

fn event(raw: *anyopaque, ctx: *vxfw.EventContext, input: vxfw.Event) !void {
    _ = stall.mark(.dispatch);
    const self: *Self = @ptrCast(@alignCast(raw));
    switch (input) {
        .clipboard_read => |result| try self.deliverClipboard(ctx, result),
        .mouse => |mouse| {
            if (try self.captureSelection(ctx, mouse)) return;
            if (self.switching == null and mouse.type == .press and listPanePress(self.mouseInput(mouse), self.pointerTarget(mouse))) {
                try self.apply(ctx, app_input.step(&self.input, self.facts(null), .{ .mouse = .list_click }), input);
            }
            if (mouse.type == .release) if (self.pointer_free) |hook| {
                _ = hook.free(hook.context, ctx, false);
            };
        },
        .init => {
            if (self.input.settingsOpen()) {
                try ctx.requestFocus(self.settings_page.widget());
            } else {
                try ctx.requestFocus(self.overview);
                try self.overview.handleEvent(ctx, .init);
                if (self.input.signInOpen()) try ctx.requestFocus(if (self.input.settingsOpen()) self.settings_page.widget() else self.sign_in.?);
            }
            try ctx.tick(16, self.widget());
            ctx.redraw = true;
        },
        .tick => {
            if (TerminalApp.interrupted()) {
                ctx.quit = true;
                return;
            }
            const drawn = !ctx.redraw;
            const checkpoint = ctx.commandCheckpoint();
            try self.overview.handleEvent(ctx, .tick);
            if (ctx.quit) return;
            if (self.session) |session| try session.handleEvent(ctx, .tick);
            if (ctx.quit) return;
            self.keepBackgroundFocus(ctx, checkpoint);
            try self.restoreSwitchFocus(ctx);
            try self.settings_page.widget().handleEvent(ctx, .tick);
            if (ctx.quit) return;
            if (self.sign_in) |page| try page.handleEvent(ctx, .tick);
            if (ctx.quit) return;
            if (self.settle) |*settle| if (settle.state.step(.{
                .drawn = drawn,
                .changed = ctx.redraw or ctx.commandCheckpoint() != checkpoint,
                .running = @import("ClientTask.zig").running.load(.monotonic),
            })) |fence| try settle.report(settle.context, fence);
            try ctx.tick(16, self.widget());
        },
        else => {},
    }
}

fn focusOwner(self: *const Self) ?FocusOwner {
    if (self.switching) |pending| if (pending.projection.showing() != .publish) return null;
    return if (self.chooseLayout(.front).pane == .session) self.session_focus else null;
}

fn projectFocus(self: *Self, surface: vxfw.Surface, layout: Layout) void {
    self.focus_frame = .{};
    self.pointer_regions = @splat(null);
    const capacity = std.enums.values(app_input.Target).len;
    var candidates: [2 + capacity]Candidate = undefined;
    var sidebar: usize = 0;
    if (layout.showsList()) {
        candidates[0] = .{ .target = .list, .widget = if (layout.split) self.list else self.overview };
        sidebar = 1;
        if (self.settings_control) |control| {
            candidates[1] = .{ .target = .settings_row, .widget = control, .activate = self.settings_activate, .activation_context = self.settings_activate_context };
            sidebar = 2;
        }
    }
    var count = sidebar;
    if (self.focusOwner()) |owner| {
        const projection = owner.candidates(owner.context, candidates[sidebar..][0..capacity]);
        self.focus_frame.markModal(projection.modal);
        count += projection.len;
    }

    var regions: [candidates.len]?PointerRegion = undefined;
    resolveRegions(surface, candidates[0..count], regions[0..count]);
    for (candidates[0..sidebar], regions[0..sidebar]) |candidate, region| {
        self.appendFocus(candidate, region orelse continue);
    }

    const Placed = struct {
        candidate: Candidate,
        region: PointerRegion,
        fn less(_: void, a: @This(), b: @This()) bool {
            return a.region.bounds.before(b.region.bounds);
        }
    };
    var buffer: [capacity]Placed = undefined;
    var placed = std.ArrayList(Placed).initBuffer(&buffer);
    for (candidates[sidebar..count], regions[sidebar..count]) |candidate, region| {
        placed.appendAssumeCapacity(.{ .candidate = candidate, .region = region orelse continue });
    }
    std.mem.sort(Placed, placed.items, {}, Placed.less);
    for (placed.items) |item| self.appendFocus(item.candidate, item.region);
}

fn resolveRegions(surface: vxfw.Surface, candidates: []const Candidate, regions: []?PointerRegion) void {
    const capacity = 2 + std.enums.values(app_input.Target).len;
    var bounds: [capacity]?focus_place.Rect = undefined;
    var covers: [capacity]?focus_place.Rect = @splat(null);
    var buffer: [2 * capacity]focus_place.Request = undefined;
    var requests = std.ArrayList(focus_place.Request).initBuffer(&buffer);
    for (candidates, 0..) |candidate, i| {
        requests.appendAssumeCapacity(.{ .widget = candidate.widget, .result = &bounds[i] });
        if (candidate.pointer_cover) |cover| requests.appendAssumeCapacity(.{ .widget = cover, .result = &covers[i] });
    }
    focus_place.resolve(surface, requests.items);
    for (regions, 0..) |*region, i| {
        region.* = if (bounds[i]) |rect| .{ .bounds = rect, .cover = covers[i] } else null;
    }
}

fn appendFocus(self: *Self, candidate: Candidate, region: PointerRegion) void {
    if (std.mem.indexOfScalar(app_input.Target, self.focus_frame.slice(), candidate.target) != null) return;
    const index = self.focus_frame.count();
    self.drawn_focus[index] = candidate;
    self.pointer_regions[index] = region;
    self.focus_frame.append(candidate.target);
}

fn expectDividerUnchanged(split_frame: vxfw.Surface) !void {
    const rule = split_frame.children[1].surface;
    for (rule.buffer) |cell| {
        try std.testing.expectEqualStrings("│", cell.char.grapheme);
        try std.testing.expect(cell.style.eql(@import("widgets/Rule.zig").cell(true, .vertical, .{}).style));
    }
}

test "SUI-4 split pane focus dims only the inactive chat or sidebar" {
    const Pane = struct {
        glyph: []const u8,

        fn widget(self: *@This()) vxfw.Widget {
            return .{ .userdata = self, .drawFn = drawPane };
        }
        fn drawPane(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const surface = try vxfw.Surface.init(ctx.cell_arena, self.widget(), ctx.max.size());
            @memset(surface.buffer, .{ .char = .{ .grapheme = self.glyph, .width = 1 }, .style = .{ .fg = .{ .rgb = .{ 255, 255, 255 } }, .bg = .{ .rgb = .{ 0, 0, 0 } } } });
            return surface;
        }
    };
    var overview: Pane = .{ .glyph = "o" };
    var list: Pane = .{ .glyph = "l" };
    var chat: Pane = .{ .glyph = "c" };
    try std.testing.expect(!overview.widget().eql(list.widget()));
    try std.testing.expect(!list.widget().eql(chat.widget()));
    try std.testing.expect(!overview.widget().eql(chat.widget()));
    var root: Self = .{ .overview = overview.widget(), .list = list.widget(), .session = chat.widget() };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const drawAt = struct {
        fn run(root_: *Self, arena_: std.mem.Allocator, width: u16, height: u16) !vxfw.Surface {
            return root_.widget().draw(.{ .arena = arena_, .cell_arena = arena_, .min = .{}, .max = .{ .width = width, .height = height }, .cell_size = .{} });
        }
    }.run;

    root.input.area = .main;
    var frame = try drawAt(&root, arena.allocator(), 140, 26);
    var split_frame = frame.children[0].surface;
    try expectDividerUnchanged(split_frame);
    try std.testing.expectEqual(@as(u8, 209), split_frame.children[0].surface.buffer[0].style.fg.rgb[0]);
    try std.testing.expectEqual(@as(u8, 255), split_frame.children[2].surface.buffer[0].style.fg.rgb[0]);
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    try @import("testing/app_events.zig").mouse(&events, frame, .{ .col = 4, .row = 3, .button = .left, .type = .press, .mods = .{} });
    try std.testing.expect(root.input.listFocused());
    frame = try drawAt(&root, arena.allocator(), 140, 26);
    split_frame = frame.children[0].surface;
    try expectDividerUnchanged(split_frame);
    try std.testing.expectEqual(@as(u8, 255), split_frame.children[0].surface.buffer[0].style.fg.rgb[0]);
    try std.testing.expectEqual(@as(u8, 209), split_frame.children[2].surface.buffer[0].style.fg.rgb[0]);

    root.input.area = .main;
    frame = try drawAt(&root, arena.allocator(), 46, 26);
    try std.testing.expect(frame.children[0].surface.widget.eql(chat.widget()));
    try std.testing.expectEqual(@as(u8, 255), frame.children[0].surface.buffer[0].style.fg.rgb[0]);

    root.input.layer = .settings;
    frame = try drawAt(&root, arena.allocator(), 140, 26);
    try std.testing.expectEqual(@as(usize, 1), frame.children.len);
    const ground = @import("widget_style.zig").of(root.appCaps(), .{});
    for (frame.children[0].surface.buffer) |cell| try std.testing.expect(cell.style.eql(ground));
    try std.testing.expect(containsWidget(frame.children[0].surface, root.settings_page.widget()));
}

fn drawSplit(self: *Self, ctx: vxfw.DrawContext, pane: vxfw.Widget) std.mem.Allocator.Error!vxfw.Surface {
    self.sidebar.lhs = self.list;
    self.sidebar.rhs = pane;
    self.sidebar.draggable = self.switching == null and app_input.sidebarResizeAllowed(self.input, self.facts(null));
    const card = self.settings_page.backend != null;
    self.sidebar.resize_lhs_edge = card;
    self.sidebar.divider = if (card) " " else "│";
    self.sidebar.style = if (card) @import("widget_style.zig").of(self.appCaps(), .{}) else .{};
    return self.sidebar.widget().draw(ctx);
}

fn dimInactive(self: *Self, child: vxfw.Surface) void {
    const permission = if (self.switching) |pending| pending.projection.showing() == .permission else false;
    const inactive = if (permission or self.input.chatKeys()) self.list else self.session.?;
    for (child.children) |pane_surface| if (pane_surface.surface.widget.eql(inactive)) {
        @import("surface_dim.zig").dimSurface(pane_surface.surface, self.appCaps().colourless());
        break;
    };
}

fn permissionRow(self: *Self, surface: vxfw.Surface) ?focus_place.Rect {
    const owner = self.session_focus orelse return null;
    const selector = owner.permission_selector orelse return null;
    const card = selector(owner.context) orelse return null;
    var rect = focus_place.find(surface, card.widget) orelse return null;
    if (card.origin.row < 0 or card.origin.row >= rect.height or card.origin.col < 0 or card.origin.col >= rect.width) return null;
    rect.row += card.origin.row;
    rect.col += card.origin.col;
    rect.width -= card.origin.col;
    rect.height = 1;
    return rect;
}

fn switchSurface(self: *Self, layout: Layout, surface: vxfw.Surface) chat_open.Projection.Surface {
    const pending = &self.switching.?;
    if (pending.projection.showing() == .permission) {
        if (focus_place.find(surface, self.session.?) == null) return .none;
        pending.permission_row = self.permissionRow(surface);
        return if (pending.permission_row != null) .permission else .none;
    }
    if (layout.showsList() and focus_place.find(surface, if (layout.split) self.list else self.overview) != null) {
        if (self.input.listFocused() and self.search != null and self.search.?.presentation() != null) return .search;
        if (self.holdingList()) return .retained;
        if (self.input.listFocused()) return .list;
    }
    if (pending.projection.showing() == .held) return if (focus_place.find(surface, self.switchingPane()) != null) .retained else .none;
    return if (layout.pane == .session and focus_place.find(surface, self.session.?) != null) .chat else .none;
}

const Publication = struct { interval: chat_open.Handoff.Interval, visit: chat_open.Visit };

fn commitSwitch(self: *Self, layout: Layout, surface: vxfw.Surface) ?Publication {
    const pending = if (self.switching) |*active| active else return null;
    const shown = self.switchSurface(layout, surface);
    if (!pending.projection.drawn(pending.handoff, self.input, self.landing(), shown)) return null;
    const destination = pending.handoff.view().visit.?;
    return .{ .interval = self.takeSwitch().?, .visit = destination };
}

fn recordFrame(self: *Self, frame: chat_open.Visible) void {
    self.committed = if (self.switching == null) frame else switch (self.committed) {
        .chat, .transient_chat => .transient_chat,
        .none, .list => self.committed,
    };
}

fn visibleSession(self: *const Self) chat_open.Visible {
    return switch (self.session_readiness) {
        .immediate => .chat,
        .staged => |report| if (report(self.session.?.userdata, null) == .permission) .transient_chat else .chat,
    };
}

fn projectVisitFocus(self: *Self) void {
    const pending = self.switching orelse return;
    const target = pending.handoff.view().visit orelse return;
    if (!self.input.onMain() or self.input.inPaste()) return;
    const publish = pending.projection.showing() == .publish;
    const request: app_input.Input = switch (target.requestedFocus()) {
        .chat => if (publish and !self.input.draftFocused()) .focus_input else return,
        .search => if (pending.projection.showing() != .permission and !self.input.listFocused()) .focus_search else return,
        .list => if (publish and !self.input.listFocused()) .focus_search else return,
    };
    _ = app_input.step(&self.input, self.facts(null), request);
}

fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    _ = stall.mark(.render);
    const painting = timing.begin();
    defer frames.finish(painting, .paint);
    const drawn = try drawRoot(raw, ctx);
    if (drawn.published) |interval| frames.switched(interval, .published);
    return drawn.surface;
}

const Drawn = struct { surface: vxfw.Surface, published: ?chat_open.Handoff.Interval = null };

fn drawRoot(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!Drawn {
    const self: *Self = @ptrCast(@alignCast(raw));
    const size = ctx.max.size();
    self.size = size;
    self.sidebar.hide();
    const before = self.input;
    if (self.switching) |*pending| {
        pending.projection.revoke();
        pending.permission_row = null;
    }
    errdefer if (self.switching) |*pending| {
        pending.projection.revoke();
        self.input = before;
        self.sidebar.hide();
    };
    var session_shown = false;
    defer if (!session_shown) {
        if (self.session_focus) |owner| if (owner.hidden_frame) |hidden| hidden(owner.context);
    };
    if (self.presentation_hold) |hold| if (hold.held(hold.context, size.width)) {
        self.settings_page.retireFrame();
        const blank = try vxfw.Surface.init(ctx.cell_arena, self.widget(), size);
        self.recordFrame(.none);
        return .{ .surface = blank };
    };
    const signing = self.input.signInOpen();
    const covering = !self.input.onMain();
    const children = try ctx.arena.alloc(vxfw.SubSurface, 1);
    if (self.switching) |*pending| {
        if (size.width != 0 and size.height != 0) {
            pending.projection.prepare(pending.handoff, self.input, self.landing());
            self.projectVisitFocus();
        }
    }
    const publishing = if (self.switching) |pending| pending.projection.showing() == .publish else false;
    const switching = if (self.switching) |pending| pending.projection.showing() == .held else false;
    const layout = self.chooseLayout(.background);
    const child = if (covering)
        if (signing) try self.signInDialog(ctx) else try self.settingsDialog(ctx, size)
    else blk: {
        const pane = switch (layout.pane) {
            .overview => self.overview,
            .session => if (switching) self.switchingPane() else self.session.?,
            .sign_in, .settings => unreachable,
        };
        if (!layout.split) break :blk try pane.draw(ctx);
        const split = try self.drawSplit(ctx, pane);
        if (!switching or self.input.chatKeys()) self.dimInactive(split);
        break :blk split;
    };
    const chat_keys = self.input.chatKeys();
    const chat_cover: ?vxfw.Widget = if (switching or covering or layout.pane != .session or !chat_keys) null else if (self.session_focus) |owner| if (owner.cover) |cover| cover(owner.context) else null else null;
    if (chat_cover != null) self.sidebar.hide();
    children[0] = .{ .origin = .{ .row = 0, .col = 0 }, .surface = if (chat_cover) |cover| try cover.draw(ctx) else child };
    if (!covering or signing) {
        self.settings_hold = .{};
        self.settings_page.retireFrame();
    }
    session_shown = !switching and !covering and chat_cover == null and layout.pane == .session and size.width != 0 and size.height != 0;
    const published = if (!covering and chat_cover == null and size.width != 0 and size.height != 0) self.commitSwitch(layout, child) else null;
    if (publishing) if (self.switching) |*pending| {
        pending.projection.revoke();
        self.input = before;
        session_shown = false;
    };
    if (covering) {
        self.focus_frame = .{};
        self.pointer_regions = @splat(null);
    } else self.projectFocus(child, layout);
    self.recordFrame(if (session_shown and self.switching == null) self.visibleSession() else if (!covering and layout.pane == .overview and size.width != 0 and size.height != 0) .list else .none);
    if (self.frame_drawn) |hook| hook.drawn(hook.context, if (published) |chat| chat.visit else null);
    const caret = if (!covering and self.input.listCaret()) caretIn(children[0].surface, .{ .row = 0, .col = 0 }) else null;
    return .{
        .surface = .{ .size = size, .widget = self.widget(), .buffer = &.{}, .children = children, .cursor = caret },
        .published = if (published) |chat| chat.interval else null,
    };
}

fn caretIn(surface: vxfw.Surface, origin: vxfw.RelativePoint) ?vxfw.CursorState {
    if (surface.cursor) |cursor| return .{ .row = @intCast(origin.row + cursor.row), .col = @intCast(origin.col + cursor.col), .shape = cursor.shape };
    for (surface.children) |child| if (caretIn(child.surface, .{ .row = origin.row + child.origin.row, .col = origin.col + child.origin.col })) |found| return found;
    return null;
}

fn signInDialog(self: *Self, ctx: vxfw.DrawContext) !vxfw.Surface {
    var surface = try self.sign_in.?.draw(ctx);
    if (self.input.settingsOpen()) {
        surface.widget = self.settings_page.widget();
        surface.cursor = caretIn(surface, .{ .row = 0, .col = 0 });
    }
    return surface;
}

fn settingsDialog(self: *Self, ctx: vxfw.DrawContext, size: vxfw.Size) std.mem.Allocator.Error!vxfw.Surface {
    const look: Dialog.Look = .of(self.appCaps());
    const fit = Dialog.bound(size);
    const content = try self.settings_page.widget().draw(ctx.withConstraints(.{ .width = fit.width }, .{ .width = fit.width, .height = fit.height }));
    return self.settings_hold.lay(ctx, self.backgroundWidget(), look, content, size, self.settings_page.edgeLabels(), @backingInt(self.settings_page.shownPage()));
}

fn backgroundWidget(self: *Self) vxfw.Widget {
    return .{ .userdata = self, .drawFn = draw };
}

fn appCaps(self: *const Self) Caps {
    return if (self.settings_page.backend) |backend| backend.caps(backend.context) else .{};
}

fn inert(owner: vxfw.Widget) bool {
    return owner.eventHandler == null and owner.captureHandler == null;
}

test "App root switches between overview and Session without retaining the hidden screen" {
    const overview: vxfw.Text = .{ .text = "Overview" };
    const session: vxfw.Text = .{ .text = "Session" };
    var root: Self = .{ .overview = overview.widget(), .list = overview.widget() };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const draw_context: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .cell_arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 80, .height = 24 },
        .cell_size = .{},
    };
    var ctx: vxfw.EventContext = .{
        .io = std.testing.io,
        .alloc = arena.allocator(),
        .cmds = .empty,
    };
    const initial = try root.widget().draw(draw_context);
    try std.testing.expectEqual(@as(usize, 1), initial.children.len);
    try std.testing.expectEqualStrings("O", initial.children[0].surface.buffer[0].char.grapheme);
    try root.openSession(&ctx, .{ .widget = session.widget(), .readiness = .immediate });
    const opened = try root.widget().draw(draw_context);
    try std.testing.expectEqual(@as(usize, 1), opened.children.len);
    try std.testing.expectEqualStrings("S", opened.children[0].surface.buffer[0].char.grapheme);
    try root.closeSession(&ctx);
    const closed = try root.widget().draw(draw_context);
    try std.testing.expectEqualStrings("O", closed.children[0].surface.buffer[0].char.grapheme);
}

test "App root keeps the overview whole and places the list beside an open child at desktop widths" {
    const Pane = struct {
        fn widget(self: *@This()) vxfw.Widget {
            return .{ .userdata = self, .drawFn = @This().draw };
        }
        fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return .{ .widget = self.widget(), .size = ctx.max.size(), .buffer = &.{}, .children = &.{} };
        }
    };
    var whole: Pane = .{};
    var list: Pane = .{};
    var opened: Pane = .{};
    var root: Self = .{ .overview = whole.widget(), .list = list.widget() };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]bool{ false, true }) |active| {
        root.session = if (active) opened.widget() else null;
        for ([_]vxfw.Size{ .{ .width = 140, .height = 40 }, .{ .width = 46, .height = 26 }, .{ .width = 0, .height = 1 }, .{ .width = 1, .height = 1 }, .{ .width = 41, .height = 1 }, .{ .width = 99, .height = 1 }, .{ .width = 100, .height = 1 }, .{ .width = 100, .height = 0 } }) |size| {
            const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = size.width, .height = size.height }, .cell_size = .{} };
            const surface = try root.widget().draw(ctx);
            try std.testing.expectEqual(size, surface.size);
            const layout = surface.children[0].surface;
            if (active and app_input.sideBySide(size.width) and size.height > 0) {
                try std.testing.expectEqual(@as(usize, 3), layout.children.len);
                try std.testing.expect(layout.children[0].surface.widget.eql(list.widget()));
                try std.testing.expectEqual(vxfw.RelativePoint{ .row = 0, .col = 0 }, layout.children[0].origin);
                try std.testing.expectEqual(@as(u16, 40), layout.children[0].surface.size.width);
                try std.testing.expectEqual(@as(i17, 40), layout.children[1].origin.col);
                try std.testing.expectEqualStrings("│", layout.children[1].surface.buffer[0].char.grapheme);
                try std.testing.expectEqual(vxfw.RelativePoint{ .row = 0, .col = 41 }, layout.children[2].origin);
                try std.testing.expectEqual(size.width - 41, layout.children[2].surface.size.width);
                try std.testing.expect(layout.children[2].surface.widget.eql(if (active) opened.widget() else whole.widget()));
            } else if (!active or !app_input.sideBySide(size.width)) {
                try std.testing.expect(layout.widget.eql(if (active) opened.widget() else whole.widget()));
                try std.testing.expectEqual(size.width, layout.size.width);
            }
            for (layout.children) |child| {
                try std.testing.expect(child.origin.col >= 0 and child.origin.row >= 0);
                try std.testing.expect(child.origin.col + child.surface.size.width <= size.width);
                try std.testing.expect(child.origin.row + child.surface.size.height <= size.height);
            }
        }
    }
}

test "App root resizing keeps the open child's draft scroll and focus without another init" {
    const Pane = struct {
        draft: []const u8 = "kept draft",
        scroll: u16 = 7,
        inits: usize = 0,
        fn widget(self: *@This()) vxfw.Widget {
            return .{ .userdata = self, .eventHandler = @This().event, .drawFn = @This().draw };
        }
        fn event(raw: *anyopaque, _: *vxfw.EventContext, input: vxfw.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (input == .init) self.inits += 1;
        }
        fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return .{ .widget = self.widget(), .size = ctx.max.size(), .buffer = &.{}, .children = &.{}, .cursor = .{ .row = 0, .col = 0 } };
        }
    };
    var whole: Pane = .{};
    var list: Pane = .{};
    var opened: Pane = .{};
    var root: Self = .{ .overview = whole.widget(), .list = list.widget() };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    try root.openSession(&events, .{ .widget = opened.widget(), .readiness = .immediate });
    try std.testing.expectEqual(@as(usize, 1), events.cmds.items.len);
    try std.testing.expect(events.cmds.items[0].request_focus.eql(opened.widget()));
    for ([_]u16{ 140, 46, 99, 100, 46, 140 }) |width| {
        const surface = try root.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 26 }, .cell_size = .{} });
        try std.testing.expect(root.session.?.eql(opened.widget()));
        try std.testing.expectEqual(@as(usize, 1), events.cmds.items.len);
        try std.testing.expectEqual(@as(usize, 1), opened.inits);
        try std.testing.expectEqualStrings("kept draft", opened.draft);
        try std.testing.expectEqual(@as(u16, 7), opened.scroll);
        var screen: vaxis.Screen = try .init(arena.allocator(), .{ .cols = width, .rows = 26, .x_pixel = 0, .y_pixel = 0 });
        const window: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = width, .height = 26, .screen = &screen };
        try surface.render(window, opened.widget());
        try std.testing.expect(screen.cursor_vis);
        try std.testing.expectEqual(@as(u16, if (width >= 100) 41 else 0), screen.cursor.col);
    }
    try root.showMain(&events);
    try std.testing.expectEqual(@as(usize, 1), opened.inits);
    try std.testing.expectEqualStrings("kept draft", opened.draft);
    try std.testing.expectEqual(@as(u16, 7), opened.scroll);
    try std.testing.expect(events.cmds.items[1].request_focus.eql(opened.widget()));
    try root.closeSession(&events);
    try std.testing.expect(root.session == null);
    try std.testing.expect(events.cmds.items[2].request_focus.eql(whole.widget()));
}

fn containsWidget(surface: vxfw.Surface, target: vxfw.Widget) bool {
    if (surface.widget.eql(target)) return true;
    for (surface.children) |child| if (containsWidget(child.surface, target)) return true;
    return false;
}

fn readSettingsFixture(_: *anyopaque) !@import("settings_read.zig").Stored {
    var local: @import("preferences.zig").Readinesses = .initFill(.missing);
    local.set(@import("provider_route.zig").nameOf(.codex), .configured);
    return .{ .local = local };
}

test "App root opens settings in both layouts and Escape, or a click on the edge's esc, closes the choice, then the page" {
    const Backend = struct {
        fn save(_: *anyopaque, _: @import("preferences.zig").Edit) !void {}
        fn saveState(_: *anyopaque) AppSettings.SaveState {
            return .idle;
        }
        fn upgrade(_: *anyopaque) !void {}
        fn upgradeFacts(_: *anyopaque) @import("session_upgrade.zig").Upgrade {
            return .{};
        }
        fn caps(_: *anyopaque) Caps {
            return .{};
        }
    };
    const Pane = struct {
        id: u8 = 0,
        fn widget(self: *@This()) vxfw.Widget {
            return .{ .userdata = self, .drawFn = @This().draw };
        }
        fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return .{ .widget = self.widget(), .size = ctx.max.size(), .buffer = &.{}, .children = &.{} };
        }
    };
    var whole: Pane = .{};
    var list: Pane = .{};
    var session: Pane = .{};
    var data: u8 = 0;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]u16{ 140, 46 }) |width| {
        var root: Self = .{ .overview = whole.widget(), .list = list.widget(), .settings_page = .{ .backend = .{
            .context = &data,
            .read = readSettingsFixture,
            .save = Backend.save,
            .save_state = Backend.saveState,
            .upgrade = Backend.upgrade,
            .upgrade_facts = Backend.upgradeFacts,
            .caps = Backend.caps,
        } } };
        const draw_context: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 20 }, .cell_size = .{} };
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        _ = try root.widget().draw(draw_context);
        root.input.area = .list;
        root.input.field = .feed;
        try root.openSettings(&ctx);
        try std.testing.expectEqualDeep(WindowFocus{ .list = true, .feed = true }, root.windowFocus());
        try std.testing.expect(root.input.layer.settingsOpen());
        try std.testing.expect(ctx.cmds.items[0].request_focus.eql(root.settings_page.widget()));
        try std.testing.expectEqual(width >= split_at, root.listVisible());
        const opened = try root.widget().draw(draw_context);
        try std.testing.expectEqual(@as(usize, 1), opened.children.len);
        try std.testing.expect(inert(opened.children[0].surface.widget));
        try std.testing.expect(containsWidget(opened.children[0].surface, root.settings_page.widget()));

        const escape: vxfw.Event = .{ .key_press = .{ .codepoint = vaxis.Key.escape } };
        root.settings_page.select(.keys);
        try root.settings_page.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.enter } });
        try std.testing.expect(root.settings_page.shown.referenceOpen());
        _ = try root.widget().draw(draw_context);
        const leave = root.settings_hold.leave.?;
        ctx.phase = .capturing;
        try root.widget().captureEvent(&ctx, .{ .mouse = .{ .row = @intCast(leave.row), .col = @intCast(leave.col + leave.width - 1), .button = .left, .mods = .{}, .type = .press } });
        try std.testing.expect(!root.settings_page.shown.referenceOpen());
        try std.testing.expect(root.input.layer.settingsOpen());
        try std.testing.expect(root.session == null);
        root.settings_page.select(.model);
        try root.settings_page.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.enter } });
        try std.testing.expect(root.settings_page.hasChoice());
        ctx.phase = .capturing;
        try root.widget().captureEvent(&ctx, escape);
        try std.testing.expect(root.input.layer.settingsOpen());
        try std.testing.expect(!root.settings_page.hasChoice());
        try std.testing.expect(ctx.consume_event);
        ctx.consume_event = false;
        try root.widget().captureEvent(&ctx, escape);
        try std.testing.expect(!root.input.layer.settingsOpen());
        try std.testing.expect(ctx.consume_event);
        try std.testing.expect(ctx.cmds.items[ctx.cmds.items.len - 1].request_focus.eql(whole.widget()));
        const closed = try root.widget().draw(draw_context);
        const closed_layout = closed.children[0].surface;
        try std.testing.expect(closed_layout.widget.eql(whole.widget()));
        try std.testing.expectEqual(width, closed_layout.size.width);
        try std.testing.expect(root.listVisible());
        ctx.consume_event = false;
        try root.widget().captureEvent(&ctx, escape);
        try std.testing.expect(ctx.consume_event and !root.input.layer.settingsOpen());

        try root.openSettings(&ctx);
        try root.openSession(&ctx, .{ .widget = session.widget(), .readiness = .immediate });
        try std.testing.expect(!root.input.layer.settingsOpen());
        try std.testing.expect(root.session.?.eql(session.widget()));
        try root.openSettings(&ctx);
        root.settings_page.select(.keys);
        try root.settings_page.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.enter } });
        try std.testing.expect(root.settings_page.shown.referenceOpen());
        ctx.consume_event = false;
        try root.widget().captureEvent(&ctx, escape);
        try std.testing.expect(ctx.consume_event);
        try std.testing.expect(!root.settings_page.shown.referenceOpen());
        try std.testing.expect(root.input.layer.settingsOpen());
        try std.testing.expect(root.session.?.eql(session.widget()));
        try std.testing.expect(ctx.cmds.items[ctx.cmds.items.len - 1].request_focus.eql(root.settings_page.widget()));
        try root.widget().captureEvent(&ctx, escape);
        const returned = try root.widget().draw(draw_context);
        try std.testing.expect(containsWidget(returned, session.widget()));
        try std.testing.expect(root.session.?.eql(session.widget()));
        try std.testing.expectEqual(width >= split_at, root.listVisible());
        try std.testing.expect(ctx.cmds.items[ctx.cmds.items.len - 1].request_focus.eql(session.widget()));
    }
}

test "App root closes settings with Escape even while an Upgrade could be cancelled, and consumes pasted keys outside the Model filter" {
    const upgrade_status = @import("upgrade_status.zig");
    const Fixture = struct {
        run: ?upgrade_status.Run = null,
        escapes: usize = 0,
        others: usize = 0,
        fn save(_: *anyopaque, _: @import("preferences.zig").Edit) !void {}
        fn saveState(_: *anyopaque) AppSettings.SaveState {
            return .idle;
        }
        fn upgrade(_: *anyopaque) !void {}
        fn upgradeFacts(raw: *anyopaque) @import("session_upgrade.zig").Upgrade {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return .{ .run = self.run };
        }
        fn caps(_: *anyopaque) Caps {
            return .{};
        }
        fn widget(self: *@This()) vxfw.Widget {
            return .{ .userdata = self, .eventHandler = @This().event, .drawFn = @This().draw };
        }
        fn event(raw: *anyopaque, _: *vxfw.EventContext, input: vxfw.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (input != .key_press) return;
            if (input.key_press.matches(vaxis.Key.escape, .{})) self.escapes += 1 else self.others += 1;
        }
        fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return .{ .widget = self.widget(), .size = ctx.max.size(), .buffer = &.{}, .children = &.{} };
        }
    };
    const runs = [_]?upgrade_status.Run{ null, .checking };
    const escape: vxfw.Event = .{ .key_press = .{ .codepoint = vaxis.Key.escape } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for (runs) |run| {
        var fixture: Fixture = .{ .run = run };
        var root: Self = .{ .overview = fixture.widget(), .list = fixture.widget(), .settings_page = .{ .backend = .{
            .context = &fixture,
            .read = readSettingsFixture,
            .save = Fixture.save,
            .save_state = Fixture.saveState,
            .upgrade = Fixture.upgrade,
            .upgrade_facts = Fixture.upgradeFacts,
            .caps = Fixture.caps,
        } } };
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty, .phase = .capturing };
        try root.openSettings(&ctx);
        root.settings_page.select(.keys);
        try root.settings_page.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.enter } });
        try std.testing.expect(root.settings_page.shown.referenceOpen());
        ctx.consume_event = false;
        try root.widget().captureEvent(&ctx, escape);
        try std.testing.expect(ctx.consume_event);
        try std.testing.expect(!root.settings_page.shown.referenceOpen());
        try std.testing.expect(root.input.layer.settingsOpen());
        try std.testing.expectEqual(@as(usize, 0), fixture.escapes);
        ctx.consume_event = false;
        try root.widget().captureEvent(&ctx, escape);
        try std.testing.expect(ctx.consume_event);
        try std.testing.expectEqual(@as(usize, 0), fixture.escapes);
        try std.testing.expect(!root.input.layer.settingsOpen());
        try root.openSettings(&ctx);
        for ([_]vaxis.Key{ .{ .codepoint = vaxis.Key.up }, .{ .codepoint = vaxis.Key.down }, .{ .codepoint = vaxis.Key.enter } }) |key| {
            ctx.consume_event = false;
            try root.widget().captureEvent(&ctx, .{ .key_press = key });
            try std.testing.expect(!ctx.consume_event);
        }
        try std.testing.expectEqual(@as(usize, 0), fixture.others);
        for ([_]vaxis.Key{ .{ .codepoint = 'c', .mods = .{ .ctrl = true } }, .{ .codepoint = 'd', .mods = .{ .ctrl = true } }, .{ .codepoint = 'a' }, .{ .codepoint = vaxis.Key.end } }, 1..) |key, count| {
            ctx.consume_event = false;
            try root.widget().captureEvent(&ctx, .{ .key_press = key });
            try std.testing.expect(ctx.consume_event);
            try std.testing.expectEqual(count, fixture.others);
            try std.testing.expect(root.input.layer.settingsOpen());
        }
    }
    var pasted: Fixture = .{};
    var page: Self = .{ .overview = pasted.widget(), .list = pasted.widget() };
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty, .phase = .capturing };
    try page.openSettings(&events);
    try page.widget().captureEvent(&events, .paste_start);
    for ([_]u21{ vaxis.Key.enter, vaxis.Key.escape, vaxis.Key.down, 'a' }) |codepoint| {
        events.consume_event = false;
        try page.widget().captureEvent(&events, .{ .key_press = .{ .codepoint = codepoint } });
        try std.testing.expect(events.consume_event);
        try std.testing.expect(page.input.layer.settingsOpen());
    }
    try page.widget().captureEvent(&events, .paste_end);
    events.consume_event = false;
    try page.widget().captureEvent(&events, .{ .key_press = .{ .codepoint = vaxis.Key.enter } });
    try std.testing.expect(!events.consume_event);
    try page.openSettings(&events);
    try page.widget().captureEvent(&events, .{ .key_press = .{ .codepoint = 'g', .mods = .{ .ctrl = true } } });
    try std.testing.expect(page.input.layer.settingsOpen());
    try page.widget().captureEvent(&events, escape);
    try std.testing.expect(!page.input.layer.settingsOpen());
    var fixture: Fixture = .{ .run = .checking };
    var root: Self = .{ .overview = fixture.widget(), .list = fixture.widget() };
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty, .phase = .capturing };
    try root.widget().captureEvent(&ctx, escape);
    try std.testing.expect(ctx.consume_event);
    try std.testing.expectEqual(@as(usize, 1), fixture.escapes);
    var session: Fixture = .{};
    root.session = session.widget();
    ctx.consume_event = false;
    try root.widget().captureEvent(&ctx, escape);
    try std.testing.expect(ctx.consume_event);
    try std.testing.expectEqual(@as(usize, 1), fixture.escapes);
    try std.testing.expectEqual(@as(usize, 1), session.escapes);
}

test "upgrade window restores the chat field under list focus and drops unavailable feed focus" {
    const pane: vxfw.Text = .{ .text = "Chat" };
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = std.testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(std.testing.allocator);
    for ([_]bool{ false, true }) |list| {
        for ([_]bool{ false, true }) |draft| {
            var root: Self = .{ .overview = pane.widget(), .list = pane.widget(), .session = pane.widget() };
            const intent: WindowFocus = .{ .list = list, .feed = true };
            try root.resumeFocus(&ctx, intent, draft);
            try std.testing.expectEqualDeep(WindowFocus{ .list = list, .feed = !draft }, root.windowFocus());
        }
    }
}

test "App root keeps settings focus while a hidden Session ticks and retains other commands" {
    const Hidden = struct {
        ticks: usize = 0,
        fn widget(self: *@This()) vxfw.Widget {
            return .{ .userdata = self, .eventHandler = @This().event, .drawFn = @This().draw };
        }
        fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return .{ .widget = self.widget(), .size = ctx.max.size(), .buffer = &.{}, .children = &.{} };
        }
        fn event(raw: *anyopaque, ctx: *vxfw.EventContext, input: vxfw.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (input != .tick) return;
            self.ticks += 1;
            try ctx.requestFocus(self.widget());
            try ctx.addCmd(.{ .copy_to_clipboard = "hidden Session" });
            ctx.redraw = true;
        }
    };
    const whole: vxfw.Text = .{ .text = "Overview" };
    var hidden: Hidden = .{};
    var root: Self = .{ .overview = whole.widget(), .list = whole.widget(), .session = hidden.widget(), .input = .{ .layer = .settings } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    try ctx.requestFocus(root.settings_page.widget());
    try root.widget().handleEvent(&ctx, .tick);
    try std.testing.expectEqual(@as(usize, 1), hidden.ticks);
    try std.testing.expect(root.session.?.eql(hidden.widget()));
    try std.testing.expect(root.input.layer.settingsOpen());
    try std.testing.expect(ctx.redraw);
    try std.testing.expectEqual(@as(usize, 3), ctx.cmds.items.len);
    try std.testing.expect(ctx.cmds.items[0].request_focus.eql(root.settings_page.widget()));
    try std.testing.expectEqualStrings("hidden Session", ctx.cmds.items[1].copy_to_clipboard);
    try std.testing.expect(ctx.cmds.items[2].tick.widget.eql(root.widget()));
    try root.showMain(&ctx);
    try std.testing.expect(!root.input.layer.settingsOpen());
    try std.testing.expect(root.session.?.eql(hidden.widget()));
    try std.testing.expect(ctx.cmds.items[3].request_focus.eql(hidden.widget()));
    ctx.cmds.clearRetainingCapacity();
    try root.widget().handleEvent(&ctx, .tick);
    try std.testing.expect(ctx.cmds.items[0].request_focus.eql(hidden.widget()));
    var replacement: Hidden = .{};
    root.session = replacement.widget();
    ctx.cmds.clearRetainingCapacity();
    try root.widget().handleEvent(&ctx, .tick);
    try std.testing.expectEqual(@as(usize, 2), hidden.ticks);
    try std.testing.expectEqual(@as(usize, 1), replacement.ticks);
}

test "App root relaunch departure stops child ticks and scheduling at the first quit" {
    const Pane = struct {
        ticks: usize = 0,
        quit: bool = false,
        fn widget(self: *@This()) vxfw.Widget {
            return .{ .userdata = self, .eventHandler = onEvent, .drawFn = drawPane };
        }
        fn onEvent(raw: *anyopaque, ctx: *vxfw.EventContext, input: vxfw.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (input == .tick) {
                self.ticks += 1;
                if (self.quit) ctx.quit = true;
            }
        }
        fn drawPane(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return .{ .widget = self.widget(), .size = ctx.max.size(), .buffer = &.{}, .children = &.{} };
        }
    };
    for (std.enums.values(enum { overview, session, sign_in, none })) |quitter| {
        var overview: Pane = .{ .quit = quitter == .overview };
        var session: Pane = .{ .quit = quitter == .session };
        var sign_in: Pane = .{ .quit = quitter == .sign_in };
        var root: Self = .{ .overview = overview.widget(), .list = overview.widget(), .session = session.widget(), .sign_in = sign_in.widget(), .input = .{ .layer = .{ .sign_in = .{ .over = .main } } } };
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = std.testing.allocator, .cmds = .empty };
        defer ctx.cmds.deinit(std.testing.allocator);
        try root.widget().handleEvent(&ctx, .tick);
        try std.testing.expectEqual(@as(usize, 1), overview.ticks);
        try std.testing.expectEqual(@as(usize, if (quitter == .overview) 0 else 1), session.ticks);
        try std.testing.expectEqual(@as(usize, if (quitter == .overview or quitter == .session) 0 else 1), sign_in.ticks);
        try std.testing.expectEqual(quitter != .none, ctx.quit);
        try std.testing.expectEqual(quitter == .none, ctx.cmds.items.len != 0);
    }
}

test "App root routes typed and pasted settings text only to the Model filter without pasted activation" {
    const preferences = @import("preferences.zig");
    const Fixture = struct {
        saves: usize = 0,
        overview_keys: usize = 0,
        edit: ?preferences.Edit = null,
        fn backend(self: *@This()) AppSettings.Backend {
            return .{ .context = self, .read = readSettingsFixture, .save = save, .save_state = saveState, .upgrade = upgrade, .upgrade_facts = upgradeFacts, .caps = caps };
        }
        fn save(raw: *anyopaque, edit: preferences.Edit) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.saves += 1;
            self.edit = edit;
        }
        fn saveState(_: *anyopaque) AppSettings.SaveState {
            return .pending;
        }
        fn upgrade(_: *anyopaque) !void {}
        fn upgradeFacts(_: *anyopaque) @import("session_upgrade.zig").Upgrade {
            return .{};
        }
        fn caps(_: *anyopaque) Caps {
            return .{};
        }
        fn widget(self: *@This()) vxfw.Widget {
            return .{ .userdata = self, .eventHandler = @This().event, .drawFn = @This().draw };
        }
        fn event(raw: *anyopaque, _: *vxfw.EventContext, input: vxfw.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (input == .key_press) self.overview_keys += 1;
        }
        fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return .{ .widget = self.widget(), .size = ctx.max.size(), .buffer = &.{}, .children = &.{} };
        }
    };
    const Choice = enum { model, none };
    const text = "gpt-5.5";
    const app_events = @import("testing/app_events.zig");
    for (std.enums.values(Choice)) |choice| for ([_]bool{ false, true }) |pasted| {
        errdefer std.debug.print("settings text choice={s}, pasted={}\n", .{ @tagName(choice), pasted });
        var fixture: Fixture = .{};
        var root: Self = .{ .overview = fixture.widget(), .list = fixture.widget(), .settings_page = .{ .backend = fixture.backend() } };
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        try root.openSettings(&ctx);
        const page = &root.settings_page;
        page.select(if (choice == .model) .model else .notifications);
        if (choice != .none) try app_events.send(&ctx, "\r", root.widget(), page.widget());
        const row = page.panel.cursor.selected;
        try app_events.send(&ctx, if (pasted) "\x1b[200~" ++ text ++ "\x1b[201~" else text, root.widget(), page.widget());
        try std.testing.expectEqualStrings(if (choice == .model) text else "", page.model_choice.editor.text());
        try std.testing.expectEqual(@as(usize, if (choice == .model or pasted) 0 else text.len), fixture.overview_keys);
        try std.testing.expectEqual(choice != .none, page.hasChoice());
        try std.testing.expectEqual(row, page.panel.cursor.selected);
        try std.testing.expect(!root.input.inPaste() and !page.model_choice.inPaste());
        try std.testing.expectEqual(@as(usize, 0), fixture.saves);
        const overview_keys = fixture.overview_keys;
        const selected = if (page.panel.cursor.choice) |open| open.selected else null;
        try app_events.send(&ctx, "\x1b[200~\r\x1b[201~", root.widget(), page.widget());
        try std.testing.expectEqual(@as(usize, 0), fixture.saves);
        try std.testing.expectEqual(overview_keys, fixture.overview_keys);
        try std.testing.expectEqual(choice != .none, page.hasChoice());
        try std.testing.expectEqual(selected, if (page.panel.cursor.choice) |open| open.selected else null);
        try std.testing.expect(root.input.layer.settingsOpen() and !ctx.quit and !root.input.inPaste());
        try app_events.send(&ctx, "\r", root.widget(), page.widget());
        try std.testing.expectEqual(@as(usize, 1), fixture.saves);
        switch (choice) {
            .model => try std.testing.expectEqualStrings(text, fixture.edit.?.model.set),
            .none => try std.testing.expectEqual(@as(?bool, false), fixture.edit.?.notifications),
        }
    };
}

test "Settings opens as a full-width dialog on a cleared screen, and Sign-in from it takes its place" {
    const background: vxfw.Text = .{ .text = "Retained draft" };
    var page: @import("SignIn.zig") = .{};
    var root: Self = .{ .overview = background.widget(), .list = background.widget(), .sign_in = page.widget() };
    for ([_]vxfw.Size{ .{ .width = 140, .height = 40 }, .{ .width = 46, .height = 30 }, .{ .width = 30, .height = 8 } }) |size| for ([_]bool{ false, true }) |signing| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        root.input.layer = if (signing) .{ .sign_in = .{ .over = .settings } } else .settings;
        const drawn = try root.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = size.width, .height = size.height }, .cell_size = .{} });
        try std.testing.expectEqual(@as(usize, 1), drawn.children.len);
        const layer = drawn.children[0].surface;
        for (layer.buffer) |cell| try std.testing.expect(std.mem.eql(u8, cell.char.grapheme, " ") and cell.style.eql(@import("widget_style.zig").of(.{}, .{})));
        try std.testing.expectEqual(size, layer.size);
        try std.testing.expect(containsWidget(layer, root.settings_page.widget()));
        try std.testing.expectEqual(signing, layer.widget.eql(root.settings_page.widget()));
        if (signing) continue;
        try std.testing.expect(inert(layer.widget));
        try std.testing.expectEqual(@as(usize, if (Dialog.framed(size)) 2 else 1), layer.children.len);
        const content = layer.children[0];
        try std.testing.expectEqual(Dialog.bound(size).width, content.surface.size.width);
        try std.testing.expectEqual(Dialog.origin(size, content.surface.size), content.origin);
        const ground = Dialog.Look.of(.{}).ground;
        for (content.surface.buffer) |cell| try std.testing.expect(cell.style.bg.eql(ground.bg));
    };
}

test "App root hides every hover on a key press before any widget handles the key, as Settings and Chat info shortcuts do" {
    const Hover = @import("widgets/Hover.zig");
    const background: vxfw.Text = .{ .text = "Retained draft" };
    var root: Self = .{ .overview = background.widget(), .list = background.widget(), .input = .{ .layer = .settings } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    const rect: Hover.Rect = .{ .row = 2, .width = 4 };
    const motion: vxfw.Event = .{ .mouse = .{ .col = 1, .row = 2, .button = .none, .mods = .{}, .type = .motion } };
    var hover: Hover = .{ .targets = &.{rect} };
    try hover.handleEvent(&ctx, motion);
    try std.testing.expect(hover.contains(rect));
    ctx.redraw = false;
    try root.widget().captureEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.tab } });
    try std.testing.expect(!hover.contains(rect));
    try std.testing.expect(ctx.redraw);
}

test "SUI-142 Root routes captured selection through divider and footer with one active handler" {
    const Probe = struct {
        count: usize = 0,
        last: vaxis.Mouse = undefined,
        releases: usize = 0,

        fn capturePointer(raw: *anyopaque, ctx: *vxfw.EventContext, event_: vxfw.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const mouse = if (event_ == .mouse) event_.mouse else return error.UnexpectedEvent;
            self.count += 1;
            self.last = mouse;
            ctx.consumeEvent();
        }

        fn free(raw: *anyopaque, _: *vxfw.EventContext, _: bool) bool {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.releases += 1;
            return false;
        }

        fn widget(self: *@This()) vxfw.Widget {
            return .{ .userdata = self, .captureHandler = capturePointer, .drawFn = drawProbe };
        }

        fn drawProbe(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return vxfw.Surface.init(ctx.cell_arena, self.widget(), ctx.max.size());
        }
    };
    const Pointer = @import("testing/app_events.zig");
    const empty: vxfw.Text = .{ .text = "" };
    var session: Probe = .{};
    var root: Self = .{
        .overview = empty.widget(),
        .list = empty.widget(),
        .session = session.widget(),
        .pointer_free = .{ .context = &session, .free = Probe.free },
    };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    const frame = try root.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 140, .height = 25 }, .cell_size = .{} });
    for ([_]vaxis.Mouse{
        .{ .col = 40, .row = 8, .button = .left, .type = .release, .mods = .{} },
        .{ .col = 55, .row = 24, .button = .left, .type = .drag, .mods = .{} },
        .{ .col = 55, .row = 24, .button = .left, .type = .release, .mods = .{} },
    }) |mouse| {
        try Pointer.mouse(&ctx, frame, mouse);
        try std.testing.expect(ctx.consume_event);
        try std.testing.expectEqual(if (mouse.col == 40) @as(i16, -1) else 14, session.last.col);
        try std.testing.expectEqual(mouse.row, session.last.row);
    }
    try std.testing.expectEqual(@as(usize, 3), session.count);
    try std.testing.expectEqual(@as(i16, 14), session.last.col);
    try std.testing.expectEqual(@as(i16, 24), session.last.row);
    try std.testing.expectEqual(@as(usize, 2), session.releases);
}

test "Sign-in captures every mouse action above settings without background activation" {
    const Find = struct {
        fn label(surface: vxfw.Surface, text: []const u8) ?vxfw.RelativePoint {
            for (0..surface.size.height) |row| for (0..surface.size.width) |col| {
                if (surface.buffer.len == 0 or col + text.len > surface.size.width) continue;
                for (text, 0..) |byte, offset| {
                    const cell = surface.buffer[row * surface.size.width + col + offset];
                    if (cell.char.grapheme.len != 1 or cell.char.grapheme[0] != byte) break;
                } else return .{ .row = @intCast(row), .col = @intCast(col) };
            };
            for (surface.children) |child| if (label(child.surface, text)) |point| return .{ .row = point.row + child.origin.row, .col = point.col + child.origin.col };
            return null;
        }
    };
    const background: vxfw.Text = .{ .text = "Covered Settings" };
    var page: @import("SignIn.zig") = .{};
    defer page.deinit();
    var root: Self = .{ .overview = background.widget(), .list = background.widget(), .sign_in = page.widget(), .input = .{ .layer = .{ .sign_in = .{ .over = .settings } } } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    const surface = try root.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 100, .height = 30 }, .cell_size = .{} });
    const api = Find.label(surface.children[0].surface, "API key") orelse return error.TestUnexpectedResult;
    try std.testing.expect(api.row > 0 and api.col > 0);
    for (std.enums.values(vaxis.Mouse.Type)) |kind| for (std.enums.values(vaxis.Mouse.Button)) |button| {
        const before = std.meta.activeTag(page.state.page);
        ctx.consume_event = false;
        try root.widget().captureEvent(&ctx, .{ .mouse = .{ .row = 0, .col = 0, .button = button, .type = kind, .mods = .{} } });
        try std.testing.expect(ctx.consume_event);
        try std.testing.expect(root.input.layer.signInOpen());
        try std.testing.expect(root.input.layer.settingsOpen());
        try std.testing.expectEqual(before, std.meta.activeTag(page.state.page));
    };
    ctx.consume_event = false;
    try root.widget().captureEvent(&ctx, .{ .mouse = .{ .row = @intCast(api.row), .col = @intCast(api.col), .button = .left, .type = .press, .mods = .{} } });
    try std.testing.expect(ctx.consume_event and page.state.page == .api);
    try std.testing.expect(root.input.layer.signInOpen() and root.input.layer.settingsOpen());
}

test "SUI-240 Root closes presentations and ticks settings, open or hidden, through its own owners" {
    const Backend = struct {
        fn save(_: *anyopaque, _: @import("preferences.zig").Edit) !void {}
        fn saveState(_: *anyopaque) AppSettings.SaveState {
            return .saved;
        }
        fn upgrade(_: *anyopaque) !void {}
        fn upgradeFacts(_: *anyopaque) @import("session_upgrade.zig").Upgrade {
            return .{};
        }
        fn caps(_: *anyopaque) Caps {
            return .{};
        }
    };
    const Owner = struct {
        closes: usize = 0,
        fn close(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.closes += 1;
        }
    };
    const empty: vxfw.Text = .{ .text = "" };
    var data: u8 = 0;
    var owner: Owner = .{};
    var root: Self = .{ .overview = empty.widget(), .list = empty.widget(), .settings_page = .{ .backend = .{
        .context = &data,
        .read = readSettingsFixture,
        .save = Backend.save,
        .save_state = Backend.saveState,
        .upgrade = Backend.upgrade,
        .upgrade_facts = Backend.upgradeFacts,
        .caps = Backend.caps,
    } } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };

    for ([_]bool{ false, true }) |open| {
        if (open) try root.openSettings(&ctx);
        root.settings_page.requests.saving = .notifications;
        ctx.redraw = false;
        try root.widget().handleEvent(&ctx, .tick);
        try std.testing.expectEqual(@as(?@import("app_settings.zig").Row, null), root.settings_page.requests.saving);
        try std.testing.expect(ctx.redraw);
    }

    root.settings_page.requests.saving = null;
    root.settings_page.select(.permissions);
    try root.settings_page.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.enter } });
    try std.testing.expect(root.settings_page.hasChoice());
    root.main_presentation = .{ .context = &owner, .close = Owner.close };
    root.closePresentations();
    try std.testing.expectEqual(@as(usize, 1), owner.closes);
    try std.testing.expect(!root.settings_page.hasChoice());
    try std.testing.expect(root.settings_page.shown.referenceOpen() == false);
}

test "Root navigation closes the composed main presentation before focusing another pane" {
    const Owner = struct {
        root: *Self = undefined,
        closes: usize = 0,
        settings_when_closed: bool = false,
        session_when_closed: bool = false,
        fn close(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.closes += 1;
            self.settings_when_closed = self.root.input.layer.settingsOpen();
            self.session_when_closed = self.root.session != null;
        }
    };
    const empty: vxfw.Text = .{ .text = "" };
    var owner: Owner = .{};
    var root: Self = .{ .overview = empty.widget(), .list = empty.widget(), .main_presentation = .{ .context = &owner, .close = Owner.close } };
    owner.root = &root;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    try root.openSettings(&ctx);
    try std.testing.expectEqual(@as(usize, 1), owner.closes);
    try std.testing.expect(!owner.settings_when_closed);
    try root.showMain(&ctx);
    try std.testing.expectEqual(@as(usize, 2), owner.closes);
    try std.testing.expect(!owner.settings_when_closed);
    try root.openSession(&ctx, .{ .widget = empty.widget(), .readiness = .immediate });
    try std.testing.expectEqual(@as(usize, 3), owner.closes);
    try root.closeSession(&ctx);
    try std.testing.expectEqual(@as(usize, 4), owner.closes);
    try std.testing.expect(owner.session_when_closed);
    try std.testing.expect(root.session == null);
    try root.openSession(&ctx, .{ .widget = empty.widget(), .readiness = .immediate });
    try root.openSettings(&ctx);
    var effort_props = root.settings_page.panel.props;
    effort_props.fields = &.{.{ .label = "Effort", .value = "high" }};
    root.settings_page.panel.present(effort_props);
    root.settings_page.panel.cursor.selected = 0;
    root.settings_page.panel.openChoice(&.{ "low", "high" }, 1);
    try root.closeSession(&ctx);
    try std.testing.expect(root.input.layer.settingsOpen());
    try std.testing.expect(root.settings_page.panel.cursor.choice != null);
    try std.testing.expectEqual(@as(usize, 7), owner.closes);
}

test "Root resumes the open chat from the list by key or click without closing its presentation" {
    const Owner = struct {
        closes: usize = 0,
        fn close(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.closes += 1;
        }
    };
    const pane: vxfw.Text = .{ .text = "" };
    var owner: Owner = .{};
    var root: Self = .{ .overview = pane.widget(), .list = pane.widget(), .session = pane.widget(), .size = .{ .width = 140, .height = 40 }, .main_presentation = .{ .context = &owner, .close = Owner.close } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    for ([_]bool{ false, true }) |click| {
        try std.testing.expect(try root.focusList(&ctx));
        if (click) {
            try root.widget().captureEvent(&ctx, .{ .mouse = .{ .col = 100, .row = 10, .button = .left, .type = .press, .mods = .{} } });
        } else try root.focusChat(&ctx);
        try std.testing.expect(!root.input.listFocused());
        try std.testing.expect(ctx.cmds.items[ctx.cmds.items.len - 1].request_focus.eql(root.session.?));
    }
    try std.testing.expectEqual(@as(usize, 0), owner.closes);
}

test "Root delivers sidebar typing once to the visible chat draft unless search owns it" {
    const Receiver = struct {
        text: std.ArrayList(u8) = .empty,
        fn take(raw: *anyopaque, ctx: *vxfw.EventContext, input: vxfw.Event, _: app_input.Effects.Delivery) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try self.text.appendSlice(ctx.alloc, input.key_press.text.?);
        }
    };
    const list: vxfw.Text = .{ .text = "List" };
    const chat: vxfw.Text = .{ .text = "Chat" };
    for ([_]u16{ split_at - 1, split_at }) |width| for ([_]bool{ false, true }) |open| for ([_]bool{ false, true }) |searching| for ([_][]const u8{ "abc z", " z", "界!", "/" }) |text| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        var search: @import("overview_search.zig").Search = .{};
        defer search.deinit(std.testing.allocator);
        if (searching) _ = search.step(.{ .open = open });
        var overview: Receiver = .{};
        var session: Receiver = .{};
        var root: Self = .{
            .overview = list.widget(),
            .list = list.widget(),
            .session = if (open) chat.widget() else null,
            .size = .{ .width = width, .height = 40 },
            .input = .{ .area = .list, .field = .feed },
            .search = &search,
            .overview_keys = .{ .context = &overview, .take = Receiver.take },
            .session_keys = .{ .context = &session, .take = Receiver.take },
        };
        try @import("testing/app_events.zig").send(&ctx, text, root.widget(), root.widget());
        const typing = width >= split_at and open and !searching;
        try std.testing.expectEqualStrings(if (typing) text else "", session.text.items);
        try std.testing.expectEqualStrings(if (typing) "" else text, overview.text.items);
        try std.testing.expectEqual(typing, root.input.draftFocused());
        try std.testing.expectEqual(!typing, root.input.listFocused());
        if (typing) try std.testing.expect(ctx.cmds.items[ctx.cmds.items.len - 1].request_focus.eql(chat.widget()));
    };
}

test "App root hands list activation unchanged to its one core" {
    const Selection = struct {
        calls: usize = 0,
        fn take(raw: *anyopaque, _: *vxfw.EventContext, input: vxfw.Event, delivery: app_input.Effects.Delivery) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try std.testing.expect(input.key_press.matches(vaxis.Key.enter, .{}) or input.key_press.matches(vaxis.Key.right, .{}));
            try std.testing.expect(delivery.under == .main and !delivery.pasted);
            self.calls += 1;
        }
    };
    const overview: vxfw.Text = .{ .text = "List" };
    const session: vxfw.Text = .{ .text = "Chat" };
    var selection: Selection = .{};
    var root: Self = .{
        .overview = overview.widget(),
        .list = overview.widget(),
        .session = session.widget(),
        .size = .{ .width = 140, .height = 40 },
        .overview_keys = .{ .context = &selection, .take = Selection.take },
    };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    for ([_]u21{ vaxis.Key.right, vaxis.Key.enter }) |key| {
        try std.testing.expect(try root.focusList(&ctx));
        const target = ctx.cmds.items[ctx.cmds.items.len - 1].request_focus;
        try std.testing.expect(target.eventHandler != null);
        try std.testing.expect(target.eql(root.widget()));
        try root.widget().captureEvent(&ctx, .{ .key_press = .{ .codepoint = key } });
        try std.testing.expect(root.input.listFocused());
        try root.showMain(&ctx);
        try std.testing.expect(!root.input.listFocused());
    }
    try std.testing.expectEqual(@as(usize, 2), selection.calls);
    _ = try root.focusList(&ctx);
    for ([_]vaxis.Mouse{
        .{ .col = 50, .row = 10, .button = .left, .type = .motion, .mods = .{} },
        .{ .col = 50, .row = 10, .button = .left, .type = .press, .mods = .{ .alt = true } },
    }) |mouse| {
        ctx.consume_event = false;
        try root.widget().captureEvent(&ctx, .{ .mouse = mouse });
        try std.testing.expect(root.input.listFocused());
    }
}

test "Root focus projection excludes nested clipped controls and clips negative origins" {
    const Fixture = struct {
        identity: u8 = 0,
        fn widget(self: *@This()) vxfw.Widget {
            return .{ .userdata = self, .drawFn = @This().draw };
        }
        fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return .{ .widget = self.widget(), .size = ctx.max.size(), .buffer = &.{}, .children = &.{} };
        }
    };
    const Owner = struct {
        controls: [3]vxfw.Widget,
        fn changed(_: *anyopaque) void {}
        fn candidates(raw: *anyopaque, out: *[std.enums.values(app_input.Target).len]Candidate) Projection {
            const self: *@This() = @ptrCast(@alignCast(raw));
            out[0] = .{ .target = .input, .widget = self.controls[0] };
            out[1] = .{ .target = .model, .widget = self.controls[1] };
            out[2] = .{ .target = .effort, .widget = self.controls[2], .pointer_cover = self.controls[0] };
            return .{ .len = 3 };
        }
    };
    var fixtures: [5]Fixture = @splat(.{});
    var owner: Owner = .{ .controls = .{ fixtures[2].widget(), fixtures[3].widget(), fixtures[4].widget() } };
    var root: Self = .{
        .overview = fixtures[0].widget(),
        .list = fixtures[0].widget(),
        .session = fixtures[1].widget(),
        .size = .{ .width = 46, .height = 10 },
        .session_focus = .{ .context = &owner, .changed = Owner.changed, .candidates = Owner.candidates },
    };
    const leaf_size: vxfw.Size = .{ .width = 4, .height = 2 };
    var controls = [_]vxfw.SubSurface{
        .{ .origin = .{ .row = 1, .col = 4 }, .surface = .{ .widget = fixtures[2].widget(), .size = leaf_size, .buffer = &.{}, .children = &.{} } },
        .{ .origin = .{ .row = -3, .col = 1 }, .surface = .{ .widget = fixtures[3].widget(), .size = leaf_size, .buffer = &.{}, .children = &.{} } },
        .{ .origin = .{ .row = 1, .col = 1 }, .surface = .{ .widget = fixtures[4].widget(), .size = leaf_size, .buffer = &.{}, .children = &.{} } },
    };
    var parents = [_]vxfw.SubSurface{.{ .origin = .{ .row = -1, .col = -1 }, .surface = .{
        .widget = fixtures[1].widget(),
        .size = leaf_size,
        .buffer = &.{},
        .children = &controls,
    } }};
    const surface: vxfw.Surface = .{ .widget = root.widget(), .size = root.size, .buffer = &.{}, .children = &parents };
    root.projectFocus(surface, .{ .split = false, .pane = .session });
    try std.testing.expectEqualSlices(app_input.Target, &.{.effort}, root.focus_frame.slice());
    try std.testing.expectEqual(focus_place.Rect{ .row = 0, .col = 0, .width = 3, .height = 1 }, root.pointer_regions[0].?.bounds);
    try std.testing.expect(root.pointer_regions[0].?.contains(0, 2));
    controls[0].origin.col = 3;
    root.list = fixtures[1].widget();
    root.settings_control = fixtures[4].widget();
    root.projectFocus(surface, .{ .split = true, .pane = .session });
    try std.testing.expectEqualSlices(app_input.Target, &.{ .list, .settings_row, .effort, .input }, root.focus_frame.slice());
    try std.testing.expect(root.pointer_regions[2].?.contains(0, 1));
    try std.testing.expect(!root.pointer_regions[2].?.contains(0, 2));
    try std.testing.expect(root.pointer_regions[3].?.contains(0, 2));
    controls[0].origin.col = 4;
    root.list = fixtures[2].widget();
    root.settings_control = fixtures[3].widget();
    root.session_focus = null;
    root.projectFocus(surface, .{ .split = true, .pane = .session });
    try std.testing.expectEqual(@as(usize, 0), root.focus_frame.len);
}

test "Root routes Keys scrolling to Settings over a retained multiline draft" {
    const app_events = @import("testing/app_events.zig");
    const draft = "one\ntwo\nthree\nfour\nfive\nsix";
    for ([_]u16{ 46, 140 }) |width| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const background: vxfw.Text = .{ .text = "Overview" };
        var root: Self = .{ .overview = background.widget(), .list = background.widget() };
        var storage: [128]u8 = undefined;
        var editor: @import("DraftEditor.zig") = .initText(&storage, draft, 7);
        var input: @import("InputArea.zig") = .{ .composer = .{ .editor = &editor, .caret = false } };
        root.overview = input.widget();
        const draw_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 12 }, .cell_size = .{} };
        var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        _ = try root.widget().draw(draw_ctx);
        try root.openSettings(&events);
        try std.testing.expect(events.cmds.items[events.cmds.items.len - 1].request_focus.eql(root.settings_page.widget()));
        root.settings_page.select(.keys);
        try app_events.send(&events, "\r", root.widget(), root.settings_page.widget());
        try std.testing.expect(root.settings_page.shown.referenceOpen());
        _ = try root.widget().draw(draw_ctx);
        const page = &root.settings_page;
        const bottom = page.reference_list.total_rows -| page.reference_list.viewport_height;
        try std.testing.expect(bottom > 0);
        try app_events.send(&events, "\x1b[B", root.widget(), page.widget());
        try std.testing.expectEqual(@as(usize, 1), page.reference_list.row_offset);
        try app_events.send(&events, "\x1b[A", root.widget(), page.widget());
        try std.testing.expectEqual(@as(usize, 0), page.reference_list.row_offset);
        try app_events.send(&events, "\x1b[6~", root.widget(), page.widget());
        try std.testing.expectEqual(@min(page.reference_list.viewport_height, bottom), page.reference_list.row_offset);
        try app_events.send(&events, "\x1b[5~", root.widget(), page.widget());
        try std.testing.expectEqual(@as(usize, 0), page.reference_list.row_offset);
        try std.testing.expectEqualStrings(draft, editor.text());
        try std.testing.expectEqual(@as(usize, 7), editor.cursor());
        try std.testing.expect(root.input.layer.settingsOpen());
    }
}

test "Root leaves a ground gap, not a rule, between the sidebar card and the chat" {
    const Backend = struct {
        fn save(_: *anyopaque, _: @import("preferences.zig").Edit) !void {}
        fn saveState(_: *anyopaque) AppSettings.SaveState {
            return .pending;
        }
        fn upgrade(_: *anyopaque) !void {}
        fn upgradeFacts(_: *anyopaque) @import("session_upgrade.zig").Upgrade {
            return .{};
        }
        fn caps(_: *anyopaque) Caps {
            return .{ .unicode = false };
        }
    };
    var context: u8 = 0;
    const pane: vxfw.Text = .{ .text = "" };
    var root: Self = .{
        .overview = pane.widget(),
        .list = pane.widget(),
        .session = pane.widget(),
        .settings_page = .{ .backend = .{ .context = &context, .read = readSettingsFixture, .save = Backend.save, .save_state = Backend.saveState, .upgrade = Backend.upgrade, .upgrade_facts = Backend.upgradeFacts, .caps = Backend.caps } },
    };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    root.input.area = .main;
    var draw_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 140, .height = 26 }, .cell_size = .{} };
    const frame = try root.widget().draw(draw_ctx);
    const divider = frame.children[0].surface.children[1];
    const gap = divider.surface.buffer[0];
    try std.testing.expectEqual(list_width, divider.origin.col);
    try std.testing.expectEqualStrings(" ", gap.char.grapheme);
    try std.testing.expectEqual(@import("widget_style.zig").of(.{ .unicode = false }, .{}).bg, gap.style.bg);
    try std.testing.expectEqual(.@"ew-resize", divider.surface.mouse_grab);

    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty, .redraw = false };
    root.input.area = .list;
    var press: vaxis.Mouse = .{ .row = 10, .col = list_width, .button = .left, .type = .press, .mods = .{} };
    const mouse = @import("testing/app_events.zig").mouse;
    for ([_]i16{ list_width - 1, list_width }) |col| {
        press.col = col;
        try std.testing.expectEqual(.divider, root.sidebar.geometry().regionAt(press));
        root.input.paste = .forwarding;
        try mouse(&ctx, frame, press);
        try std.testing.expect(ctx.consume_event);
        root.input.paste = .idle;
        try mouse(&ctx, frame, press);
        try std.testing.expect(!ctx.consume_event);
        try std.testing.expect(root.input.listFocused());
    }
    press.col = list_width - 2;
    try std.testing.expectEqual(.lhs, root.sidebar.geometry().regionAt(press));
    ctx.mouse_grabbed = true;
    try divider.surface.widget.handleEvent(&ctx, .{ .mouse = .{ .row = 10, .col = 30, .button = .left, .type = .drag, .mods = .{} } });
    ctx.mouse_grabbed = false;
    try std.testing.expect(ctx.redraw);
    for ([_]struct { columns: u16, divider_col: ?i17 }{
        .{ .columns = 140, .divider_col = 70 },
        .{ .columns = 100, .divider_col = 51 },
        .{ .columns = 99, .divider_col = null },
        .{ .columns = 140, .divider_col = 70 },
    }) |step| {
        draw_ctx.max.width = step.columns;
        const drawn = try root.widget().draw(draw_ctx);
        if (step.divider_col) |col| {
            const split_frame = drawn.children[0].surface;
            try std.testing.expectEqual(col, split_frame.children[1].origin.col);
            try std.testing.expectEqual(col + 1, split_frame.children[2].origin.col);
        } else {
            try std.testing.expect(drawn.children[0].surface.widget.eql(pane.widget()));
        }
    }
    root.input.paste = .forwarding;
    const pasting = try root.widget().draw(draw_ctx);
    try std.testing.expectEqual(null, pasting.children[0].surface.children[1].surface.mouse_grab);
}

test "navigation capture releases partial snapshots and retains only inert glyphs" {
    const Probe = struct {
        fn exercise(gpa: std.mem.Allocator) !void {
            var root: Self = .{ .overview = undefined, .list = undefined, .committed = .chat, .size = .{ .width = 80, .height = 24 } };
            var vx: vaxis.Vaxis = undefined;
            vx.screen_last = try .init(std.testing.allocator, 80, 24);
            defer vx.screen_last.deinit(std.testing.allocator);
            vx.screen_last.writeCell(0, 0, .{ .char = .{ .grapheme = "東", .width = 2 }, .style = .{ .bold = true } });
            root.beginSwitch(gpa, &vx, "aaaaaa".*) catch |err| {
                try std.testing.expect(root.switching == null);
                return err;
            };
            defer root.endSwitch();
            vx.screen_last.writeCell(0, 0, .{ .char = .{ .grapheme = "B" } });
            try root.beginSwitch(gpa, &vx, "bbbbbb".*);
            const pending = root.switching.?;
            try std.testing.expectEqualStrings("aaaaaa", &pending.handoff.view().destination_on_cancel.chat);
            try std.testing.expectEqualStrings("東", pending.cells[0].char.grapheme);
            try std.testing.expect(pending.cells[0].style.bold);
            root.endSwitch();
            try std.testing.expect(root.switching == null);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Probe.exercise, .{});
}

test "TUI profile switch ends once at publication or cancellation and remembers rejected input across retargets" {
    const Case = struct { publish: bool, reject: bool, phase: timing.Phase };
    for ([_]Case{
        .{ .publish = true, .reject = false, .phase = .switch_published },
        .{ .publish = true, .reject = true, .phase = .switch_published_input_rejected },
        .{ .publish = false, .reject = false, .phase = .switch_cancelled },
        .{ .publish = false, .reject = true, .phase = .switch_cancelled_input_rejected },
    }) |case| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        const ctx: vxfw.DrawContext = .{ .arena = alloc, .cell_arena = alloc, .min = .{}, .max = .{ .width = 75, .height = 26 }, .cell_size = .{} };
        var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = alloc, .cmds = .empty };
        const list: vxfw.Text = .{ .text = "List" };
        const chat: vxfw.Text = .{ .text = "Chat" };
        var root: Self = .{ .overview = list.widget(), .list = list.widget(), .session = chat.widget(), .committed = .list };
        var vx: vaxis.Vaxis = undefined;
        var visits: chat_open.Visits = .{};
        timing.testStart();
        defer timing.testStop();
        frames.reset();
        defer frames.reset();
        try root.beginSwitch(alloc, &vx, null);
        defer root.endSwitch();
        root.visit(.{ .select = visits.accept("aaaaaa".*) });
        if (case.reject) {
            try root.widget().captureEvent(&events, .{ .key_press = .{ .codepoint = 'x' } });
            try std.testing.expect(try root.switchNotice(alloc) != null);
        }
        const retarget = timing.begin();
        const target = visits.accept("bbbbbb".*);
        root.visit(.{ .select = target });
        try std.testing.expect(try root.switchNotice(alloc) == null);
        _ = try root.widget().draw(ctx);
        root.visit(.{ .bound = visits.bind(target, "bbbbbb").? });
        try std.testing.expectEqual(0, timing.testCount(case.phase));
        const ready = timing.begin();
        if (case.publish) {
            _ = try root.widget().draw(ctx);
            try std.testing.expect(root.switching == null and root.committed == .chat);
        } else root.endSwitch();
        root.endSwitch();
        const record = timing.testRecord(case.phase) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(0, record.attempt);
        try std.testing.expect(record.startNs() <= retarget);
        try std.testing.expect(record.startNs() + record.duration_ns >= ready);
        try std.testing.expectEqual(1, timing.testCount(.switch_published) + timing.testCount(.switch_published_input_rejected) + timing.testCount(.switch_cancelled) + timing.testCount(.switch_cancelled_input_rejected));
    }
}

test "navigation waits for a matching successful draw and temporarily routes only permission decisions" {
    const Pane = struct {
        result: chat_open.Landing = .ready,
        fail: bool = false,
        presses: usize = 0,
        required: ?@import("overview_search.zig").Activity = null,
        substitute: ?vxfw.Widget = null,

        fn changed(_: *anyopaque) void {}
        fn candidates(_: *anyopaque, _: *[std.enums.values(app_input.Target).len]Candidate) Projection {
            return .{ .len = 0 };
        }
        fn selector(raw: *anyopaque) ?PermissionSelector {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return .{ .widget = self.widget(), .origin = .{ .row = 5, .col = 0 } };
        }

        fn widget(self: *@This()) vxfw.Widget {
            return .{ .userdata = self, .drawFn = drawPane, .eventHandler = press };
        }
        fn report(raw: *anyopaque, activity: ?@import("overview_search.zig").Activity) chat_open.Landing {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.required = activity;
            return self.result;
        }
        fn drawPane(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.fail) return error.OutOfMemory;
            return vxfw.Surface.init(ctx.cell_arena, self.substitute orelse self.widget(), ctx.max.size());
        }
        fn press(raw: *anyopaque, _: *vxfw.EventContext, input: vxfw.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (input == .key_press) self.presses += 1;
        }
    };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const ctx: vxfw.DrawContext = .{ .arena = alloc, .cell_arena = alloc, .min = .{}, .max = .{ .width = 75, .height = 26 }, .cell_size = .{} };
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = alloc, .cmds = .empty };
    var list: Pane = .{};
    var chat: Pane = .{};
    var root: Self = .{
        .overview = list.widget(),
        .list = list.widget(),
        .session = chat.widget(),
        .session_readiness = .immediate,
        .session_focus = .{ .context = &chat, .changed = Pane.changed, .candidates = Pane.candidates, .permission_selector = Pane.selector },
        .committed = .list,
        .switching = .{ .handoff = chat_open.Handoff.start(.list, false, null, 0).?, .arena = .init(std.testing.allocator) },
    };
    defer root.endSwitch();
    var visits: chat_open.Visits = .{};
    visits.request(.{ .match = .{ .session = "aaaaaa".*, .position = 30, .ordinal = 2 } });
    const target = visits.accept("aaaaaa".*);
    root.visit(.{ .select = target });
    const stale = try root.widget().draw(ctx);
    try std.testing.expect(stale.children[0].surface.widget.eql(list.widget()));
    root.visit(.{ .bound = visits.bind(target, "aaaaaa").? });
    _ = try root.widget().draw(ctx);
    try std.testing.expect(root.holdingList() and root.landing() == .unavailable);
    root.session_readiness = .{ .staged = Pane.report };
    chat.result = .permission;
    const enter: vxfw.Event = .{ .key_press = .{ .codepoint = vaxis.Key.enter } };
    try root.widget().captureEvent(&events, enter);
    const card = try root.widget().draw(ctx);
    try std.testing.expect(card.children[0].surface.widget.eql(chat.widget()));
    try std.testing.expectEqualDeep(target.activity(), chat.required);
    for ([_]i16{ 4, 5, 6 }) |row| {
        events.consume_event = false;
        try root.widget().captureEvent(&events, .{ .mouse = .{ .row = row, .col = 5, .button = .left, .type = .press, .mods = .{} } });
        try std.testing.expectEqual(row != 5, events.consume_event);
    }
    try root.widget().captureEvent(&events, .{ .key_press = .{ .codepoint = 'x', .text = "x" } });
    try root.widget().captureEvent(&events, enter);
    chat.result = .waiting;
    events.consume_event = false;
    try root.widget().captureEvent(&events, .{ .mouse = .{ .row = 5, .col = 5, .button = .left, .type = .release, .mods = .{} } });
    try std.testing.expect(events.consume_event);
    try root.widget().captureEvent(&events, enter);
    try std.testing.expectEqual(@as(usize, 1), chat.presses);
    chat.result = .unavailable;
    _ = try root.widget().draw(ctx);
    try std.testing.expect(std.mem.indexOf(u8, (try root.switchNotice(alloc)).?, "aaaaaa unavailable. ctrl+r retry") != null);
    try root.widget().captureEvent(&events, .{ .key_press = .{ .codepoint = 'r', .mods = .{ .ctrl = true } } });
    try std.testing.expectEqual(@as(usize, 1), list.presses);
    chat.result = .ready;
    chat.fail = true;
    try std.testing.expectError(error.OutOfMemory, root.widget().draw(ctx));
    try std.testing.expect(root.holdingList() and root.committed == .list);
    chat.fail = false;
    chat.substitute = list.widget();
    _ = try root.widget().draw(ctx);
    try std.testing.expect(root.switching != null and root.committed == .list);
    chat.substitute = null;
    chat.result = .waiting;
    var wide = ctx;
    wide.max.width = 140;
    _ = try root.widget().draw(wide);
    try std.testing.expect(try root.focusList(&events));
    chat.result = .ready;
    const compact = try root.widget().draw(ctx);
    try std.testing.expect(compact.children[0].surface.widget.eql(chat.widget()));
    try std.testing.expect(root.switching == null and root.committed == .chat and root.input.draftFocused());

    var vx: vaxis.Vaxis = undefined;
    vx.screen_last = try .init(std.testing.allocator, 75, 26);
    defer vx.screen_last.deinit(std.testing.allocator);
    try root.beginSwitch(alloc, &vx, "aaaaaa".*);
    root.visit(.{ .select = target });
    root.visit(.{ .bound = visits.bind(target, "aaaaaa").? });
    chat.result = .permission;
    _ = try root.widget().draw(ctx);
    root.endSwitch();
    chat.result = .ready;
    try root.beginSwitch(alloc, &vx, "aaaaaa".*);
    try std.testing.expectEqual(@as(usize, 0), root.switching.?.cells.len);
    root.endSwitch();
    _ = try root.widget().draw(ctx);
    try std.testing.expect(root.committed == .chat);

    var search: @import("overview_search.zig").Search = .{};
    defer search.deinit(std.testing.allocator);
    _ = search.step(.{ .open = true });
    root.search = &search;
    root.switching = .{ .handoff = chat_open.Handoff.start(.chat, false, "aaaaaa".*, 0).?, .arena = .init(std.testing.allocator) };
    const restored = visits.accept("aaaaaa".*);
    root.visit(.{ .select = restored });
    root.visit(.{ .restoring = true });
    _ = try root.widget().draw(ctx);
    try root.widget().captureEvent(&events, .{ .key_press = .{ .codepoint = 'q', .text = "q" } });
    try std.testing.expectEqual(@as(usize, 2), list.presses);
    try std.testing.expectEqual(@as(usize, 1), chat.presses);
    root.visit(.{ .bound = visits.bind(restored, "aaaaaa").? });
    const returned = try root.widget().draw(ctx);
    try std.testing.expect(returned.children[0].surface.widget.eql(list.widget()));
    try std.testing.expect(root.switching == null and root.committed == .list and root.input.listFocused());
}

test "covered panes skip painting and resume at the resized width" {
    const Pane = struct {
        draws: usize = 0,
        fn widget(self: *@This()) vxfw.Widget {
            return .{ .userdata = self, .drawFn = drawPane };
        }
        fn drawPane(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.draws += 1;
            return vxfw.Surface.init(ctx.cell_arena, self.widget(), ctx.max.size());
        }
    };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var page: @import("SignIn.zig") = .{};
    defer page.deinit();
    var pane: Pane = .{};
    var root: Self = .{ .overview = pane.widget(), .list = pane.widget(), .session = pane.widget(), .sign_in = page.widget() };
    var ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 140, .height = 30 }, .cell_size = .{} };
    for ([_]app_input.Layer{ .settings, .{ .sign_in = .{ .over = .settings } }, .{ .sign_in = .{ .over = .main } } }) |layer| {
        root.input.layer = layer;
        for ([_]u16{ 140, 60 }) |width| {
            ctx.max.width = width;
            const frame = try root.widget().draw(ctx);
            try std.testing.expectEqual(width, frame.size.width);
            try std.testing.expect(frame.children.len != 0);
        }
    }
    const covered = pane.draws;
    root.input.layer = .main;
    const visible = try root.widget().draw(ctx);
    try std.testing.expectEqual(@as(u16, 60), visible.children[0].surface.size.width);
    try std.testing.expect(pane.draws > covered);
    try std.testing.expectEqual(@as(usize, 0), covered);
}
