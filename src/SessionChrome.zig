const std = @import("std");
const glyphs = @import("widgets/glyphs.zig");
const say_text = @import("testing/say_text.zig");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const chrome = @import("session_chrome.zig");
const AppScreen = @import("AppScreen.zig");
const ActivityBlock = @import("ActivityBlock.zig");
const StatusRow = @import("StatusRow.zig");
const Chip = @import("Chip.zig");
const Hover = @import("widgets/Hover.zig");
const SubmissionView = @import("submission_core.zig").View;
const session_notice = @import("session_notice.zig");
const lit = @import("widgets/lit.zig");
const Footer = @import("widgets/Footer.zig");
const session_line = @import("session_line.zig");
const Caps = @import("terminal.zig").Caps;
const app_input = @import("app_input.zig");
const widget_style = @import("widget_style.zig");
const ConversationViewport = @import("ConversationViewport.zig");
const Self = @This();
const empty_footer: vxfw.Text = .{ .text = "" };

pub const Actions = struct {
    userdata: *anyopaque,
    close: ?*const fn (*anyopaque, *vxfw.EventContext) anyerror!void = null,
    pick: ?*const fn (*anyopaque, *vxfw.EventContext) anyerror!void = null,
    connection: ?*const fn (*anyopaque, *vxfw.EventContext) anyerror!void = null,
    model: ?*const fn (*anyopaque, *vxfw.EventContext) anyerror!void = null,
    effort: ?*const fn (*anyopaque, *vxfw.EventContext) anyerror!void = null,
    details: ?*const fn (*anyopaque, *vxfw.EventContext) anyerror!void = null,
    recovery: std.enums.EnumArray(session_notice.Key, *const fn (*anyopaque, *vxfw.EventContext) anyerror!void),
    stop: *const fn (*anyopaque, *vxfw.EventContext) anyerror!void,
    tools: ?*const fn (*anyopaque, *vxfw.EventContext) anyerror!void = null,
    back: *const fn (*anyopaque, *vxfw.EventContext) anyerror!void,
    latest: *const fn (*anyopaque, *vxfw.EventContext) anyerror!void,
    status_page: *const fn (*anyopaque, *vxfw.EventContext) anyerror!void,
};

pub const Identity = struct {
    current: ?session_line.Facts = null,
    archive: @import("protocol.zig").SessionArchiveState = .active,

    fn fit(self: Identity, buffer: *[chrome.facts_bytes]u8, width: usize, script: glyphs.Script, method: vaxis.gwidth.Method) []const u8 {
        return self.spans(buffer, width, script, method).text;
    }

    fn spans(self: Identity, buffer: *[chrome.facts_bytes]u8, width: usize, script: glyphs.Script, method: vaxis.gwidth.Method) chrome.FooterSpans {
        return chrome.factsSpans(buffer, self.current, self.archive.badge(), width, script, method);
    }
};

pub const Recovery = struct {
    original: SubmissionView,
    action: session_notice.Key,
    repair: bool = false,
    placement: enum { normal, promoted, queued } = .normal,
};

pub const View = struct {
    caps: Caps,
    footer_focus: ?chrome.FooterFocus = null,
    focused: ?app_input.Target = null,
    activity: ActivityBlock.View = .{},
    list_visible: bool = false,
    browsing: bool = false,
    new_entries: u64 = 0,
    needs: ?chrome.Say = null,
    recovery: ?Recovery = null,
    progress: ?chrome.Say = null,
    stoppable: bool = false,
    keyboard: bool = false,
    details: bool = false,
    facts: Identity = .{},
    notice: ?chrome.Say = null,
    open: ?chrome.EdgeView = null,
    overlay: ?@import("InputArea.zig").Panel = null,
    info_footer: ?vxfw.Widget = null,
    choice: chrome.ChoiceState = .closed,
    width: u16,
};

status: StatusRow,
recovery: @FieldType(Actions, "recovery"),
facts: struct {
    identity: Identity = .{},
    style: vaxis.Style = .{},
    fill: vaxis.Cell = .{},
    method: vaxis.gwidth.Method = .unicode,
    script: glyphs.Script = .unicode,
    back: Chip,
    connection: Chip,
    model: Chip,
    effort: Chip,
    focus: ?chrome.FooterFocus = null,
},
activity: ActivityBlock = .{},
marker: Chip,
marker_text: [chrome.marker_bytes]u8 = undefined,
state: vxfw.Text = .{ .text = "", .softwrap = false, .overflow = .clip, .width_basis = .parent },
state_text: [state_text_bytes]u8 = undefined,
info: Chip,
info_edge: struct { footer: vxfw.Widget = empty_footer.widget(), caps: Caps = .{}, lit: bool = false } = .{},
pick: Chip,
close: Chip,
keys: chrome.FooterKeys = chrome.footerKeys(.closed),
details: Chip,
tools: Chip,
offer: ?Recovery = null,
list_visible: bool = false,
stoppable: bool = false,
stop_text: []const u8 = "",
open: ?chrome.EdgeView = null,

pub fn init(actions: Actions) Self {
    const chip = struct {
        fn of(on_click: *const fn (*anyopaque, *vxfw.EventContext) anyerror!void, userdata: *anyopaque) Chip {
            return .{ .label = "", .userdata = userdata, .on_click = on_click };
        }
    }.of;
    return .{
        .status = .{ .key = chip(actions.recovery.get(.status), actions.userdata), .stop = chip(actions.stop, actions.userdata) },
        .recovery = actions.recovery,
        .facts = .{ .back = chip(actions.back, actions.userdata), .connection = chip(actions.connection orelse actions.status_page, actions.userdata), .model = chip(actions.model orelse actions.status_page, actions.userdata), .effort = chip(actions.effort orelse actions.status_page, actions.userdata) },
        .marker = .{ .label = "", .userdata = actions.userdata, .on_click = actions.latest },
        .info = chip(actions.status_page, actions.userdata),
        .pick = chip(actions.pick orelse actions.status_page, actions.userdata),
        .close = chip(actions.close orelse actions.status_page, actions.userdata),
        .details = chip(actions.details orelse actions.recovery.get(.status), actions.userdata),
        .tools = chip(actions.tools orelse actions.status_page, actions.userdata),
    };
}

fn feedInset(list_visible: bool) u16 {
    return if (list_visible) 2 else 1;
}

pub fn recoveryFor(self: *const Self, original: SubmissionView, action: session_notice.Key) ?*const [36]u8 {
    const drawn = if (self.offer) |*drawn| drawn else return null;
    if (drawn.action != action or !std.meta.eql(drawn.original, original)) return null;
    return &drawn.original.key;
}

pub fn place(self: *Self, screen: *AppScreen.Session, input: *@import("InputArea.zig"), view: View) void {
    const caps = view.caps;
    const quiet = widget_style.of(caps, .{ .colour = .quiet });
    const attention = widget_style.of(caps, .{ .colour = .attention });
    self.status.method = caps.width;
    self.status.quiet = quiet;
    self.status.attention = attention;
    self.facts.method = caps.width;
    self.facts.script = .of(caps.drawsUnicode());
    self.facts.style = quiet;
    self.facts.fill = widget_style.frame(caps, .horizontal, view.keyboard);
    self.facts.focus = view.footer_focus;
    self.marker.method = caps.width;
    self.activity.present(view.activity);
    self.facts.back.focused = view.focused == .back;
    self.facts.connection.focused = view.focused == .connection;
    self.info.focused = view.focused == .info;
    self.marker.focused = view.focused == .latest;
    self.details.focused = view.focused == .details;
    self.status.key.focused = view.focused == .needs;
    self.status.stop.focused = view.focused == .stop;
    self.tools.focused = view.focused == .tools;
    self.open = view.open;
    self.status.bar = chrome.bar(.{
        .needs = view.needs,
        .progress = view.progress,
        .notice = view.notice,
        .width = view.width,
        .method = self.status.method,
    });
    const changed = if (view.recovery) |next| self.recoveryFor(next.original, next.action) == null else self.offer != null;
    if (changed) {
        self.status.key.cancelPress();
        self.details.cancelPress();
    }
    self.offer = view.recovery;
    if (view.recovery) |offer| {
        const label = if (view.needs != null or offer.placement != .normal) offer.action.words(.full) else "";
        self.status.key.offer(label, self.recovery.get(offer.action));
    } else self.status.key.offer("", self.recovery.get(.status));
    self.facts.identity = view.facts;
    self.list_visible = view.list_visible;
    self.stoppable = view.stoppable;
    self.stop_text = chrome.stopChip(caps.unicode);
    self.keys = chrome.footerKeys(view.choice);
    self.details.label = if (view.details) "details" else "";
    self.state.text = stateText(&self.state_text, self.status.bar.left, self.status.key.label, self.facts.script);
    self.state.style = if (self.status.bar.tone == .attention) self.status.attention else self.status.quiet;
    input.facts = .{ .userdata = self, .drawFn = drawFooter };
    input.status = self.state.widget();
    if (view.info_footer) |footer| {
        self.info_edge = .{ .footer = footer, .caps = caps, .lit = view.keyboard };
        input.facts = .{ .userdata = self, .drawFn = drawInfoEdge };
        input.status = null;
    }
    const inset = feedInset(view.list_visible);
    const column = ConversationViewport.feedColumn(view.width, inset);
    screen.column = column;
    input.column = if (view.overlay != null and view.overlay.? == .instead)
        ConversationViewport.centredColumn(view.width, inset)
    else
        column;
    screen.tail = null;
    self.marker.label = chrome.marker(&self.marker_text, view.new_entries);
    self.marker.style = widget_style.of(caps, .{ .colour = .ink });
    self.marker.hover = Hover.underlined(self.marker.style);
    input.marker = if (view.browsing) self.marker.widget() else null;
    input.panel = view.overlay;
}

