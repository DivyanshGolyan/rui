const std = @import("std");
const Caps = @import("terminal.zig").Caps;
const vaxis = @import("vaxis");
const widget_style = @import("widget_style.zig");
const vxfw = vaxis.vxfw;
const Consent = @import("ActionConsent.zig");
const Policy = @import("session_consent.zig");
const input_choice = @import("choice_row.zig");
const Hover = @import("widgets/Hover.zig");
const lit = @import("widgets/lit.zig");
const Self = @This();

consent: *Consent,
body: vxfw.Widget,
userdata: *anyopaque,
on_decision: *const fn (*anyopaque, *vxfw.EventContext, Policy.Decision) anyerror!void,
look: Look = .{},
choice_row: ?u16 = null,
choice_column: u16 = 0,
choice_width: u16 = 0,
ready_pending: bool = false,
hover: Hover = .{},

/// What the card draws with, derived from the caps it is presented.
const Look = struct {
    caps: Caps = .{},
    style: vaxis.Style = .{},
    hover_style: vaxis.Style = .{ .ul_style = .single },
    method: vaxis.gwidth.Method = .unicode,
    /// The keyboard is on the card, so its box line is indigo like the composer's.
    lit: bool = false,

    fn of(caps: Caps, lit_: bool) Look {
        return .{
            .caps = caps,
            .lit = lit_,
            .style = widget_style.of(caps, .{}),
            .hover_style = widget_style.of(caps, .{ .background = .hover }),
            .method = caps.width,
        };
    }
};

pub fn widget(self: *Self) vxfw.Widget {
    return .{ .userdata = self, .eventHandler = event, .drawFn = draw };
}

/// Takes this frame's caps and whether the keyboard is on the input; the card's styles, width method and box line derive from them.
pub fn present(self: *Self, caps: Caps, keyboard: bool) void {
    self.look = .of(caps, keyboard);
}

/// Withdraws the request and forgets its readiness signal, so a withdrawn card never signals.
pub fn withdraw(self: *Self) void {
    self.consent.apply(.withdraw);
    self.ready_pending = false;
}

fn event(raw: *anyopaque, ctx: *vxfw.EventContext, input: vxfw.Event) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    try self.hover.handleEvent(ctx, input);
    const action: Consent.Input = switch (input) {
        .tick => {
            if (self.ready_pending) {
                try @import("TerminalEditor.zig").testChoiceReady(ctx.io);
                self.ready_pending = false;
            }
            return;
        },
        .mouse_leave => .cancel,
        .mouse => |mouse| mouse: {
            const choice: ?Policy.Choice = for (self.hover.targets, 0..) |rect, index| {
                if (rect.contains(mouse.col, mouse.row)) break if (index == 0) .allow_once else .deny;
            } else null;
            if (mouse.button == .left) switch (mouse.type) {
                .press => break :mouse .{ .press = choice },
                .release => break :mouse .{ .release = choice },
                else => {},
            };
            if (self.consent.pressed) |pressed| if (choice != pressed.choice) break :mouse .cancel;
            return;
        },
        else => return,
    };
    ctx.consumeEvent();
    try self.take(ctx, action, false);
}

pub fn take(self: *Self, ctx: *vxfw.EventContext, input: Consent.Input, pasted: bool) !void {
    const before = self.consent.highlight;
    if (self.consent.handle(input, pasted)) |decision| {
        ctx.redraw = true;
        try self.on_decision(self.userdata, ctx, decision);
    } else if (self.consent.highlight != before) ctx.redraw = true;
}

fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *Self = @ptrCast(@alignCast(raw));
    return self.drawInput(ctx, null);
}