pub fn focusWidget(self: *Self, target: app_input.Target) ?vxfw.Widget {
    return switch (target) {
        .back => self.facts.back.widget(),
        .connection => self.facts.connection.widget(),
        .model => self.facts.model.widget(),
        .effort => self.facts.effort.widget(),
        .info => self.info.widget(),
        .latest => self.marker.widget(),
        .details => self.details.widget(),
        .needs => self.status.key.widget(),
        .stop => self.status.stop.widget(),
        .tools => self.tools.widget(),
        .list, .settings_row, .feed, .input => null,
    };
}

pub fn activityWidget(self: *Self) vxfw.Widget {
    return self.activity.widget();
}

pub fn noteVisible(self: *const Self) bool {
    return self.activity.noteVisible();
}

fn withoutKey(said: chrome.Say, key: []const u8) chrome.Say {
    const between = glyphs.get(.unicode).separator;
    var words = said.words;
    if (key.len != 0 and std.mem.endsWith(u8, words, key)) {
        const prefix = words[0 .. words.len - key.len];
        if (std.mem.endsWith(u8, prefix, between)) words = prefix[0 .. prefix.len - between.len];
    }
    return .{ .words = words, .tone = said.tone };
}

fn stateText(buffer: *[state_text_bytes]u8, said: chrome.Say, key: []const u8, script: glyphs.Script) []const u8 {
    var out = std.Io.Writer.fixed(buffer);
    out.writeAll(said.sign()) catch unreachable;
    glyphs.project(&out, withoutKey(said, key).words, script) catch unreachable;
    return out.buffered();
}

fn drawInfoEdge(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *Self = @ptrCast(@alignCast(raw));
    const surface = try self.info_edge.footer.draw(ctx);
    @import("card_box.zig").edge(surface, 0, self.info_edge.caps, self.info_edge.lit);
    return surface;
}

const state_text_bytes = @import("marks.zig").attention_sign.len + session_notice.max_line_bytes;

fn keysWidth(ctx: vxfw.DrawContext, keys: []const *Chip, script: glyphs.Script) usize {
    var total: usize = 0;
    var count: usize = 0;
    for (keys) |key| if (key.label.len != 0) {
        if (count != 0) total += ctx.stringWidth(glyphs.get(script).separator);
        total += @as(usize, key.width());
        count += 1;
    };
    return if (count == 0) 0 else total + 2;
}

fn rightFacts(ctx: vxfw.DrawContext, facts: ?session_line.Facts, background: []const u8, room: usize, script: glyphs.Script) std.mem.Allocator.Error![]const u8 {
    const buffer = try ctx.arena.create([chrome.facts_right_bytes]u8);
    const lead = if (background.len == 0) "" else try std.fmt.allocPrint(ctx.arena, " {s}", .{background});
    const words = chrome.factsRight(buffer, facts) orelse return if (lead.len == 0) "" else std.fmt.allocPrint(ctx.arena, "{s} ", .{lead});
    const padded = try std.fmt.allocPrint(ctx.arena, " {s} ", .{words});
    if (ctx.stringWidth(padded) <= room) return if (lead.len == 0) padded else std.fmt.allocPrint(ctx.arena, "{s} {s}{s}", .{ lead, glyphs.get(script).dot, padded });
    return if (lead.len == 0) "" else std.fmt.allocPrint(ctx.arena, "{s} ", .{lead});
}

fn drawFooter(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *Self = @ptrCast(@alignCast(raw));
    self.status.stop.label = if (self.keys.other_actions and self.stoppable) self.stop_text else "";
    const primary = if (self.keys.choice) |keys| self.choiceChip(keys.actions[0].action) else switch (self.keys.action) {
        .info => &self.info,
        .pick => &self.pick,
    };
    const secondary = if (self.keys.choice) |keys| self.choiceChip(keys.actions[1].action) else &self.close;
    primary.label = self.keys.text;
    secondary.label = if (self.keys.choice) |keys| keys.actions[1].text else "";
    if (!self.keys.other_actions) {
        self.status.key.label = "";
        self.details.label = "";
    }
    const offer = if (self.keys.other_actions) self.offer else null;
    const ordinary_details = offer != null and offer.?.action == .status and !offer.?.repair;
    const promoted = offer != null and offer.?.placement == .promoted and !ordinary_details;
    const prefix = if (self.list_visible) "─ " else "─ ‹ ";
    const edge_room: usize = @as(usize, ctx.max.width.?) -| ctx.stringWidth(prefix);
    const background_buffer = try ctx.arena.create([chrome.background_bytes]u8);
    const background: []const u8 = if (chrome.backgroundWords(background_buffer, self.facts.identity.current)) |words| if (ctx.stringWidth(words) + 2 <= edge_room) words else "" else "";
    const details_action = !promoted and offer != null and offer.?.action == .status and self.details.label.len != 0;
    if (details_action) self.status.key.label = "";
    const repair_details = details_action and offer.?.repair;
    const notice = if (promoted or repair_details) null else self.status.bar.notice;
    const queued = notice != null and offer != null and offer.?.placement == .queued;
    var lead = if (promoted) "" else if (notice) |text|
        try chrome.noticeLine(ctx.arena, if (queued) withoutKey(text, offer.?.action.words(.full)) else text, self.facts.script)
    else
        background;
    const separator = glyphs.get(self.facts.script).separator;
    const recovery = if (details_action) &self.details else &self.status.key;
    const show_recovery = offer != null and (notice == null or queued) and recovery.label.len != 0;
    const size = ctx.max.size();
    if (show_recovery) {
        const action = offer.?.action;
        recovery.label = action.words(.full);
        if (promoted or recovery.width() + 2 > size.width) recovery.label = action.words(.compact);
        if (ctx.stringWidth(lead) + ctx.stringWidth(separator) + recovery.width() + 2 > size.width) lead = "";
    }
    const key_room = if (lead.len == 0) edge_room else edge_room -| (ctx.stringWidth(lead) + ctx.stringWidth(separator));
    var keys: []const *Chip = if (promoted)
        &.{&self.status.key}
    else if (queued)
        &.{ &self.status.key, &self.details }
    else if (notice != null)
        &.{&self.details}
    else if (self.keys.choice != null)
        &.{ primary, secondary }
    else
        &.{ &self.details, &self.status.key, &self.status.stop };
    if (!repair_details and keysWidth(ctx, keys, self.facts.script) > key_room) {
        if (keys[0] == &self.details) keys = keys[1..];
        if (queued) keys = keys[0..1];
    }
    if (keysWidth(ctx, keys, self.facts.script) > key_room) self.status.stop.label = "";
    var right: std.ArrayList(u8) = .empty;
    try right.appendSlice(ctx.arena, lead);
    for (keys) |key| {
        if (key.label.len == 0) continue;
        if (right.items.len != 0) try right.appendSlice(ctx.arena, separator);
        try right.appendSlice(ctx.arena, key.label);
    }
    const keys_shown = right.items.len != lead.len;
    const buffer = try ctx.arena.create([chrome.facts_bytes]u8);
    const identity_cells = ctx.stringWidth(self.facts.identity.fit(buffer, key_room, self.facts.script, self.facts.method));
    const right_text: []const u8 = if (notice != null or keys_shown)
        try std.fmt.allocPrint(ctx.arena, " {s} ", .{right.items})
    else
        try rightFacts(ctx, self.facts.identity.current, background, key_room -| identity_cells -| 1, self.facts.script);
    const footer = try ctx.arena.create(Footer);
    footer.* = .{ .left = "", .right = right_text, .notice = if (notice != null) right_text else null, .style = self.facts.style, .fill = self.facts.fill };
    if (notice) |text| {
        var tone = self.facts.style;
        if (text.tone == .attention) tone.fg = self.status.attention.fg;
        footer.right_style = tone;
    }
    footer.left_inset = if (show_recovery and recovery.width() + 2 > size.width) 0 else 1;
    const right_col = footer.rightColumn(ctx, size.width);
    const right_width = size.width - right_col;
    const gap: u16 = @intFromBool(right_width != 0);
    const room = right_col -| gap -| @as(u16, @intCast(ctx.stringWidth(prefix)));
    const spans = self.facts.identity.spans(buffer, room, self.facts.script, self.facts.method);
    footer.left = try std.fmt.allocPrint(ctx.arena, "{s}{s} ", .{ prefix["─".len..], spans.text });
    var surface = try footer.widget().draw(ctx);
    surface.widget = .{ .userdata = self, .drawFn = drawFooter, .eventHandler = footerEvent };
    if (surface.size.width == 0 or surface.size.height == 0) return surface;
    const children = try ctx.arena.alloc(vxfw.SubSurface, keys.len + spans.len + 2);
    var count: usize = 0;
    const back_col: u16 = 2;
    if (!self.list_visible and right_col > back_col) {
        self.facts.back.label = "‹";
        children[count] = try footerChip(&self.facts.back, self.facts.style, false, self.facts.method, ctx, back_col, 1);
        count += 1;
    }
    var identity_col: usize = ctx.stringWidth(prefix);
    for (spans.spans[0..spans.len]) |span| {
        const width = ctx.stringWidth(span.text);
        if (span.field) |field| {
            const chip, const focused = switch (field) {
                .connection => .{ &self.facts.connection, self.facts.connection.focused },
                .model => .{ &self.facts.model, self.facts.focus == .model },
                .effort => .{ &self.facts.effort, self.facts.focus == .effort },
            };
            chip.label = span.text;
            chip.focused = focused;
            if (identity_col + width <= right_col) {
                children[count] = try footerChip(chip, self.facts.style, self.open == @as(chrome.EdgeView, switch (field) {
                    .connection => .connection,
                    .model => .model,
                    .effort => .effort,
                }), self.facts.method, ctx, @intCast(identity_col), @intCast(width));
                count += 1;
            }
        }
        identity_col += width;
    }
    var col: usize = right_col + 1;
    var first = lead.len == 0;
    self.tools.label = "";
    if (!first and notice == null) {
        const width = ctx.stringWidth(background);
        if (col + width <= surface.size.width) {
            self.tools.label = background;
            children[count] = try footerChip(&self.tools, self.facts.style, self.open == .tools, self.facts.method, ctx, @intCast(col), @intCast(width));
            count += 1;
        }
    }
    if (!first) col += ctx.stringWidth(lead);
    for (keys) |key| if (keys_shown and key.label.len != 0) {
        if (!first) col += ctx.stringWidth(separator);
        first = false;
        if (col < surface.size.width) {
            const width: u16 = @intCast(@min(ctx.stringWidth(key.label), surface.size.width - col));
            children[count] = try footerChip(key, self.facts.style, false, self.facts.method, ctx, @intCast(col), width);
            count += 1;
        }
        col += ctx.stringWidth(key.label);
    };
    surface.children = children[0..count];
    return surface;
}

fn footerEvent(raw: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (self.keys.choice == null) try self.info.widget().handleEvent(ctx, event);
}

fn choiceChip(self: *Self, action: chrome.ChoiceAction) *Chip {
    return switch (action) {
        .pick => &self.pick,
        .close => &self.close,
    };
}

fn footerChip(chip: *Chip, quiet: vaxis.Style, open: bool, method: vaxis.gwidth.Method, ctx: vxfw.DrawContext, col: u16, width: u16) !vxfw.SubSurface {
    var style = quiet;
    style.bold = lit.control(.{ .active = open }).emphasis;
    chip.method = method;
    chip.style = style;
    chip.hover = Hover.underlined(style);
    return .{ .origin = .{ .col = col, .row = 0 }, .surface = try chip.widget().draw(ctx.withConstraints(.{}, .{ .width = width, .height = 1 })) };
}

fn sampleRecovery(action: session_notice.Key, placement: @FieldType(Recovery, "placement")) Recovery {
    return .{
        .original = .{ .kind = .message, .key = @splat('K'), .state = switch (action) {
            .retry => .unconfirmed,
            .discard => .rejected,
            .status => .not_started,
        }, .last_error = null },
        .action = action,
        .repair = action == .status,
        .placement = placement,
    };
}

const Recorder = struct {
    const Action = enum { retry, discard, status, stop, back, latest, status_page, model, effort, pick, close };
    clicked: std.enums.EnumArray(Action, usize) = .initFill(0),
    fn on(comptime which: anytype) *const fn (*anyopaque, *vxfw.EventContext) anyerror!void {
        return struct {
            fn click(raw: *anyopaque, _: *vxfw.EventContext) !void {
                const self: *Recorder = @ptrCast(@alignCast(raw));
                self.clicked.set(which, self.clicked.get(which) + 1);
            }
        }.click;
    }
    fn actions(self: *Recorder) Actions {
        return .{ .userdata = self, .recovery = .init(.{ .retry = on(.retry), .discard = on(.discard), .status = on(.status) }), .stop = on(.stop), .back = on(.back), .latest = on(.latest), .status_page = on(.status_page), .model = on(.model), .effort = on(.effort), .pick = on(.pick), .close = on(.close) };
    }
    fn event(_: *anyopaque, _: *vxfw.EventContext, _: vxfw.Event) !void {}
};

fn placeOnly(self: *Self, view: View) void {
    var bytes: [16]u8 = undefined;
    var editor: @import("DraftEditor.zig") = .init(&bytes);
    var input: @import("InputArea.zig") = .{ .composer = .{ .editor = &editor } };
    var content: AppScreen.Content = .{ .shown = undefined };
    var screen: AppScreen.Session = .{ .content = &content, .input = input.widget(), .userdata = &content, .on_event = undefined };
    self.place(&screen, &input, view);
}

fn clickAt(frame: vxfw.Surface, arena: std.mem.Allocator, ctx: *vxfw.EventContext, row: u16, col: u16) !void {
    var hits: std.ArrayList(vxfw.HitResult) = .empty;
    try frame.hitTest(arena, &hits, .{ .row = row, .col = col });
    if (hits.items.len == 0) return;
    const target = hits.items[hits.items.len - 1].widget;
    const press: vaxis.Mouse = .{ .col = @intCast(col), .row = @intCast(row), .button = .left, .mods = .{}, .type = .press };
    var release = press;
    release.type = .release;
    try target.handleEvent(ctx, .{ .mouse = press });
    try target.handleEvent(ctx, .{ .mouse = release });
}

fn trimFill(text: []const u8) []const u8 {
    var end = text.len;
    while (end > 0) {
        if (text[end - 1] == ' ') {
            end -= 1;
        } else if (std.mem.endsWith(u8, text[0..end], "─")) {
            end -= "─".len;
        } else break;
    }
    return text[0..end];
}

test "the Session chrome fills the slots for the latest view and for browsing, and each click runs its action" {
    var recorder: Recorder = .{};
    var self: Self = .init(recorder.actions());
    var bytes: [16]u8 = undefined;
    var editor: @import("DraftEditor.zig") = .init(&bytes);
    var input: @import("InputArea.zig") = .{ .composer = .{ .editor = &editor } };
    const document = try std.testing.allocator.create(@import("ConversationViewport.zig").Document);
    defer std.testing.allocator.destroy(document);
    document.* = .{};
    try document.append("Port the overview\nI'll start.\n");
    var transcript: @import("DocumentView.zig") = .{};
    transcript.present(.{ .caps = .{ .width = .unicode }, .document = document });
    var facade: AppScreen.Content = .{ .shown = transcript.widget() };
    var screen: AppScreen.Session = .{ .content = &facade, .input = input.widget(), .userdata = &recorder, .on_event = Recorder.event };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    const draw: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 24 }, .cell_size = .{} };
    const view: View = .{
        .caps = .{ .width = .unicode },
        .activity = .{ .work = .{ .mark = "◝", .tone = .normal, .words = "Thinking", .clock = .{ .elapsed = 12 } }, .live = .{ .total = 5 } },
        .needs = .attention("Not confirmed · ctrl+r retries original"),
        .recovery = sampleRecovery(.retry, .normal),
        .stoppable = true,
        .facts = .{ .current = .{ .model = "gpt-6.1-sol", .effort = .high, .context = session_line.Context.atLeft(62) } },
        .width = 80,
    };

    self.place(&screen, &input, view);
    try std.testing.expect(screen.tail == null and input.marker == null);
    const live = try screen.widget().draw(draw);
    try clickAt(live, arena.allocator(), &ctx, 22, 4);
    try clickAt(live, arena.allocator(), &ctx, 22, 55);
    try clickAt(live, arena.allocator(), &ctx, 22, 73);
    try std.testing.expectEqual(@as(usize, 0), recorder.clicked.get(.status_page));
    try std.testing.expectEqual(@as(usize, 1), recorder.clicked.get(.back));
    try std.testing.expectEqual(@as(usize, 1), recorder.clicked.get(.retry));
    try std.testing.expectEqual(@as(usize, 1), recorder.clicked.get(.stop));

    var browsing = view;
    browsing.browsing = true;
    browsing.new_entries = 3;
    self.place(&screen, &input, browsing);
    try std.testing.expect(screen.tail == null);
    const back = try screen.widget().draw(draw);
    try std.testing.expectEqualStrings("↓ 3 new", self.marker.label);
    try clickAt(back, arena.allocator(), &ctx, 20, 40);
    try std.testing.expectEqual(@as(usize, 1), recorder.clicked.get(.latest));
}

test "SUI-237 the chrome draws its status, facts and marker in its caps' styles and marks exactly the focused target" {
    const Target = @import("app_input.zig").Target;
    const Field = @import("app_input.zig").Field;
    const Found = struct {
        fn find(surface: vxfw.Surface, target: vxfw.Widget) ?vxfw.Surface {
            if (surface.widget.eql(target) and surface.size.width != 0 and surface.size.height != 0) return surface;
            for (surface.children) |child| if (find(child.surface, target)) |found| return found;
            return null;
        }
    };
    var recorder: Recorder = .{};
    var self: Self = .init(recorder.actions());
    var bytes: [16]u8 = undefined;
    var editor: @import("DraftEditor.zig") = .init(&bytes);
    var input: @import("InputArea.zig") = .{ .composer = .{ .editor = &editor } };
    const document = try std.testing.allocator.create(@import("ConversationViewport.zig").Document);
    defer std.testing.allocator.destroy(document);
    document.* = .{};
    try document.append("Port the overview\nI'll start.\n");
    var transcript: @import("DocumentView.zig") = .{};
    transcript.present(.{ .caps = .{ .width = .unicode }, .document = document });
    var facade: AppScreen.Content = .{ .shown = transcript.widget() };
    var screen: AppScreen.Session = .{ .content = &facade, .input = input.widget(), .userdata = &recorder, .on_event = Recorder.event };
    const focuses = [_]?Target{ null, .back, .model, .effort, .info, .latest, .details, .needs, .stop };
    for (std.enums.values(Caps.Depth)) |depth| for (focuses) |focused| for ([_]bool{ false, true }) |browsing| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const caps: Caps = .{ .unicode = true, .width = .unicode, .depth = depth };
        const footer: ?Field = if (focused) |target| switch (target) {
            .model => .model,
            .effort => .effort,
            else => null,
        } else .input;
        const view: View = .{
            .caps = caps,
            .browsing = browsing,
            .new_entries = 3,
            .needs = .attention("Not confirmed · ctrl+r retries original"),
            .recovery = sampleRecovery(.retry, .normal),
            .stoppable = true,
            .details = true,
            .facts = .{ .current = .{ .model = "gpt-6.1-sol", .effort = .high, .context = session_line.Context.atLeft(62) } },
            .footer_focus = footer,
            .focused = focused,
            .width = 80,
        };
        const draw: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 24 }, .cell_size = .{} };
        self.place(&screen, &input, view);
        const frame = try screen.widget().draw(draw);

        const quiet = widget_style.of(caps, .{ .colour = .quiet });
        var underlined = quiet;
        underlined.ul_style = .single;
        try std.testing.expectEqual(focused == .back, self.facts.back.focused);
        try std.testing.expectEqual(focused == .info, self.info.focused);
        try std.testing.expectEqual(focused == .latest, self.marker.focused);
        try std.testing.expectEqual(focused == .details, self.details.focused);
        try std.testing.expectEqual(focused == .needs, self.status.key.focused);
        try std.testing.expectEqual(focused == .stop, self.status.stop.focused);

        try std.testing.expectEqualDeep(if (focused == .back) underlined else quiet, Found.find(frame, self.facts.back.widget()).?.readCell(0, 0).style);
        try std.testing.expectEqualDeep(if (focused == .details) underlined else quiet, Found.find(frame, self.details.widget()).?.readCell(0, 0).style);
        try std.testing.expectEqualDeep(if (focused == .needs) underlined else quiet, Found.find(frame, self.status.key.widget()).?.readCell(0, 0).style);
        try std.testing.expectEqualDeep(if (focused == .stop) underlined else quiet, Found.find(frame, self.status.stop.widget()).?.readCell(0, 0).style);
        try std.testing.expectEqualDeep(if (footer == .model) underlined else quiet, Found.find(frame, self.facts.model.widget()).?.readCell(0, 0).style);
        try std.testing.expectEqualDeep(if (footer == .effort) underlined else quiet, Found.find(frame, self.facts.effort.widget()).?.readCell(0, 0).style);
        try std.testing.expectEqual(browsing, Found.find(frame, self.marker.widget()) != null);
        var ink = widget_style.of(caps, .{ .colour = .ink });
        if (focused == .latest) ink.ul_style = .single;
        if (browsing) try std.testing.expectEqualDeep(ink, Found.find(frame, self.marker.widget()).?.readCell(0, 0).style);
        try std.testing.expect(Found.find(frame, self.info.widget()) == null);
    };
}