pub fn drawInput(self: *Self, ctx: vxfw.DrawContext, composer: ?vxfw.Widget) std.mem.Allocator.Error!vxfw.Surface {
    const size = ctx.max.size();
    self.choice_row = null;
    self.hover.targets = &.{};
    if (size.width == 0 or size.height == 0) return .empty(self.widget());
    const draft = if (composer) |widget_| try widget_.draw(ctx.withConstraints(.{}, .{ .width = size.width, .height = @min(size.height, @import("draft_layout.zig").cap(size.height) + 2) })) else null;
    const input_height: u16 = if (draft) |drawn| drawn.size.height else @min(@import("draft_layout.zig").min_rule_height, size.height);
    // The choices close the composer's box under the same rule the composer follows, so the footer's edge matches, and
    // the body and choices start where the composer's text does: past the side line and one cell of ground.
    const Composer = @import("Composer.zig");
    const boxed = Composer.edged(size.width, @min(@import("draft_layout.zig").min_rule_height, size.height));
    const rule: u16 = @intFromBool(draft == null and boxed);
    const body_height = size.height - input_height;
    self.choice_column = if (boxed) Composer.box_side else 0;
    self.choice_width = size.width - 2 * self.choice_column;
    var surface = try vxfw.Surface.init(ctx.cell_arena, self.widget(), size);
    @memset(surface.buffer, .{ .style = self.look.style });
    var screen: vaxis.Screen = .{ .width = size.width, .height = size.height, .width_method = self.look.method, .buf = surface.buffer };
    const window: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = size.width, .height = size.height, .screen = &screen };
    const children = try ctx.arena.alloc(vxfw.SubSurface, @intFromBool(body_height != 0) + @as(usize, @intFromBool(draft != null)));
    var count: usize = 0;
    if (body_height != 0) {
        children[count] = .{ .origin = .{ .col = self.choice_column, .row = 0 }, .surface = try self.body.draw(ctx.withConstraints(.{}, .{ .width = self.choice_width, .height = body_height })) };
        count += 1;
    }
    if (draft) |drawn| {
        children[count] = .{ .origin = .{ .col = 0, .row = body_height }, .surface = drawn };
    } else {
        // The choices sit in the composer's closed box, which spans the card's full rows below the body.
        if (rule != 0) @import("card_box.zig").box(.{
            .widget = self.widget(),
            .size = .{ .width = size.width, .height = input_height },
            .buffer = surface.buffer[@as(usize, body_height) * size.width ..][0 .. @as(usize, input_height) * size.width],
            .children = &.{},
        }, self.look.caps, self.look.lit);
        self.choice_row = size.height - 1 - rule;
        const labels: [2][]const u8 = .{ "Allow once", "Deny" };
        const targets = try ctx.arena.alloc(Hover.Rect, 2);
        const end = self.choice_column + self.choice_width;
        for (targets, input_choice.spans(labels, self.choice_column)) |*target, span| {
            const col = @min(span.col, end);
            target.* = .{ .row = self.choice_row.?, .col = col, .width = @min(span.width, end - col) };
        }
        self.hover.targets = targets;
        const controls: [2]lit.Control = .{
            .{ .cursor = self.consent.highlight == .allow_once, .hovered = self.hover.contains(targets[0]) },
            .{ .cursor = self.consent.highlight == .deny, .hovered = self.hover.contains(targets[1]) },
        };
        const choices = input_choice.segments(labels, controls, self.look.style, self.look.hover_style);
        _ = window.child(.{ .x_off = self.choice_column, .width = self.choice_width, .y_off = self.choice_row.?, .height = 1 }).print(&choices, .{ .wrap = .none });
        if (self.consent.draw()) self.ready_pending = true;
    }
    surface.children = children;
    return surface;
}