test "SessionChrome puts notices in Footer without a state row and preserves needs and palette" {
    var recorder: Recorder = .{};
    var self: Self = .init(recorder.actions());
    var bytes: [16]u8 = undefined;
    var editor: @import("DraftEditor.zig") = .init(&bytes);
    var input: @import("InputArea.zig") = .{ .composer = .{ .editor = &editor } };
    const document = try std.testing.allocator.create(@import("ConversationViewport.zig").Document);
    defer std.testing.allocator.destroy(document);
    document.* = .{};
    var transcript: @import("DocumentView.zig") = .{};
    transcript.present(.{ .caps = .{ .width = .unicode }, .document = document });
    var facade: AppScreen.Content = .{ .shown = transcript.widget() };
    var screen: AppScreen.Session = .{ .content = &facade, .input = input.widget(), .userdata = &recorder, .on_event = Recorder.event };
    const palette: vxfw.Text = .{ .text = "/setup" };

    self.place(&screen, &input, .{ .caps = .{ .width = .unicode }, .width = 80, .notice = chrome.Say.quiet("Copied 12 lines"), .overlay = .{ .inline_panel = palette.widget() } });
    try std.testing.expectEqualStrings("Copied 12 lines", self.status.bar.notice.?.words);
    try std.testing.expectEqualStrings("", self.state.text);
    try std.testing.expect(input.panel.?.inline_panel.eql(palette.widget()));
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]u16{ 46, 140 }) |width| {
        const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 12 }, .cell_size = .{} };
        self.place(&screen, &input, .{ .caps = .{ .width = .unicode }, .width = width, .facts = .{ .archive = .archived } });
        const idle = try input.widget().draw(ctx);
        self.place(&screen, &input, .{ .caps = .{ .width = .unicode }, .width = width, .facts = .{ .archive = .archived }, .progress = chrome.Say.quiet("Opening…") });
        const opening = try input.widget().draw(ctx);
        try std.testing.expectEqual(idle.size.height, opening.size.height);
        try std.testing.expectEqualStrings("", self.state.text);
        try say_text.expect("Opening…", self.status.bar.notice.?);
        self.place(&screen, &input, .{ .caps = .{ .width = .unicode }, .width = width, .facts = .{ .archive = .archived }, .notice = chrome.Say.quiet("Copied 3 lines"), .stoppable = true });
        const noticed = try input.widget().draw(ctx);
        try std.testing.expectEqual(idle.size.height, noticed.size.height);
        const footer = try input.facts.draw(ctx);
        for ("Copied 3 lines", width - 1 - "Copied 3 lines".len..) |byte, col| try std.testing.expectEqual(byte, footer.readCell(col, 0).char.grapheme[0]);
        try std.testing.expectEqual(@as(usize, 1), footer.children.len);
    }

    self.place(&screen, &input, .{ .caps = .{ .width = .unicode }, .width = 80 });
    try std.testing.expect(input.panel == null);
    self.place(&screen, &input, .{ .caps = .{ .width = .unicode }, .width = 80, .notice = chrome.Say.quiet("Copied 12 lines"), .needs = .attention("Not confirmed · ctrl+r retries original"), .recovery = sampleRecovery(.retry, .normal) });
    try std.testing.expectEqualStrings("Not confirmed · ctrl+r retries original", self.status.bar.left.words);
    try std.testing.expectEqualStrings("! ", self.status.bar.left.sign());
    try std.testing.expectEqualStrings(session_notice.Key.retry.words(.full), self.status.key.label);
    try std.testing.expectEqualStrings("! Not confirmed", self.state.text);
}

test "SessionChrome queued recovery keeps the retry notice and a clickable details action when it fits" {
    var recorder: Recorder = .{};
    var actions = recorder.actions();
    actions.details = Recorder.on(.pick);
    var self: Self = .init(actions);
    var bytes: [16]u8 = undefined;
    var editor: @import("DraftEditor.zig") = .init(&bytes);
    var input: @import("InputArea.zig") = .{ .composer = .{ .editor = &editor } };
    var screen: AppScreen.Session = undefined;
    screen.input = input.widget();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    for ([_]bool{ true, false }) |unicode| for ([_]bool{ false, true }) |available| {
        const caps: Caps = .{ .unicode = unicode, .width = .unicode };
        self.place(&screen, &input, .{ .caps = caps, .width = 80, .details = available, .recovery = sampleRecovery(.retry, .queued), .notice = chrome.Say.quiet("Not confirmed · ctrl+r retries original"), .facts = .{ .current = .{ .model = "model", .background = 3 } } });
        for ([_]u16{ 80, 15, 46, 80 }) |width| {
            const footer = try input.facts.draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 1 }, .cell_size = .{} });
            var text: std.Io.Writer.Allocating = .init(arena.allocator());
            for (footer.buffer) |cell| if (cell.char.width != 0) try text.writer.writeAll(cell.char.grapheme);
            try std.testing.expectEqual(1, std.mem.count(u8, text.written(), "ctrl+r retries"));
            if (width >= 46) try std.testing.expect(std.mem.indexOf(u8, text.written(), "ctrl+r retries original") != null);
            const show = available and width == 80;
            try std.testing.expectEqual(show, std.mem.indexOf(u8, text.written(), "details") != null);
            const before = recorder.clicked.get(.pick);
            const retries = recorder.clicked.get(.retry);
            try clickAt(footer, arena.allocator(), &events, 0, width - 2);
            if (show) try clickAt(footer, arena.allocator(), &events, 0, width - 2 - @as(u16, " - details".len));
            try std.testing.expectEqual(before + @as(usize, @intFromBool(show)), recorder.clicked.get(.pick));
            try std.testing.expectEqual(retries + 1, recorder.clicked.get(.retry));
            try std.testing.expectEqual(0, recorder.clicked.get(.status_page));
        }
    };
}

test "SUI-162 recovery notice priority follows the current view" {
    var recorder: Recorder = .{};
    var self: Self = .init(recorder.actions());
    var bytes: [16]u8 = undefined;
    var editor: @import("DraftEditor.zig") = .init(&bytes);
    var input: @import("InputArea.zig") = .{ .composer = .{ .editor = &editor } };
    var screen: AppScreen.Session = undefined;
    screen.input = input.widget();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 1 }, .cell_size = .{} };
    var view: View = .{ .caps = .{ .width = .unicode }, .width = 80, .recovery = sampleRecovery(.status, .normal), .details = true, .notice = chrome.Say.quiet("ctrl+r retries") };
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    for ([_]bool{ false, true, false }) |recovery| {
        view.recovery = if (recovery) sampleRecovery(.retry, .promoted) else sampleRecovery(.status, .normal);
        self.place(&screen, &input, view);
        const footer = try input.facts.draw(ctx);
        var text: std.Io.Writer.Allocating = .init(arena.allocator());
        for (footer.buffer) |cell| if (cell.char.width != 0) try text.writer.writeAll(cell.char.grapheme);
        try std.testing.expectEqual(recovery, std.mem.indexOf(u8, text.written(), "ctrl+r retries") != null);
        const action: Recorder.Action = if (recovery) .retry else .status;
        const before = recorder.clicked.get(action);
        try clickAt(footer, arena.allocator(), &events, 0, footer.size.width - 2);
        try std.testing.expectEqual(before + 1, recorder.clicked.get(action));
        try std.testing.expectEqual(0, recorder.clicked.get(.status_page));
    }
    view.recovery = null;
    self.place(&screen, &input, view);
    const footer = try input.facts.draw(ctx);
    var text: std.Io.Writer.Allocating = .init(arena.allocator());
    for (footer.buffer) |cell| if (cell.char.width != 0) try text.writer.writeAll(cell.char.grapheme);
    try std.testing.expect(std.mem.indexOf(u8, text.written(), "ctrl+r retries") != null);
    const labels: Footer = .{ .left = "Chat", .right = "esc ", .left_inset = 2, .style = widget_style.of(view.caps, .{ .colour = .quiet }) };
    view.info_footer = labels.widget();
    for ([_]bool{ false, true }) |keyboard| for ([_]bool{ true, false }) |recovery| {
        view.recovery = if (recovery) sampleRecovery(.retry, .promoted) else null;
        view.keyboard = keyboard;
        self.place(&screen, &input, view);
        try std.testing.expect(input.status == null);
        const edge = try input.facts.draw(ctx.withConstraints(.{}, .{ .width = 14, .height = 1 }));
        var shown: std.ArrayList(u8) = .empty;
        for (0..14) |col| try shown.appendSlice(arena.allocator(), edge.readCell(@intCast(col), 0).char.grapheme);
        try std.testing.expectEqualStrings("\u{2500} Chat \u{2500}\u{2500} esc ", shown.items);
        try std.testing.expectEqualDeep(widget_style.frame(view.caps, .horizontal, keyboard), edge.readCell(0, 0));
        try std.testing.expectEqualDeep(self.facts.fill, edge.readCell(7, 0));
    };
}