test "PermissionCard decides the drawn request at tiny sizes and ignores pasted keys" {
    const Owner = struct {
        decision: ?Policy.Decision = null,
        fn decide(raw: *anyopaque, _: *vxfw.EventContext, decision: Policy.Decision) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.decision = decision;
        }
    };
    var owner: Owner = .{};
    var consent: Consent = .{};
    const body: vxfw.Text = .{ .text = "$ zig build test\nsecond line\nthird line" };
    var card: Self = .{ .consent = &consent, .body = body.widget(), .userdata = &owner, .on_decision = Owner.decide };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty, .redraw = false };
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 40, .height = 5 }, .cell_size = .{} };
    consent.apply(.{ .adopt = 41 });
    _ = try card.widget().draw(ctx);
    consent.apply(.{ .adopt = 52 });
    try card.take(&events, .enter, false);
    try std.testing.expectEqual(null, owner.decision);
    for ([_]vxfw.Size{ .{ .width = 0, .height = 1 }, .{ .width = 1, .height = 0 }, .{ .width = 1, .height = 1 }, .{ .width = 40, .height = 5 } }) |size| {
        const surface = try card.widget().draw(ctx.withConstraints(.{}, .{ .width = size.width, .height = size.height }));
        try std.testing.expect(surface.size.width <= size.width and surface.size.height <= size.height);
        try std.testing.expectEqual(@as(?u64, 52), consent.request);
    }
    _ = try card.widget().draw(ctx);
    events.consume_event = false;
    try card.widget().handleEvent(&events, .{ .key_press = .{ .codepoint = vaxis.Key.enter } });
    try std.testing.expect(!events.consume_event);
    for ([_]Consent.Input{ .enter, .left, .right, .other, .cancel }) |input| {
        try card.take(&events, input, true);
        try std.testing.expectEqual(null, owner.decision);
    }
    _ = try card.widget().draw(ctx.withConstraints(.{}, .{ .width = 1, .height = 1 }));
    try card.take(&events, .right, false);
    try card.take(&events, .enter, false);
    try std.testing.expectEqual(Policy.Decision{ .action = 52, .choice = .deny }, owner.decision.?);
    owner.decision = null;
    consent.apply(.{ .adopt = 63 });
    const shown = try card.widget().draw(ctx);
    try std.testing.expectEqualStrings("╭", shown.readCell(0, 2).char.grapheme);
    try std.testing.expectEqualStrings("│", shown.readCell(0, 3).char.grapheme);
    try std.testing.expectEqualStrings("╯", shown.readCell(39, 4).char.grapheme);
    try std.testing.expect(!shown.readCell(3, 3).style.reverse);
    try std.testing.expectEqual(vaxis.Style.Underline.single, shown.readCell(3, 3).style.ul_style);
    try std.testing.expect(!shown.readCell(17, 3).style.reverse);
    try std.testing.expectEqual(vaxis.Style.Underline.off, shown.readCell(17, 3).style.ul_style);
    const click: vaxis.Mouse = .{ .col = 0, .row = 3, .button = .left, .type = .press, .mods = .{} };
    try card.widget().handleEvent(&events, .{ .mouse = click });
    try std.testing.expectEqual(null, owner.decision);
    var deny = click;
    deny.col = 17;
    try card.widget().handleEvent(&events, .{ .mouse = deny });
    try std.testing.expectEqual(null, owner.decision);
    try card.widget().handleEvent(&events, .mouse_leave);
    deny.type = .release;
    try card.widget().handleEvent(&events, .{ .mouse = deny });
    try std.testing.expectEqual(null, owner.decision);
    deny.type = .press;
    try card.widget().handleEvent(&events, .{ .mouse = deny });
    consent.apply(.{ .adopt = 74 });
    _ = try card.widget().draw(ctx);
    deny.type = .release;
    try card.widget().handleEvent(&events, .{ .mouse = deny });
    try std.testing.expectEqual(null, owner.decision);
    consent.apply(.{ .adopt = 63 });
    _ = try card.widget().draw(ctx);
    deny.type = .press;
    try card.widget().handleEvent(&events, .{ .mouse = deny });
    deny.type = .release;
    try card.widget().handleEvent(&events, .{ .mouse = deny });
    try std.testing.expectEqual(Policy.Decision{ .action = 63, .choice = .deny }, owner.decision.?);
}

test "PermissionCard takes no choice from a key handed inside a paste, across request replacement" {
    const Owner = struct {
        decision: ?Policy.Decision = null,
        fn decide(raw: *anyopaque, _: *vxfw.EventContext, decision: Policy.Decision) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.decision = decision;
        }
    };
    var owner: Owner = .{};
    var consent: Consent = .{};
    const text: vxfw.Text = .{ .text = "Kept draft" };
    var card: Self = .{ .consent = &consent, .body = text.widget(), .userdata = &owner, .on_decision = Owner.decide };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 40, .height = 5 }, .cell_size = .{} };
    consent.apply(.{ .adopt = 17 });
    _ = try card.widget().draw(ctx);
    try card.take(&events, .enter, true);
    consent.apply(.withdraw);
    consent.apply(.{ .adopt = 29 });
    _ = try card.widget().draw(ctx);
    try card.take(&events, .enter, true);
    try std.testing.expectEqual(null, owner.decision);
    try card.take(&events, .enter, false);
    try std.testing.expectEqual(@as(?Policy.Decision, .{ .action = 29, .choice = .allow_once }), owner.decision);
}