test "SessionChrome footer keeps identity left and active keys right, with back only while the list is hidden" {
    var recorder: Recorder = .{};
    var self: Self = .init(recorder.actions());
    var bytes: [16]u8 = undefined;
    var editor: @import("DraftEditor.zig") = .init(&bytes);
    var input: @import("InputArea.zig") = .{ .composer = .{ .editor = &editor } };
    const document = try std.testing.allocator.create(@import("ConversationViewport.zig").Document);
    defer std.testing.allocator.destroy(document);
    document.* = .{};
    var transcript: @import("DocumentView.zig") = .{};
    transcript.present(.{ .caps = .{ .width = .unicode }, .document = document });
    var facade: AppScreen.Content = .{ .shown = transcript.widget() };
    var screen: AppScreen.Session = .{ .content = &facade, .input = input.widget(), .userdata = &recorder, .on_event = Recorder.event };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    for ([_]u16{ 140, 46 }) |width| for ([_]bool{ true, false }) |list_visible| {
        self.place(&screen, &input, .{ .caps = .{ .width = .unicode }, .width = width, .facts = .{ .current = .{ .model = "model", .effort = .high, .context = session_line.Context.atLeft(62) } }, .list_visible = list_visible, .stoppable = true });
        const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 1 }, .cell_size = .{} };
        const footer = try input.facts.draw(ctx);
        try std.testing.expectEqual(@as(u16, 1), footer.size.height);
        try std.testing.expectEqualStrings("─", footer.readCell(0, 0).char.grapheme);
        try std.testing.expectEqualStrings(" ", footer.readCell(1, 0).char.grapheme);
        try std.testing.expectEqualStrings(if (list_visible) "m" else "‹", footer.readCell(2, 0).char.grapheme);
        try std.testing.expectEqualStrings("p", footer.readCell(width - 2, 0).char.grapheme);
        try std.testing.expectEqualStrings(" ", footer.readCell(width - 1, 0).char.grapheme);
        try std.testing.expectEqualStrings("", self.state.text);
        if (!list_visible) try clickAt(footer, arena.allocator(), &events, 0, 2);
        try clickAt(footer, arena.allocator(), &events, 0, width - 2);
    };
    try std.testing.expectEqual(@as(usize, 2), recorder.clicked.get(.back));
    try std.testing.expectEqual(@as(usize, 4), recorder.clicked.get(.stop));
    self.place(&screen, &input, .{ .caps = .{ .width = .unicode }, .width = 46, .facts = .{ .archive = .archived } });
    const archived = try input.facts.draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 46, .height = 1 }, .cell_size = .{} });
    for (archived.buffer) |cell| try std.testing.expect(!std.mem.eql(u8, cell.char.grapheme, "/"));
    for (0..8) |width| for (0..2) |height| {
        const tiny = try input.facts.draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = @intCast(width), .height = @intCast(height) }, .cell_size = .{} });
        try std.testing.expect(tiny.size.width <= width and tiny.size.height <= height);
        for (tiny.children) |child| try std.testing.expect(child.origin.col + child.surface.size.width <= width);
    };
}

test "SUI-248 SessionChrome footer right side shows the background count, then stop, else context, on the bottom edge across widths and encodings" {
    var recorder: Recorder = .{};
    var self: Self = .init(recorder.actions());
    var bytes: [16]u8 = undefined;
    var editor: @import("DraftEditor.zig") = .init(&bytes);
    var input: @import("InputArea.zig") = .{ .composer = .{ .editor = &editor } };
    const document = try std.testing.allocator.create(@import("ConversationViewport.zig").Document);
    defer std.testing.allocator.destroy(document);
    document.* = .{};
    var transcript: @import("DocumentView.zig") = .{};
    transcript.present(.{ .caps = .{ .width = .unicode }, .document = document });
    var facade: AppScreen.Content = .{ .shown = transcript.widget() };
    var screen: AppScreen.Session = .{ .content = &facade, .input = input.widget(), .userdata = &recorder, .on_event = Recorder.event };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    for ([_]bool{ true, false }) |unicode| for ([_]bool{ false, true }) |stoppable| for ([_]bool{ false, true }) |list_visible| for ([_]bool{ false, true }) |with_context| for ([_]u64{ 0, 3 }) |background| for ([_]u16{ 20, 40, 84, 160 }) |width| {
        const caps: Caps = .{ .unicode = unicode, .width = .unicode };
        const context: ?session_line.Context = if (with_context) session_line.Context.atLeft(46) else null;
        const before_stop = recorder.clicked.get(.stop);
        self.place(&screen, &input, .{ .caps = caps, .width = width, .facts = .{ .current = .{ .model = "model", .effort = .high, .context = context, .background = background } }, .list_visible = list_visible, .stoppable = stoppable });
        const footer = try input.facts.draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 1 }, .cell_size = .{} });
        try std.testing.expectEqual(@as(u16, 1), footer.size.height);
        try std.testing.expectEqual(width, footer.size.width);
        var text: std.Io.Writer.Allocating = .init(arena.allocator());
        for (footer.buffer) |cell| if (cell.char.width != 0) try text.writer.writeAll(cell.char.grapheme);
        const shown = text.written();
        const stop_word = if (unicode) "▪ stop" else "# stop";
        const dot = if (unicode) "·" else "-";
        const stop_shown = stoppable;
        const needed = @as(usize, if (list_visible) 2 else 4) + session_line.cells("model · high", .unicode) + 1 + @as(usize, if (background != 0) session_line.cells("& 3 · ", .unicode) else 0) + " 46% context left ".len;
        const context_shown = !stop_shown and with_context and width >= needed;
        try std.testing.expectEqual(stop_shown, std.mem.indexOf(u8, shown, stop_word) != null);
        if (context_shown) try std.testing.expect(std.mem.indexOf(u8, shown, "46% context left") != null);
        if (stop_shown) try std.testing.expect(std.mem.indexOf(u8, shown, "% context left") == null);
        if (!stop_shown and !context_shown) try std.testing.expect(std.mem.indexOf(u8, shown, "% context left") == null);
        try std.testing.expect(session_line.cells(shown, .unicode) <= width);
        try std.testing.expect(std.mem.indexOf(u8, shown, "ctrl+x") == null);
        try std.testing.expectEqual(background != 0, std.mem.indexOf(u8, shown, "& 3") != null);
        if (background != 0 and stop_shown) try std.testing.expect(std.mem.indexOf(u8, shown, try std.fmt.allocPrint(arena.allocator(), "& 3 {s} {s}", .{ dot, stop_word })) != null);
        if (background != 0 and context_shown) try std.testing.expect(std.mem.indexOf(u8, shown, try std.fmt.allocPrint(arena.allocator(), "& 3 {s} 46% context left", .{dot})) != null);
        if (background != 0 and !stop_shown and !context_shown) try std.testing.expect(std.mem.endsWith(u8, shown, "& 3 "));
        if (width >= 40) {
            const rule = self.facts.fill.char.grapheme;
            const prefix = try std.fmt.allocPrint(arena.allocator(), "{s} {s}", .{ rule, if (list_visible) "" else "‹ " });
            try std.testing.expect(std.mem.startsWith(u8, shown, try std.fmt.allocPrint(arena.allocator(), "{s}model {s} high", .{ prefix, dot })));
            const edge = widget_style.frame(caps, .horizontal, false);
            const gap = footer.readCell(@as(u16, if (list_visible) 2 else 4) + 13, 0);
            try std.testing.expectEqualStrings(edge.char.grapheme, gap.char.grapheme);
            try std.testing.expectEqualDeep(self.facts.fill, footer.readCell(0, 0));
            try std.testing.expectEqualDeep(edge.style, gap.style);
        }
        if (stop_shown) {
            try clickAt(footer, arena.allocator(), &events, 0, width - 2);
            try std.testing.expectEqual(before_stop + 1, recorder.clicked.get(.stop));
        }
    };
}

test "SUI-248 SessionChrome recovery footer drops whole controls to fit beside the background count" {
    var recorder: Recorder = .{};
    var self: Self = .init(recorder.actions());
    var bytes: [16]u8 = undefined;
    var editor: @import("DraftEditor.zig") = .init(&bytes);
    var input: @import("InputArea.zig") = .{ .composer = .{ .editor = &editor } };
    var screen: AppScreen.Session = undefined;
    screen.input = input.widget();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]bool{ true, false }) |unicode| for ([_]bool{ false, true }) |stoppable| for ([_]bool{ false, true }) |list_visible| for ([_]u64{ 0, 3 }) |background| for ([_]u16{ 26, 30, 36, 84 }) |width| {
        const caps: Caps = .{ .unicode = unicode, .width = .unicode };
        self.place(&screen, &input, .{ .caps = caps, .width = width, .recovery = sampleRecovery(.status, .normal), .details = true, .notice = chrome.Say.quiet("ctrl+r retries"), .facts = .{ .current = .{ .model = "model", .effort = .high, .background = background } }, .list_visible = list_visible, .stoppable = stoppable });
        const footer = try input.facts.draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 1 }, .cell_size = .{} });
        var text: std.Io.Writer.Allocating = .init(arena.allocator());
        for (footer.buffer) |cell| if (cell.char.width != 0) try text.writer.writeAll(cell.char.grapheme);
        const shown = text.written();
        const stop_word = if (unicode) "▪ stop" else "# stop";
        const key_room = width - @as(u16, if (list_visible) 2 else 4) - @as(u16, if (background != 0) 6 else 0);
        const stop_shown = stoppable and session_line.cells("details · ▪ stop", .unicode) + 2 <= key_room;
        try std.testing.expect(std.mem.indexOf(u8, shown, "details") != null);
        try std.testing.expectEqual(stop_shown, std.mem.indexOf(u8, shown, stop_word) != null);
        if (!stop_shown) try std.testing.expect(std.mem.indexOf(u8, shown, "stop") == null);
        try std.testing.expectEqual(background != 0, std.mem.indexOf(u8, shown, if (unicode) "& 3 · details" else "& 3 - details") != null);
        try std.testing.expect(std.mem.indexOf(u8, shown, "ctrl+r retries") == null);
        try std.testing.expect(std.mem.startsWith(u8, shown, if (list_visible) "─ " else "─ ‹ ") or !unicode);
        try std.testing.expect(session_line.cells(shown, .unicode) <= width);
    };
}

test "SessionChrome archive confirmation is one durable badge at both widths, with no empty row" {
    var recorder: Recorder = .{};
    var self: Self = .init(recorder.actions());
    var bytes: [16]u8 = undefined;
    var editor: @import("DraftEditor.zig") = .init(&bytes);
    var input: @import("InputArea.zig") = .{ .composer = .{ .editor = &editor } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var screen: AppScreen.Session = undefined;
    screen.input = input.widget();
    for ([_]u16{ 46, 99, 140 }) |width| {
        self.place(&screen, &input, .{ .caps = .{ .width = .unicode }, .width = width, .facts = .{ .current = .{ .model = "gpt-6.1-sol", .effort = .low, .context = session_line.Context.atLeft(100) }, .archive = .archived } });
        const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 30 }, .cell_size = .{} };
        const drawn = try input.widget().draw(ctx);
        try std.testing.expectEqual(@as(u16, 3), drawn.size.height);
        try std.testing.expectEqual(@as(usize, 2), drawn.children.len);
        const footer = drawn.children[1].surface;
        var text: std.Io.Writer.Allocating = .init(arena.allocator());
        for (footer.buffer) |cell| if (cell.char.width != 0) try text.writer.writeAll(cell.char.grapheme);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text.written(), "Archived"));
        try std.testing.expect(std.mem.indexOf(u8, text.written(), " · Archived") != null);
        try std.testing.expectEqualStrings("", self.state.text);
        try std.testing.expect(self.status.bar.notice == null);
    }
}

test "SessionChrome transient reply categories appear once in Footer and never in status" {
    var recorder: Recorder = .{};
    var self: Self = .init(recorder.actions());
    var bytes: [16]u8 = undefined;
    var editor: @import("DraftEditor.zig") = .init(&bytes);
    var input: @import("InputArea.zig") = .{ .composer = .{ .editor = &editor } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var screen: AppScreen.Session = undefined;
    screen.input = input.widget();
    for ([_]chrome.Say{ .quiet("Copied 3 lines"), .quiet("Configured."), .attention("Unknown command /nope"), .attention("Copy unavailable"), .quiet("Opening tool output…"), .quiet("No earlier message."), .quiet("Restored chat") }) |said| for ([_]u16{ 46, 99 }) |width| {
        const notice = try std.fmt.allocPrint(arena.allocator(), "{s}{s}", .{ said.sign(), said.words });
        self.place(&screen, &input, .{ .caps = .{ .width = .unicode }, .width = width, .facts = .{}, .notice = said });
        const drawn = try input.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 30 }, .cell_size = .{} });
        try std.testing.expectEqual(@as(u16, 3), drawn.size.height);
        try std.testing.expectEqual(@as(usize, 2), drawn.children.len);
        var text: std.Io.Writer.Allocating = .init(arena.allocator());
        for (drawn.children[1].surface.buffer) |cell| if (cell.char.width != 0) try text.writer.writeAll(cell.char.grapheme);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text.written(), notice));
        try std.testing.expectEqualStrings("", self.state.text);
    };
}

test "SessionChrome identity omits permission and archive command hints" {
    var bytes: [chrome.facts_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("model · high", (@as(Identity, .{ .current = .{ .model = "model", .effort = .high, .context = session_line.Context.atLeft(62) } })).fit(&bytes, 140, .unicode, .unicode));
    try std.testing.expectEqualStrings("Archived", (@as(Identity, .{ .archive = .archived })).fit(&bytes, 46, .unicode, .unicode));
}

test "SessionChrome footer keeps the input gutter beside the visible list" {
    var recorder: Recorder = .{};
    var self: Self = .init(recorder.actions());
    self.list_visible = true;
    self.facts.identity = .{ .current = .{ .model = "gpt-6.1-sol", .effort = .high, .context = session_line.Context.atLeft(100) } };
    self.facts.fill = widget_style.frame(.{ .unicode = true, .width = .unicode }, .horizontal, false);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const footer = try drawFooter(&self, .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 99, .height = 1 }, .cell_size = .{} });
    try std.testing.expectEqualStrings("─", footer.readCell(0, 0).char.grapheme);
    try std.testing.expectEqualStrings(" ", footer.readCell(1, 0).char.grapheme);
    try std.testing.expectEqualStrings("g", footer.readCell(2, 0).char.grapheme);
    for (footer.buffer) |cell| try std.testing.expect(!std.mem.eql(u8, cell.char.grapheme, "‹"));
}

test "SessionChrome footer identity covers list visibility context threshold and both widths" {
    for ([_]bool{ false, true }) |list_visible| for ([_]u8{ 49, 50, 51 }) |left| for ([_]u16{ 46, 140 }) |width| {
        var recorder: Recorder = .{};
        var self: Self = .init(recorder.actions());
        self.list_visible = list_visible;
        self.facts.identity = .{ .current = .{ .model = "model", .effort = .high, .context = session_line.Context.atLeft(left) } };
        self.facts.fill = widget_style.frame(.{ .unicode = true, .width = .unicode }, .horizontal, false);

        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const footer = try drawFooter(&self, .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 1 }, .cell_size = .{} });
        var text: std.Io.Writer.Allocating = .init(arena.allocator());
        for (footer.buffer) |cell| if (cell.char.width != 0) try text.writer.writeAll(cell.char.grapheme);
        const shown = trimFill(text.written());
        const prefix = if (list_visible) "─ " else "─ ‹ ";
        try std.testing.expect(std.mem.startsWith(u8, shown, try std.fmt.allocPrint(arena.allocator(), "{s}model · high", .{prefix})));
        if (left <= 50) {
            try std.testing.expect(std.mem.endsWith(u8, shown, try std.fmt.allocPrint(arena.allocator(), "{d}% context left", .{left})));
        } else {
            try std.testing.expect(std.mem.indexOf(u8, text.written(), "context") == null);
        }
        try std.testing.expect(std.mem.indexOf(u8, text.written(), "alt+i") == null);
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        defer ctx.cmds.deinit(arena.allocator());
        const info_before = recorder.clicked.get(.status_page);
        try clickAt(footer, arena.allocator(), &ctx, 0, @intCast(width - 1));
        try std.testing.expectEqual(info_before + 1, recorder.clicked.get(.status_page));
        for (footer.children) |child| {
            const action: Recorder.Action = if (child.surface.widget.eql(self.facts.model.widget())) .model else if (child.surface.widget.eql(self.facts.effort.widget())) .effort else if (child.surface.widget.eql(self.facts.back.widget())) .back else .status_page;
            for (0..child.surface.size.width) |offset| {
                const before = recorder.clicked.get(action);
                try clickAt(footer, arena.allocator(), &ctx, 0, @intCast(child.origin.col + @as(i17, @intCast(offset))));
                try std.testing.expectEqual(before + 1, recorder.clicked.get(action));
            }
        }
    };
}

test "SessionChrome footer with no facts still draws one clickable row at both list states and widths" {
    for ([_]bool{ false, true }) |list_visible| for ([_]u16{ 46, 140 }) |width| {
        var recorder: Recorder = .{};
        var self: Self = .init(recorder.actions());
        self.list_visible = list_visible;
        self.facts.identity = .{};
        self.facts.fill = widget_style.frame(.{ .unicode = true, .width = .unicode }, .horizontal, false);

        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const footer = try drawFooter(&self, .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 1 }, .cell_size = .{} });
        try std.testing.expectEqual(@as(u16, 1), footer.size.height);
        try std.testing.expectEqual(width, footer.size.width);
        var text: std.Io.Writer.Allocating = .init(arena.allocator());
        for (footer.buffer) |cell| if (cell.char.width != 0) try text.writer.writeAll(cell.char.grapheme);
        try std.testing.expect(std.mem.startsWith(u8, text.written(), if (list_visible) "─ " else "─ ‹ "));
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        defer ctx.cmds.deinit(arena.allocator());
        const info_before = recorder.clicked.get(.status_page);
        try clickAt(footer, arena.allocator(), &ctx, 0, @intCast(width - 1));
        try std.testing.expectEqual(info_before + 1, recorder.clicked.get(.status_page));
    };
}