test "PermissionCard hover is quieter than the choice selection and changes neither consent nor focus" {
    const Owner = struct {
        decision: ?Policy.Decision = null,
        fn decide(raw: *anyopaque, _: *vxfw.EventContext, decision: Policy.Decision) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.decision = decision;
        }
    };
    var owner: Owner = .{};
    var consent: Consent = .{};
    const text: vxfw.Text = .{ .text = "Run tests" };
    var card: Self = .{ .consent = &consent, .body = text.widget(), .userdata = &owner, .on_decision = Owner.decide };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 40, .height = 5 }, .cell_size = .{} };
    consent.apply(.{ .adopt = 41 });
    _ = try card.widget().draw(ctx);
    for ([_]Policy.Choice{ .deny, .allow_once }) |choice| {
        card.present(.{ .depth = .none }, true);
        consent.highlight = if (choice == .deny) .allow_once else .deny;
        const before = consent.highlight;
        const col: u16 = if (choice == .deny) 17 else 3;
        try card.widget().handleEvent(&events, .mouse_enter);
        try card.widget().handleEvent(&events, .{ .mouse = .{ .col = @intCast(col), .row = 3, .button = .none, .type = .motion, .mods = .{} } });
        const hovered = try card.widget().draw(ctx);
        try std.testing.expect(!hovered.readCell(col, 3).style.reverse);
        try std.testing.expectEqual(vaxis.Style.Underline.single, hovered.readCell(col, 3).style.ul_style);
        try std.testing.expectEqual(card.look.style.fg, hovered.readCell(col, 3).style.fg);
        try std.testing.expect(!hovered.readCell(if (choice == .deny) 3 else 17, 3).style.reverse);
        try std.testing.expectEqual(vaxis.Style.Underline.single, hovered.readCell(if (choice == .deny) 3 else 17, 3).style.ul_style);
        card.present(.{ .depth = .direct }, true);
        const coloured = try card.widget().draw(ctx);
        try std.testing.expect(card.look.hover_style.bg != .default);
        try std.testing.expectEqual(card.look.hover_style.bg, coloured.readCell(col, 3).style.bg);
        consent.highlight = if (choice == .deny) .deny else .allow_once;
        const both = try card.widget().draw(ctx);
        try std.testing.expect(!both.readCell(col, 3).style.reverse);
        try std.testing.expectEqual(vaxis.Style.Underline.single, both.readCell(col, 3).style.ul_style);
        try std.testing.expectEqual(card.look.hover_style.bg, both.readCell(col, 3).style.bg);
        consent.highlight = before;
        try std.testing.expect(card.hover.pointing);
        try std.testing.expectEqual(before, consent.highlight);
        try std.testing.expectEqual(Policy.Row.selector, consent.row);
        try std.testing.expectEqual(null, owner.decision);
        for (events.cmds.items) |command| try std.testing.expect(command != .request_focus);
        try card.widget().handleEvent(&events, .mouse_leave);
        const left = try card.widget().draw(ctx);
        try std.testing.expect(!left.readCell(col, 3).style.reverse);
        try std.testing.expectEqual(card.look.style.bg, left.readCell(col, 3).style.bg);
        try std.testing.expect(!card.hover.pointing);
    }
    try card.widget().handleEvent(&events, .{ .mouse = .{ .col = 14, .row = 3, .button = .none, .type = .motion, .mods = .{} } });
    try std.testing.expect(!card.hover.pointing);
    _ = try card.widget().draw(ctx.withConstraints(.{}, .{ .width = 1, .height = 1 }));
    try card.widget().handleEvent(&events, .{ .mouse = .{ .col = 17, .row = 0, .button = .none, .type = .motion, .mods = .{} } });
    try std.testing.expect(!card.hover.pointing);
    _ = try card.widget().draw(ctx);
    for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| try card.widget().handleEvent(&events, .{ .mouse = .{ .col = 17, .row = 3, .button = .left, .type = kind, .mods = .{} } });
    try std.testing.expectEqual(@as(?Policy.Decision, .{ .action = 41, .choice = .deny }), owner.decision);
}

fn expectSui235Colour(depth: Caps.Depth, actual: vaxis.Color, night_rgb: [3]u8) !void {
    switch (depth) {
        .none => try std.testing.expectEqual(vaxis.Color.default, actual),
        .indexed => try std.testing.expect(std.meta.activeTag(actual) == .index),
        .direct => try std.testing.expectEqualDeep(vaxis.Color{ .rgb = night_rgb }, actual),
    }
}