test "Session chrome back control exists only while the shell hides the list" {
    var recorder: Recorder = .{};
    var self: Self = .init(recorder.actions());
    var bytes: [1]u8 = undefined;
    var editor: @import("DraftEditor.zig") = .init(&bytes);
    var input: @import("InputArea.zig") = .{ .composer = .{ .editor = &editor } };
    var screen: AppScreen.Session = .{ .content = undefined, .input = input.widget(), .userdata = &recorder, .on_event = Recorder.event };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    const draw: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 1 }, .cell_size = .{} };
    for ([_]bool{ true, false, true, false }) |list_visible| {
        self.place(&screen, &input, .{ .caps = .{ .width = .unicode }, .width = 80, .list_visible = list_visible, .facts = .{ .current = .{ .model = "gpt-5.5", .effort = .low, .context = session_line.Context.atLeft(100) } } });
        const row = try input.facts.draw(draw);
        if (list_visible) {
            try std.testing.expectEqualStrings("g", row.readCell(2, 0).char.grapheme);
            try std.testing.expectEqual(@as(usize, 2), row.children.len);
        } else {
            try std.testing.expectEqualStrings("g", row.readCell(4, 0).char.grapheme);
            try std.testing.expectEqualStrings("‹", row.children[0].surface.readCell(0, 0).char.grapheme);
        }
        const before = recorder.clicked.get(.back);
        const press: vaxis.Mouse = .{ .col = 2, .row = 0, .button = .left, .mods = .{}, .type = .press };
        var release = press;
        release.type = .release;
        try @import("testing/app_events.zig").mouse(&ctx, row, press);
        try @import("testing/app_events.zig").mouse(&ctx, row, release);
        try std.testing.expectEqual(before + @intFromBool(!list_visible), recorder.clicked.get(.back));
    }
}

test "SessionChrome model and effort words are independent controls beside the info background" {
    for ([_]u16{ 46, 140 }) |width| for ([_]bool{ false, true }) |list_visible| for ([_]@import("protocol.zig").SessionArchiveState{ .active, .archiving, .archived }) |archive| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var recorder: Recorder = .{};
        var self: Self = .init(recorder.actions());
        self.list_visible = list_visible;
        self.facts.identity = .{ .current = .{ .model = "gpt-6-luna", .effort = .low, .context = session_line.Context.atLeft(62) }, .archive = archive };
        const footer = try drawFooter(&self, .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 1 }, .cell_size = .{} });
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        defer ctx.cmds.deinit(arena.allocator());
        var text: std.Io.Writer.Allocating = .init(arena.allocator());
        for (footer.buffer) |cell| if (cell.char.width != 0) try text.writer.writeAll(cell.char.grapheme);
        const badge: ?[]const u8 = switch (archive) {
            .active => null,
            .archiving => " · Stopping and archiving",
            .archived => " · Archived",
        };
        if (badge) |label| try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text.written(), label));
        try std.testing.expect(std.mem.indexOf(u8, text.written(), "/unarchive") == null);
        var cells: usize = 0;
        for (footer.children) |child| if (child.surface.widget.eql(self.facts.model.widget()) or child.surface.widget.eql(self.facts.effort.widget())) {
            for (0..child.surface.size.width) |offset| {
                const col: i16 = @intCast(child.origin.col + @as(i17, @intCast(offset)));
                const action: Recorder.Action = if (child.surface.widget.eql(self.facts.model.widget())) .model else .effort;
                try std.testing.expectEqualStrings(footer.readCell(@intCast(col), 0).char.grapheme, child.surface.readCell(offset, 0).char.grapheme);
                const before = recorder.clicked.get(action);
                for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| try @import("testing/app_events.zig").mouse(&ctx, footer, .{ .row = 0, .col = col, .button = .left, .mods = .{}, .type = kind });
                try std.testing.expectEqual(before + 1, recorder.clicked.get(action));
                cells += 1;
            }
        };
        try std.testing.expectEqual(@as(usize, self.facts.model.width()) + self.facts.effort.width(), cells);
        try std.testing.expectEqual(@as(usize, 0), recorder.clicked.get(.back));
        if (!list_visible) {
            for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| try @import("testing/app_events.zig").mouse(&ctx, footer, .{ .row = 0, .col = 2, .button = .left, .mods = .{}, .type = kind });
            try std.testing.expectEqual(@as(usize, 1), recorder.clicked.get(.back));
        }
    };
}

test "SessionChrome info background preserves control order without info focus stops" {
    for ([_]u16{ 46, 140 }) |width| for ([_]bool{ false, true }) |list_visible| for ([_]bool{ false, true }) |has_effort| for ([_]u8{ 49, 51 }) |left| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var recorder: Recorder = .{};
        var self: Self = .init(recorder.actions());
        self.list_visible = list_visible;
        self.facts.identity = .{ .current = .{ .model = "model", .effort = if (has_effort) .low else null, .context = session_line.Context.atLeft(left) } };
        const footer = try drawFooter(&self, .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 1 }, .cell_size = .{} });
        const controls = [_]vxfw.Widget{ self.facts.back.widget(), self.facts.model.widget(), self.facts.effort.widget() };
        const start: usize = @intFromBool(list_visible);
        const end: usize = if (has_effort) 3 else 2;
        try std.testing.expectEqual(end - start, footer.children.len);
        for (footer.children, controls[start..end]) |child, control| {
            try std.testing.expect(child.surface.widget.eql(control));
            try std.testing.expect(!child.surface.widget.eql(self.info.widget()));
        }
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        defer ctx.cmds.deinit(arena.allocator());
        for (0..width) |column| {
            var action: Recorder.Action = .status_page;
            const col: i32 = @intCast(column);
            for (footer.children) |child| {
                if (col < child.origin.col or col >= child.origin.col + child.surface.size.width) continue;
                action = if (child.surface.widget.eql(self.facts.model.widget())) .model else if (child.surface.widget.eql(self.facts.effort.widget())) .effort else .back;
            }
            const before = recorder.clicked.get(action);
            try clickAt(footer, arena.allocator(), &ctx, 0, @intCast(column));
            try std.testing.expectEqual(before + 1, recorder.clicked.get(action));
        }
    };
}

test "SessionChrome identity chips preserve cells and clicks for every terminal width method" {
    defer vxfw.DrawContext.init(.unicode);
    const models = [_][]const u8{ "👩‍🚀X", "❤️X", "Retry 👩‍🚀 with ❤️" };
    for ([_]vaxis.gwidth.Method{ .wcwidth, .unicode, .no_zwj }) |method| for (models) |model| for ([_]bool{ false, true }) |list_visible| for (0..66) |size| {
        const width: u16 = if (size == 65) 140 else @intCast(size);
        vxfw.DrawContext.init(method);
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var recorder: Recorder = .{};
        var self: Self = .init(recorder.actions());
        placeOnly(&self, .{ .caps = .{ .width = method }, .list_visible = list_visible, .facts = .{ .current = .{ .model = model, .effort = .low, .context = session_line.Context.atLeft(62) } }, .width = width });
        const draw: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 1 }, .cell_size = .{} };
        const footer = try drawFooter(&self, draw);
        var terminal: vaxis.Screen = .{ .width = width, .height = 1, .width_method = method, .buf = try arena.allocator().alloc(vaxis.Cell, width) };
        @memset(terminal.buf, self.facts.fill);
        try footer.render(.{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = width, .height = 1, .screen = &terminal }, self.facts.model.widget());
        for (footer.buffer, terminal.buf) |expected, actual| {
            if (std.mem.eql(u8, expected.char.grapheme, self.facts.fill.char.grapheme)) continue;
            try std.testing.expectEqualStrings(expected.char.grapheme, actual.char.grapheme);
            try std.testing.expectEqual(expected.char.width, actual.char.width);
        }
        var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        defer events.cmds.deinit(arena.allocator());
        for (footer.children) |child| {
            try std.testing.expect(child.origin.col >= 0);
            try std.testing.expect(child.origin.col + child.surface.size.width <= width);
            for (child.surface.buffer, 0..) |cell, col| try std.testing.expect(col + cell.char.width <= child.surface.size.width);
            if (!child.surface.widget.eql(self.facts.model.widget()) and !child.surface.widget.eql(self.facts.effort.widget())) continue;
            for (0..child.surface.size.width) |offset| {
                const col: i16 = @intCast(child.origin.col + @as(i17, @intCast(offset)));
                const action: Recorder.Action = if (child.surface.widget.eql(self.facts.model.widget())) .model else .effort;
                const before = recorder.clicked.get(action);
                for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| try @import("testing/app_events.zig").mouse(&events, footer, .{ .row = 0, .col = col, .button = .left, .mods = .{}, .type = kind });
                try std.testing.expectEqual(before + 1, recorder.clicked.get(action));
            }
        }
        try std.testing.expectEqual(@as(usize, 0), recorder.clicked.get(.back));
    };
}

test "SessionChrome footer and new-entry chips underline on hover without acting" {
    var recorder: Recorder = .{};
    var self: Self = .init(recorder.actions());
    self.facts.identity.archive = .archived;
    self.status.key.label = "ctrl+r retries";
    self.stoppable = true;
    self.stop_text = chrome.stopChip(true);
    self.marker.label = "↓ 3 new";
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const draw_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 100, .height = 1 }, .cell_size = .{} };
    const footer = try drawFooter(&self, draw_ctx);
    try std.testing.expectEqual(@as(usize, 3), footer.children.len);
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    for ([_]*Chip{ &self.facts.back, &self.status.key, &self.status.stop, &self.marker }) |chip| {
        try chip.widget().handleEvent(&ctx, .mouse_enter);
        const hovered = try chip.widget().draw(draw_ctx);
        try std.testing.expectEqual(.single, hovered.readCell(0, 0).style.ul_style);
        try std.testing.expectEqual(vaxis.Mouse.Shape.pointer, ctx.cmds.items[ctx.cmds.items.len - 1].set_mouse_shape);
        const press: vaxis.Mouse = .{ .col = 0, .row = 0, .button = .left, .mods = .{}, .type = .press };
        try chip.widget().handleEvent(&ctx, .{ .mouse = press });
        try chip.widget().handleEvent(&ctx, .mouse_leave);
        var release = press;
        release.type = .release;
        try chip.widget().handleEvent(&ctx, .{ .mouse = release });
        const left = try chip.widget().draw(draw_ctx);
        try std.testing.expectEqual(.off, left.readCell(0, 0).style.ul_style);
    }
    for (recorder.clicked.values) |count| try std.testing.expectEqual(@as(usize, 0), count);
}

test "SessionChrome drawn field identity survives a newer model and nonbutton words do not open choices" {
    var recorder: Recorder = .{};
    var self: Self = .init(recorder.actions());
    self.list_visible = true;
    self.facts.identity = .{ .current = .{ .model = "model", .effort = .low, .context = session_line.Context.atLeft(62) } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const footer = try drawFooter(&self, .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 140, .height = 1 }, .cell_size = .{} });
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    try clickAt(footer, arena.allocator(), &ctx, 0, 8);
    try std.testing.expectEqual(@as(usize, 0), recorder.clicked.get(.model));
    try std.testing.expectEqual(@as(usize, 0), recorder.clicked.get(.effort));
    try clickAt(footer, arena.allocator(), &ctx, 0, 3);
    try std.testing.expectEqual(@as(usize, 1), recorder.clicked.get(.model));
    self.facts.identity.current.?.effort = null;
    for (footer.children) |child| if (child.surface.widget.eql(self.facts.effort.widget())) {
        try clickAt(footer, arena.allocator(), &ctx, 0, @intCast(child.origin.col));
    };
    try std.testing.expectEqual(@as(usize, 1), recorder.clicked.get(.effort));
    try std.testing.expectEqual(@as(usize, 1), recorder.clicked.get(.status_page));
}

test "SessionChrome footer text and button styling cover both widths and applied efforts" {
    const caps: Caps = .{ .width = .unicode };
    const quiet = widget_style.of(caps, .{ .colour = .quiet });
    for ([_]u16{ 140, 46 }) |width| for ([_]chrome.FooterFocus{ .input, .model, .effort }) |focus| for ([_]bool{ false, true }) |explicit| {
        var recorder: Recorder = .{};
        var self: Self = .init(recorder.actions());
        placeOnly(&self, .{ .caps = caps, .footer_focus = focus, .facts = .{ .current = .{ .model = "m", .effort = if (explicit) .low else .high, .context = session_line.Context.atLeft(62) } }, .width = width });
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const draw: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 1 }, .cell_size = .{} };
        const footer = try drawFooter(&self, draw);
        var text: std.Io.Writer.Allocating = .init(arena.allocator());
        for (footer.buffer) |cell| try text.writer.writeAll(cell.char.grapheme);
        const left = try std.fmt.allocPrint(arena.allocator(), "─ ‹ m · {s}", .{if (explicit) "low" else "high"});
        try std.testing.expectEqualStrings(left, trimFill(text.written()));
        try std.testing.expect(std.mem.indexOf(u8, text.written(), "alt+i") == null);
        var buttons: usize = 0;
        for (footer.children) |child| {
            const model = child.surface.widget.eql(self.facts.model.widget());
            const effort = child.surface.widget.eql(self.facts.effort.widget());
            if (!model and !effort) continue;
            buttons += 1;
            const cursor = if (model) focus == .model else focus == .effort;
            var underlined = quiet;
            underlined.ul_style = .single;
            try std.testing.expectEqualDeep(if (cursor) underlined else quiet, child.surface.readCell(0, 0).style);
            var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
            try child.surface.widget.handleEvent(&ctx, .mouse_enter);
            const hovered = try child.surface.widget.draw(draw);
            try std.testing.expectEqual(.single, hovered.readCell(0, 0).style.ul_style);
        }
        try std.testing.expectEqual(@as(usize, 2), buttons);
    };
}

test "SessionChrome standalone choice footer offers bounded existing pick and close actions" {
    var recorder: Recorder = .{};
    var self: Self = .init(recorder.actions());
    self.keys = chrome.footerKeys(.pick);
    self.stoppable = true;
    self.status.key.label = "ctrl+r retries";
    self.details.label = "details";
    self.facts.identity = .{ .archive = .archived };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const footer = try drawFooter(&self, .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 46, .height = 1 }, .cell_size = .{} });
    var text: std.Io.Writer.Allocating = .init(arena.allocator());
    for (footer.buffer) |cell| try text.writer.writeAll(cell.char.grapheme);
    try std.testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, text.written(), " "), "enter pick · esc close"));
    for ([_][]const u8{ "alt+i", "alt+d", "ctrl+r", "ctrl+x", "/unarchive" }) |blocked| try std.testing.expect(std.mem.indexOf(u8, text.written(), blocked) == null);
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    try clickAt(footer, arena.allocator(), &ctx, 0, 44);
    try std.testing.expectEqual(@as(usize, 1), recorder.clicked.get(.close));
    try clickAt(footer, arena.allocator(), &ctx, 0, 25);
    try std.testing.expectEqual(@as(usize, 1), recorder.clicked.get(.pick));
    try std.testing.expectEqual(@as(usize, 0), recorder.clicked.get(.status_page));
}

test "SessionChrome choice footer controls sit on the text the footer paints at every width" {
    for ([_]chrome.ChoiceState{ .pick, .retry, .edit }) |choice| for (0..47) |width| {
        var recorder: Recorder = .{};
        var self: Self = .init(recorder.actions());
        self.keys = chrome.footerKeys(choice);
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const footer = try drawFooter(&self, .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = @intCast(width), .height = 1 }, .cell_size = .{} });
        for (footer.children) |child| {
            for (0..child.surface.size.width) |col| {
                const at = child.origin.col + @as(i17, @intCast(col));
                try std.testing.expect(at >= 0 and at < footer.size.width);
                try std.testing.expectEqualStrings(footer.readCell(@intCast(at), 0).char.grapheme, child.surface.readCell(@intCast(col), 0).char.grapheme);
            }
        }
    };
}

test "SessionChrome empty chat footer preserves model effort folder at both widths" {
    for ([_]u16{ 46, 140 }) |width| for ([_]bool{ false, true }) |visible| {
        var recorder: Recorder = .{};
        var self: Self = .init(recorder.actions());
        self.list_visible = visible;
        self.keys = chrome.footerKeys(.closed);
        self.facts.identity = .{ .current = .{ .model = "gpt-6.1-sol", .effort = .low, .folder = "/home/u/code/rui", .home = "/home/u" } };
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const footer = try drawFooter(&self, .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 1 }, .cell_size = .{} });
        var text: std.ArrayList(u8) = .empty;
        for (0..width) |col| try text.appendSlice(arena.allocator(), footer.readCell(col, 0).char.grapheme);
        const trimmed = trimFill(text.items);
        try std.testing.expect(std.mem.indexOf(u8, trimmed, "gpt-6.1-sol · low") != null);
        try std.testing.expect(std.mem.endsWith(u8, trimmed, "~/code/rui"));
        try std.testing.expect(std.mem.indexOf(u8, trimmed, "reference") == null);
    };
}

test "SessionChrome footer folder yields to the whole model and effort, never squeezing them" {
    const long = "/tmp/rui-upgrade-dg0b1bqu/startup-resume-unreadable-no-credentials-implicit";
    const folder_cells = long.len + 2;
    for (40..141) |columns| for ([_]?@import("model_capability.zig").ReasoningEffort{ null, .low }) |effort| for ([_]bool{ false, true }) |visible| for ([_]@import("protocol.zig").SessionArchiveState{ .active, .archived }) |archive| {
        const width: u16 = @intCast(columns);
        var recorder: Recorder = .{};
        var self: Self = .init(recorder.actions());
        self.list_visible = visible;
        self.keys = chrome.footerKeys(.closed);
        self.facts.identity = .{ .current = .{ .model = "gpt-6-terra", .effort = effort, .folder = long, .home = "/home/u" }, .archive = archive };
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const footer = try drawFooter(&self, .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 1 }, .cell_size = .{} });
        var text: std.ArrayList(u8) = .empty;
        for (0..width) |col| try text.appendSlice(arena.allocator(), footer.readCell(col, 0).char.grapheme);
        const trimmed = trimFill(text.items);
        var bytes: [chrome.facts_bytes]u8 = undefined;
        const identity = self.facts.identity.fit(&bytes, 1 << 10, .unicode, .unicode);
        const prefix: usize = if (visible) 2 else 4;
        const identity_cells = std.unicode.utf8CountCodepoints(identity) catch unreachable;
        if (columns >= prefix + identity_cells) try std.testing.expect(std.mem.indexOf(u8, trimmed, identity) != null);
        try std.testing.expectEqual(columns >= prefix + identity_cells + 1 + folder_cells, std.mem.indexOf(u8, trimmed, long) != null);
    };
}

test "an edge control draws bold while the view it opened is shown, and plain otherwise" {
    const Found = struct {
        fn find(surface: vxfw.Surface, target: vxfw.Widget) ?vxfw.Surface {
            if (surface.widget.eql(target) and surface.size.width != 0 and surface.size.height != 0) return surface;
            for (surface.children) |child| if (find(child.surface, target)) |found| return found;
            return null;
        }
    };
    var recorder: Recorder = .{};
    var self: Self = .init(recorder.actions());
    var bytes: [16]u8 = undefined;
    var editor: @import("DraftEditor.zig") = .init(&bytes);
    var input: @import("InputArea.zig") = .{ .composer = .{ .editor = &editor } };
    var content: AppScreen.Content = .{ .shown = undefined };
    var transcript: @import("DocumentView.zig") = .{};
    content.shown = transcript.widget();
    var screen: AppScreen.Session = .{ .content = &content, .input = input.widget(), .userdata = &recorder, .on_event = Recorder.event };
    for ([_]?chrome.EdgeView{ null, .model, .effort, .tools }) |open| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        self.place(&screen, &input, .{
            .caps = .{ .unicode = true, .width = .unicode },
            .facts = .{ .current = .{ .model = "gpt-6.1-sol", .effort = .high, .background = 2 } },
            .open = open,
            .width = 100,
        });
        const frame = try screen.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 100, .height = 24 }, .cell_size = .{} });
        const chips = [_]struct { chrome.EdgeView, *Chip }{ .{ .model, &self.facts.model }, .{ .effort, &self.facts.effort }, .{ .tools, &self.tools } };
        for (chips) |entry| {
            const drawn = Found.find(frame, entry[1].widget()) orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(open == entry[0], drawn.readCell(0, 0).style.bold);
        }
    }
}