/// Drains the ready pipe without blocking; returns how many signals it held.
/// The card's box: rows 2 to 4 of a 40-by-5 card, as `card_box.box` draws it.
fn expectBox(surface: vxfw.Surface, caps: Caps, keyboard: bool) !void {
    const frame = widget_style.frame;
    try std.testing.expectEqualDeep(frame(caps, .top_left, keyboard), surface.readCell(0, 2));
    try std.testing.expectEqualDeep(frame(caps, .horizontal, keyboard), surface.readCell(20, 2));
    try std.testing.expectEqualDeep(frame(caps, .top_right, keyboard), surface.readCell(39, 2));
    try std.testing.expectEqualDeep(frame(caps, .vertical, keyboard), surface.readCell(0, 3));
    try std.testing.expectEqualDeep(frame(caps, .vertical, keyboard), surface.readCell(39, 3));
    try std.testing.expectEqualDeep(frame(caps, .bottom_left, keyboard), surface.readCell(0, 4));
    try std.testing.expectEqualDeep(frame(caps, .horizontal, keyboard), surface.readCell(20, 4));
    try std.testing.expectEqualDeep(frame(caps, .bottom_right, keyboard), surface.readCell(39, 4));
}

fn readySignals(fd: std.posix.fd_t) !usize {
    var poll_fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
    if ((try std.posix.poll(&poll_fds, 0)) == 0) return 0;
    var buf: [8]u8 = undefined;
    const count = try std.posix.read(fd, &buf);
    for (buf[0..count]) |byte| try std.testing.expectEqual(@as(u8, 'x'), byte);
    return count;
}

test "SUI-236 a permission card draws its box with its caps' styles and signals readiness once per shown choice, never after it is withdrawn" {
    const RuntimeHint = struct {
        extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    };
    const Owner = struct {
        fn decide(_: *anyopaque, _: *vxfw.EventContext, _: Policy.Decision) !void {}
    };
    var fds: [2]std.posix.fd_t = undefined;
    if (std.c.pipe(&fds) != 0) return error.TestPipeFailed;
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);
    var fd_text: [16:0]u8 = undefined;
    const digits = try std.fmt.bufPrint(&fd_text, "{d}", .{fds[1]});
    fd_text[digits.len] = 0;
    if (RuntimeHint.setenv("RUI_TEST_ACTION_READY_FD", &fd_text, 1) != 0) return error.TestEnvFailed;
    defer _ = RuntimeHint.unsetenv("RUI_TEST_ACTION_READY_FD");

    var owner: u8 = 0;
    for ([_]Caps.Depth{ .none, .indexed, .direct }) |depth| for ([_]bool{ true, false }) |unicode| for ([_]bool{ false, true }) |keyboard| {
        const caps: Caps = .{ .unicode = unicode, .width = .unicode, .depth = depth };
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var consent: Consent = .{};
        const body: vxfw.Text = .{ .text = "$ zig build test" };
        var card: Self = .{ .consent = &consent, .body = body.widget(), .userdata = &owner, .on_decision = Owner.decide };
        card.present(caps, keyboard);
        var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty, .redraw = false };
        const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 40, .height = 5 }, .cell_size = .{} };

        // A shown choice draws in its caps' styles and signals readiness once, however often it ticks.
        consent.apply(.{ .adopt = 41 });
        const shown = try card.widget().draw(ctx);
        // The choices sit in the composer's closed box: rounded corners and both sides, indigo while the keyboard is on it.
        try expectBox(shown, caps, keyboard);
        if (!keyboard) try expectSui235Colour(depth, shown.readCell(0, 2).style.fg, .{ 75, 83, 117 });
        if (depth == .none) {
            try std.testing.expect(!shown.readCell(3, 3).style.reverse);
            try std.testing.expectEqual(vaxis.Style.Underline.single, shown.readCell(3, 3).style.ul_style);
        } else {
            try expectSui235Colour(depth, shown.readCell(3, 3).style.bg, .{ 27, 33, 54 });
        }
        try expectSui235Colour(depth, shown.readCell(17, 3).style.fg, .{ 221, 213, 195 });
        try card.widget().handleEvent(&events, .tick);
        try std.testing.expectEqual(@as(usize, 1), try readySignals(fds[0]));
        try card.widget().handleEvent(&events, .tick);
        try std.testing.expectEqual(@as(usize, 0), try readySignals(fds[0]));

        // A withdrawn choice draws its row still, and never signals a readiness it had not yet delivered.
        consent.apply(.{ .adopt = 42 });
        _ = try card.widget().draw(ctx);
        card.withdraw();
        try std.testing.expectEqual(@as(?u64, null), consent.request);
        const withdrawn = try card.widget().draw(ctx);
        try expectBox(withdrawn, caps, keyboard);
        try card.widget().handleEvent(&events, .tick);
        try std.testing.expectEqual(@as(usize, 0), try readySignals(fds[0]));
    };
}
