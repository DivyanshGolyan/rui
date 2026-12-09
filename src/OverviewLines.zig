const std = @import("std");
const Caps = @import("terminal.zig").Caps;
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const overview_view = @import("overview_view.zig");
const widget_style = @import("widget_style.zig");
const Hover = @import("widgets/Hover.zig");

pub const Header = struct {
    drawn: bool = false,
    state: *const overview_view.State,
    caps: Caps = .{},
    pub fn widget(self: *Header) vxfw.Widget {
        return .{ .userdata = self, .drawFn = draw };
    }

    fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *Header = @ptrCast(@alignCast(raw));
        const width = ctx.max.width orelse 0;
        const lines = try overview_view.headerSegments(ctx.arena, self.state, width, self.caps);
        const spans = try widget_style.segments(ctx.arena, self.caps, lines, null);
        const text: vxfw.RichText = .{ .text = spans, .softwrap = false, .width_basis = .parent };
        var surface = try text.draw(ctx.withConstraints(.{ .width = width }, ctx.max));
        self.drawn = width > 0 and surface.size.height > 0 and lines.len > 0;
        surface.widget = self.widget();
        return surface;
    }
};

/// A row drawn as an edge of the sidebar card: its blank ground becomes the box's line, indigo while `lit`.
pub const Edge = struct { lit: bool };

/// Draws row `row` of a drawn surface tree as a card edge, in every buffer that covers it.
fn edgeRow(surface: vxfw.Surface, row: i32, caps: Caps, edge: Edge) void {
    if (row < 0 or row >= surface.size.height) return;
    if (surface.buffer.len != 0) @import("card_box.zig").edge(surface, @intCast(row), caps, edge.lit);
    for (surface.children) |child| edgeRow(child.surface, row - child.origin.row, caps, edge);
}

pub const SessionControls = struct {
    state: *const overview_view.State,
    caps: Caps = .{},
    /// Set while the tabs are the sidebar card's top edge.
    edge: ?Edge = null,
    /// Set while the search box has the keyboard: the terminal's own cursor marks where typing goes.
    caret: bool = false,
    userdata: *anyopaque,
    on_click: *const fn (*anyopaque, *vxfw.EventContext, overview_view.Click) anyerror!void,
    on_pointer: ?@import("GroupedList.zig").Pointer = null,
    row: @import("GroupedList.zig") = .{},

    pub fn widget(self: *SessionControls) vxfw.Widget {
        return .{ .userdata = self, .drawFn = draw, .eventHandler = event };
    }

    /// Sets how the next frame draws the tabs: the terminal's capabilities, and whether they are the list card's top edge.
    pub fn present(self: *SessionControls, caps: Caps, edge: ?Edge, caret: bool) void {
        self.caps = caps;
        self.edge = edge;
        self.caret = caret;
    }

    fn event(raw: *anyopaque, ctx: *vxfw.EventContext, value: vxfw.Event) !void {
        const self: *SessionControls = @ptrCast(@alignCast(raw));
        if (value == .mouse and (value.mouse.button == .wheel_up or value.mouse.button == .wheel_down)) return;
        try self.row.widget().handleEvent(ctx, value);
    }

    fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *SessionControls = @ptrCast(@alignCast(raw));
        const GroupedList = @import("GroupedList.zig");
        const width = @import("widgets/RowInset.zig").contentWidth(ctx.max.width.?);
        const line = try overview_view.controls(ctx.arena, self.state, width, self.caps);
        const regions = try ctx.arena.alloc(GroupedList.Region, line.regions.len);
        for (line.regions, regions) |region, *target| target.* = .{ .start = region.start, .end = region.end, .target = region.target };
        const field = overview_view.searchField(self.state);
        var caret: ?u16 = null;
        const rows = try ctx.arena.create([]const GroupedList.Row);
        if (field) |typed| {
            // The query is edited by the chat box's editor and shown the same way: scrolled to keep the caret in view.
            const Panel = @import("widgets/Panel.zig");
            const text = try Panel.displayText(ctx.arena, typed.query, self.caps.unicode);
            const before = (try Panel.displayText(ctx.arena, typed.query[0..typed.cursor], self.caps.unicode)).len;
            const shown = @import("widgets/cell_line.zig").viewport(ctx, text, before, width -| 2, .grapheme);
            caret = shown.caret;
            const query = try overview_view.searchFieldSegments(ctx.arena, shown.text, typed.query.len == 0, width, self.caps);
            rows.* = try ctx.arena.dupe(GroupedList.Row, &.{ .{ .segments = line.segments, .regions = regions }, .{ .segments = query } });
        } else {
            rows.* = try ctx.arena.dupe(GroupedList.Row, &.{ .{ .segments = line.segments, .regions = regions }, .{ .segments = &.{} } });
        }
        self.row.present(.{
            .rows = .of(rows),
            .caps = self.caps,
            .on_press = .{ .userdata = self.userdata, .pressed = self.on_click },
            .on_pointer = self.on_pointer,
        });
        var surface = try self.row.widget().draw(ctx.withConstraints(.{}, .{ .width = ctx.max.width.?, .height = @min(2, ctx.max.height.?) }));
        surface.widget = self.widget();
        if (self.edge) |edge| edgeRow(surface, 0, self.caps, edge);
        if (self.caret) if (caret) |column| if (surface.size.height > 1) {
            surface.cursor = .{ .row = 1, .col = @import("widgets/RowInset.zig").left + 1 + column, .shape = .block_blink };
        };
        return surface;
    }
};

fn cells(arena: std.mem.Allocator, surface: vxfw.Surface, row: u16) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    for (0..surface.size.width) |column| try text.appendSlice(arena, surface.readCell(@intCast(column), row).char.grapheme);
    return text.items;
}

const Clicks = struct {
    got: ?overview_view.Click = null,
    fn take(raw: *anyopaque, _: *vxfw.EventContext, click: overview_view.Click) anyerror!void {
        const self: *Clicks = @ptrCast(@alignCast(raw));
        self.got = click;
    }
};

test "overview header draws no counts view name or Host-stopped band" {
    var state: overview_view.State = undefined;
    const storage: *overview_view.Storage = try .create(std.testing.allocator);
    defer storage.destroy(std.testing.allocator);
    state.init(storage, .{ .home = "/h" });
    var header: Header = .{ .state = &state };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 50, .height = 6 }, .cell_size = .{} };
    const plain = try header.widget().draw(ctx);
    try std.testing.expectEqual(@as(u16, 0), plain.size.height);
    state.archive = .archived;
    try overview_view.testPolling(&state, state.now_ms, .{ .instance = @splat(1), .started_at = 1, .slots = 2, .slots_in_use = 0 });
    _ = try overview_view.step(&state, .{ .list = .failed });
    const stopped = try header.widget().draw(ctx);
    try std.testing.expectEqual(@as(u16, 0), stopped.size.height);
}

pub const Settings = struct {
    pub const Props = struct {
        selected: bool = false,
        memory: ?overview_view.Memory = null,
        available: ?@import("upgrade_status.zig").Version = null,
        run: ?@import("upgrade_status.zig").Run = null,
        caps: Caps = .{},
        /// Set while Settings is the sidebar card's bottom edge: one row, the card's line instead of a rule above it.
        edge: ?Edge = null,
    };

    props: Props = .{},
    settings_target: ?Hover.Rect = null,
    update_target: ?Hover.Rect = null,
    update_identity: @import("upgrade_status.zig").Target = .{ .available = null, .run = null },
    hover: Hover = .{},
    size: vxfw.Size = .{ .width = 0, .height = 0 },
    userdata: *anyopaque,
    on_click: *const fn (*anyopaque, *vxfw.EventContext, overview_view.Click) anyerror!void,

    pub fn present(self: *Settings, props: Props) void {
        self.props = props;
    }

    pub fn widget(self: *Settings) vxfw.Widget {
        return .{ .userdata = self, .eventHandler = event, .drawFn = draw };
    }

    pub fn activate(raw: *anyopaque, ctx: *vxfw.EventContext) !void {
        const self: *Settings = @ptrCast(@alignCast(raw));
        try self.on_click(self.userdata, ctx, .settings);
        ctx.consumeAndRedraw();
    }

    fn event(raw: *anyopaque, ctx: *vxfw.EventContext, input: vxfw.Event) anyerror!void {
        const self: *Settings = @ptrCast(@alignCast(raw));
        try self.hover.handleEvent(ctx, input);
        if (input != .mouse) return;
        const mouse = input.mouse;
        if (mouse.button != .left or mouse.mods.alt or mouse.type != .press or mouse.col < 0 or mouse.col >= self.size.width) return;
        const is_settings = if (self.settings_target) |target| target.contains(mouse.col, mouse.row) else false;
        const is_update = if (self.update_target) |target| target.contains(mouse.col, mouse.row) else false;
        const click: overview_view.Click = if (is_settings) .settings else if (is_update) .{ .update = self.update_identity } else return;
        try self.on_click(self.userdata, ctx, click);
        ctx.consumeAndRedraw();
    }

    fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *Settings = @ptrCast(@alignCast(raw));
        const size = ctx.max.size();
        const word_row: u16 = if (self.props.edge != null) 0 else 1;
        const height = @min(word_row + 1, size.height);
        self.size = .{ .width = size.width, .height = height };
        self.settings_target = null;
        self.update_target = null;
        self.update_identity = .{ .available = self.props.available, .run = self.props.run };
        const target: Hover.Rect = .{ .row = word_row, .col = @min(5, size.width), .width = @min(13, size.width -| 2) -| @min(5, size.width) };
        const surface = try vxfw.Surface.init(ctx.cell_arena, self.widget(), self.size);
        @memset(surface.buffer, .{ .style = widget_style.of(self.props.caps, .{ .colour = .quiet }) });
        self.hover.targets = &.{};
        if (height == 0 or size.width == 0) return surface;
        if (word_row == 1) for (0..size.width) |column| surface.writeCell(@intCast(column), 0, widget_style.line(self.props.caps, .horizontal));
        if (height <= word_row) return surface;
        const line = surface.buffer[@as(usize, word_row) * size.width ..][0..size.width];
        self.settings_target = target;
        const lit = @import("widgets/lit.zig");
        const ground: overview_view.Background = switch (lit.row(.{ .live = .{ .cursor = if (self.props.selected) .enter else .none, .hovered = self.hover.contains(target) } })) {
            .plain => .ground,
            .cursor => .selection,
            .hover => .hover,
            .kept => .bar,
        };
        const row_style = widget_style.of(self.props.caps, .{});
        const word_style = widget_style.of(self.props.caps, .{ .background = ground });
        @memset(line, .{ .style = row_style });
        try @import("widgets/RowInset.zig").draw(ctx, surface, word_row, &.{ .{ .text = "   ", .style = row_style }, .{ .text = "Settings", .style = word_style } }, row_style);
        for (0..size.width) |col| {
            if (!target.contains(@intCast(col), word_row)) line[col].style = row_style;
        }
        for (@as(usize, @intCast(target.col))..@as(usize, @intCast(target.col)) + target.width) |col| line[col].style = word_style;
        self.hover.targets = try ctx.arena.dupe(Hover.Rect, &.{target});
        const status = @import("upgrade_status.zig");
        var buffer: [status.max_line_bytes]u8 = undefined;
        const update = status.control(@import("build_identity.zig").version(), self.props.available, self.props.run, &buffer, if (self.props.caps.unicode) .unicode else .ascii);
        const busy = if (self.props.run) |run| run.going() else false;
        const show_update = update.tone != .quiet or busy;
        const text = if (show_update)
            if (update.tone == .warning) "Update failed" else update.text
        else
            try @import("memory_text.zig").sidebar(ctx.arena, self.props.memory, size.width -| 15);
        const text_width = @import("display_text.zig").width(text, .terminal);
        if (text_width > 0 and text_width + 15 <= size.width) {
            const start: u16 = size.width - @as(u16, @intCast(text_width)) - 1;
            const style = widget_style.of(self.props.caps, .{ .colour = if (!show_update) .quiet else switch (update.tone) {
                .quiet => .quiet,
                .link => .ink,
                .warning => .attention,
            } });
            const stable = try ctx.arena.dupe(u8, text);
            const label: vxfw.RichText = .{ .text = &.{.{ .text = stable, .style = style }}, .softwrap = false, .width_basis = .parent };
            const drawn = try label.draw(ctx.withConstraints(.{}, .{ .width = @intCast(text_width), .height = 1 }));
            @memcpy(line[start..][0..text_width], drawn.buffer[0..text_width]);
            if (show_update and update.enabled) {
                const hit: Hover.Rect = .{ .row = word_row, .col = start, .width = @intCast(text_width) };
                self.update_target = hit;
                self.hover.targets = try ctx.arena.dupe(Hover.Rect, &.{ target, hit });
            }
        }
        if (self.props.edge) |edge| @import("card_box.zig").edge(surface, 0, self.props.caps, edge.lit);
        return surface;
    }
};

fn sui45TabsGeometry() !void {
    var state: overview_view.State = undefined;
    const storage: *overview_view.Storage = try .create(std.testing.allocator);
    defer storage.destroy(std.testing.allocator);
    state.init(storage, .{ .home = "/h" });
    for ([_]bool{ false, true }) |sidebar| for ([_]bool{ false, true }) |unicode| for ([_]overview_view.ArchiveFilter{ .active, .archived }) |filter| for (0..29) |raw_width| for ([_]u16{ 0, 1, 2, 3, 4 }) |height| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const width: u16 = switch (raw_width) {
            25 => 46,
            26 => 140,
            27 => 40,
            28 => 41,
            else => @intCast(raw_width),
        };
        state.conversing = if (sidebar) "aaaaaa".* else null;
        state.archive = filter;
        var clicks: Clicks = .{};
        var controls: SessionControls = .{ .state = &state, .caps = .{ .unicode = unicode }, .userdata = &clicks, .on_click = Clicks.take };
        const draw: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = height }, .cell_size = .{} };
        _ = try controls.widget().draw(draw.withConstraints(.{}, .{ .width = 140, .height = 1 }));
        const shown = try controls.widget().draw(draw);
        var screen: vaxis.Screen = try .init(arena.allocator(), .{ .cols = width, .rows = height, .x_pixel = 0, .y_pixel = 0 });
        const window: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = width, .height = height, .screen = &screen };
        try shown.render(window, controls.widget());
        // Beside a chat, or under 41 columns, the buttons keep their icons alone; otherwise each word follows its icon.
        const worded = !sidebar and width >= 41;
        const new_col: ?usize = if (worded) width - 8 else if (width >= 26) width - 4 else null;
        const search_col: ?usize = if (worded) width - 19 else if (width >= 29) width - 7 else null;
        if (height >= 1) for (0..width) |col| {
            const chat_end = @min(10, width -| 3);
            const archive_end = @min(20, width -| 3);
            const expected: []const u8 = if (col >= 5 and col < chat_end)
                (if (chat_end < 10 and col + 1 == chat_end) (if (unicode) "…" else ".") else "Chats"[col - 5 ..][0..1])
            else if (col >= 12 and col < archive_end)
                (if (archive_end < 20 and col + 1 == archive_end) (if (unicode) "…" else ".") else "Archived"[col - 12 ..][0..1])
            else if (search_col == col)
                (if (unicode) "⌕" else "S")
            else if (worded and col >= search_col.? + 2 and col < search_col.? + 8)
                "Search"[col - search_col.? - 2 ..][0..1]
            else if (new_col == col)
                (if (unicode) "✚" else "+")
            else if (worded and col >= new_col.? + 2 and col < new_col.? + 5)
                "New"[col - new_col.? - 2 ..][0..1]
            else
                " ";
            try std.testing.expectEqualStrings(expected, screen.readCell(@intCast(col), 0).?.char.grapheme);
        };
        if (height >= 2) for (0..width) |col| try std.testing.expectEqualStrings(" ", screen.readCell(@intCast(col), 1).?.char.grapheme);
        var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        if (height >= 2) {
            clicks.got = null;
            try controls.widget().handleEvent(&events, .{ .mouse = .{ .col = 5, .row = 1, .button = .left, .type = .press, .mods = .{} } });
            try std.testing.expectEqual(null, clicks.got);
        }
        for (0..141) |col| {
            clicks.got = null;
            events.consume_event = false;
            try controls.widget().handleEvent(&events, .{ .mouse = .{ .col = @intCast(col), .row = 0, .button = .left, .type = .press, .mods = .{} } });
            const expected: ?overview_view.Click = if (height < 1 or col >= width) null else if (col >= 5 and col < @min(10, width -| 3)) .sessions else if (col >= 12 and col < @min(20, width -| 3)) .archived else if (search_col != null and col >= search_col.? and col < search_col.? + (if (worded) @as(usize, 8) else 1)) .search else if (new_col != null and col >= new_col.? and col < new_col.? + (if (worded) @as(usize, 5) else 1)) .new_session else null;
            try std.testing.expectEqual(expected, clicks.got);
        }
    };
}

pub fn sui4BottomControls() !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const status = @import("upgrade_status.zig");
    const runs = [_]?status.Run{ null, .checking, .cancelling, .{ .installing = .{ .found = .{ .host = .none } } }, .{ .ended = .{ .how = .{ .failed = .download }, .outcome = .unchanged } }, .{ .ended = .{ .how = .{ .upgraded = .{ .version = .{ .schema = 76, .patch = 0 }, .restarted = true } }, .outcome = .compatible } } };
    for (runs) |run| for ([_]?status.Version{ null, .{ .schema = 76, .patch = 0 } }) |available| for ([_]Caps{ .{}, .{ .unicode = false }, .{ .depth = .none }, .{ .background = .{ 255, 255, 255 } }, .{ .unicode = false, .background = .{ 255, 255, 255 } } }) |caps| for ([_]bool{ false, true }) |selected| for ([_]u16{ 0, 1, 8, 9, 10, 12, 13, 14, 15, 16, 17, 20, 21, 22, 23, 24, 25, 26, 28, 29, 30, 31, 34, 35, 36, 37, 44, 45, 46, 140 }) |width| for ([_]u16{ 0, 1, 2, 3, 4 }) |height| {
        defer _ = arena.reset(.retain_capacity);
        var clicks: Clicks = .{};
        var settings: Settings = .{ .props = .{ .selected = selected, .caps = caps, .run = run, .available = available, .memory = .{ .rui = 38 * overview_view.mib, .tools = 120 * overview_view.mib } }, .userdata = &clicks, .on_click = Clicks.take };
        const frame = try settings.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = height }, .cell_size = .{} });
        try std.testing.expectEqual(@min(height, 2), frame.size.height);
        if (width > 0 and height > 0) for (0..width) |column| {
            const rule = frame.readCell(@intCast(column), 0);
            try std.testing.expectEqualStrings(if (caps.unicode) "─" else "-", rule.char.grapheme);
            try std.testing.expectEqual(widget_style.line(caps, .horizontal).style, rule.style);
        };
        const busy = if (run) |active| active.going() else false;
        const failed = if (run) |active| active == .ended and active.ended.how == .failed else false;
        const done = if (run) |active| active == .ended and active.ended.how == .upgraded else false;
        const wording = if (busy) (if (caps.unicode) "Updating…" else "Updating...") else if (failed) "Update failed" else if (!done and available != null) "Update to 0.76.0" else "38 MB";
        const label_width = @import("display_text.zig").width(wording, .terminal);
        if (height >= 2 and width >= label_width + 15) {
            const row = try cells(arena.allocator(), frame, 1);
            try std.testing.expect(std.mem.endsWith(u8, row, try std.fmt.allocPrint(arena.allocator(), "{s} ", .{wording})));
            try std.testing.expect(std.mem.indexOf(u8, row, "rui") == null);
            const colour: overview_view.Colour = if (failed) .attention else if (!busy and !done and available != null) .ink else .quiet;
            try std.testing.expectEqual(widget_style.of(caps, .{ .colour = colour, .background = .ground }), frame.readCell(@intCast(width - label_width - 1), 1).style);
        }
        const expected_target: ?Hover.Rect = if (height >= 2 and width >= label_width + 15 and (failed or (!busy and !done and available != null))) .{ .row = 1, .col = @intCast(width - label_width - 1), .width = @intCast(label_width) } else null;
        try std.testing.expectEqual(expected_target, settings.update_target);
        const identity: status.Target = .{ .available = available, .run = run };
        settings.present(.{ .selected = selected, .caps = caps, .available = .{ .schema = 77, .patch = 0 }, .run = .checking, .memory = settings.props.memory });
        var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        for (0..height + 1) |row| for (0..width + 1) |column| {
            clicks.got = null;
            try settings.widget().handleEvent(&events, .{ .mouse = .{ .col = @intCast(column), .row = @intCast(row), .button = .left, .type = .press, .mods = .{} } });
            const expected: ?overview_view.Click = if (row == 1 and height > 1 and column >= 5 and column < @min(13, width -| 2)) .settings else if (expected_target) |target| (if (target.contains(@intCast(column), @intCast(row))) .{ .update = identity } else null) else null;
            try std.testing.expectEqual(expected, clicks.got);
        };
    };
}

test "SUI-195 the settings line uses the inputs it was last given, all of them at once" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var clicks: Clicks = .{};
    var settings: Settings = .{ .userdata = &clicks, .on_click = Clicks.take };
    const draw_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 40, .height = 2 }, .cell_size = .{} };
    const caps: Caps = .{ .depth = .direct };

    settings.present(.{ .selected = true, .caps = caps, .memory = .{ .rui = 38 * overview_view.mib, .tools = 120 * overview_view.mib } });
    var frame = try settings.widget().draw(draw_ctx);
    try std.testing.expect(std.mem.indexOf(u8, try cells(arena.allocator(), frame, 1), "38 MB") != null);
    const selected_style = frame.readCell(5, 1).style;
    settings.present(.{ .caps = caps });
    frame = try settings.widget().draw(draw_ctx);
    try std.testing.expect(std.mem.indexOf(u8, try cells(arena.allocator(), frame, 1), "MB") == null);
    try std.testing.expect(!std.meta.eql(selected_style, frame.readCell(5, 1).style));
    settings.present(.{ .caps = caps, .available = .{ .schema = 77, .patch = 0 } });
    frame = try settings.widget().draw(draw_ctx);
    try std.testing.expect(settings.update_target != null);
    settings.present(.{ .caps = caps });
    frame = try settings.widget().draw(draw_ctx);
    try std.testing.expect(settings.update_target == null);
}

pub fn sui4WordBounds() !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]u16{ 8, 12, 15, 46, 140 }) |width| {
        var clicks: Clicks = .{};
        var settings: Settings = .{ .props = .{ .memory = .{ .rui = 38 * overview_view.mib, .tools = 120 * overview_view.mib } }, .userdata = &clicks, .on_click = Clicks.take };
        const draw_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 2 }, .cell_size = .{} };
        var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        _ = try settings.widget().draw(draw_ctx);
        for (0..width) |column| {
            const inside = column >= 5 and column < @min(13, width -| 2);
            try settings.widget().handleEvent(&events, .{ .mouse = .{ .col = @intCast(column), .row = 1, .button = .none, .type = .motion, .mods = .{} } });
            const frame = try settings.widget().draw(draw_ctx);
            try std.testing.expectEqual(inside, settings.hover.pointing);
            for (0..width) |painted| {
                const shaded = painted >= 5 and painted < @min(13, width -| 2) and inside;
                const expected = widget_style.of(settings.props.caps, .{ .background = if (shaded) .hover else .ground }).bg;
                try std.testing.expectEqual(expected, frame.readCell(@intCast(painted), 1).style.bg);
            }
            for (0..2) |_| {
                clicks.got = null;
                try settings.widget().handleEvent(&events, .{ .mouse = .{ .col = @intCast(column), .row = 1, .button = .left, .type = .press, .mods = .{} } });
                try std.testing.expectEqual(@as(?overview_view.Click, if (inside) .settings else null), clicks.got);
            }
        }
    }
}

test "Session pin alternate gestures never activate New Session or Settings" {
    var state: overview_view.State = undefined;
    const storage: *overview_view.Storage = try .create(std.testing.allocator);
    defer storage.destroy(std.testing.allocator);
    state.init(storage, .{ .home = "/h" });
    var clicks: Clicks = .{};
    var new_session: SessionControls = .{ .state = &state, .userdata = &clicks, .on_click = Clicks.take };
    var settings: Settings = .{ .userdata = &clicks, .on_click = Clicks.take };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const draw_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 40, .height = 2 }, .cell_size = .{} };
    _ = try new_session.widget().draw(draw_ctx);
    _ = try settings.widget().draw(draw_ctx);
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    defer events.cmds.deinit(events.alloc);
    for ([_]vaxis.Mouse{
        .{ .col = 3, .row = 0, .button = .right, .type = .press, .mods = .{} },
        .{ .col = 3, .row = 0, .button = .left, .type = .press, .mods = .{ .alt = true } },
    }) |mouse| {
        try new_session.widget().handleEvent(&events, .{ .mouse = mouse });
        var second = mouse;
        second.row = 1;
        try settings.widget().handleEvent(&events, .{ .mouse = second });
        try std.testing.expectEqual(null, clicks.got);
    }
    for (events.cmds.items) |cmd| switch (cmd) {
        .set_mouse_shape => {},
        else => return error.TestUnexpectedCommand,
    };
}

fn sui45TabsTint() !void {
    var state: overview_view.State = undefined;
    const storage: *overview_view.Storage = try .create(std.testing.allocator);
    defer storage.destroy(std.testing.allocator);
    state.init(storage, .{ .home = "/h" });
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var clicks: Clicks = .{};
    var controls: SessionControls = .{ .state = &state, .userdata = &clicks, .on_click = Clicks.take };
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    for ([_]u16{ 46, 140 }) |width| for ([_]overview_view.ArchiveFilter{ .active, .archived }) |filter| for ([_]overview_view.Selection{ .sessions, .archived, .new_session, .settings }) |focus| for ([_]i16{ 4, 5, 9, 10, 11, 12, 19, 20, 30, -20, -19, -12, -11, -9, -8, -4, -3 }) |offset| {
        const pointer: i16 = if (offset < 0) @as(i16, @intCast(width)) + offset else offset;
        // The full list shows each icon with its word: "⌕ Search" at width - 19, "✚ New" at width - 8.
        const new_col = width - 8;
        const search_col = width - 19;
        const draw: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 2 }, .cell_size = .{} };
        state.archive = filter;
        state.cursor.selected = focus;
        _ = try controls.widget().draw(draw);
        try controls.widget().handleEvent(&events, .{ .mouse = .{ .col = pointer, .row = 0, .button = .none, .type = .motion, .mods = .{} } });
        const shown = try controls.widget().draw(draw);
        var screen: vaxis.Screen = try .init(arena.allocator(), .{ .cols = width, .rows = 2, .x_pixel = 0, .y_pixel = 0 });
        const window: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = width, .height = 2, .screen = &screen };
        try shown.render(window, controls.widget());
        for (0..width) |column| {
            const chat = column >= 5 and column < 10;
            const archived = column >= 12 and column < 20;
            const new = column >= new_col and column < new_col + 5;
            const search = column >= search_col and column < search_col + 8;
            const cursor = switch (focus) {
                .sessions => chat,
                .archived => archived,
                .new_session => new and column != new_col + 1,
                else => false,
            };
            const hovered = (chat and pointer >= 5 and pointer < 10) or (archived and pointer >= 12 and pointer < 20) or (new and pointer >= new_col and pointer < new_col + 5) or (search and pointer >= search_col and pointer < search_col + 8);
            const ground: overview_view.Background = if (hovered) .hover else .ground;
            const cell = screen.readCell(@intCast(column), 0).?.style;
            try std.testing.expectEqual(widget_style.of(.{}, .{ .background = ground }).bg, cell.bg);
            try std.testing.expectEqual(if (cursor) vaxis.Style.Underline.single else .off, cell.ul_style);
        }
        try std.testing.expectEqual(filter == .active, screen.readCell(5, 0).?.style.bold);
        try std.testing.expectEqual(filter == .archived, screen.readCell(15, 0).?.style.bold);
        try std.testing.expect(screen.readCell(new_col, 0).?.style.bold);
        try std.testing.expect(!screen.readCell(new_col + 2, 0).?.style.bold);
        try std.testing.expectEqual(focus, state.cursor.selected);
        try std.testing.expectEqual(filter, state.archive);
    };
}

test "SUI-45 chat tabs paint and accept only their visible cells" {
    const cases = [_]*const fn () anyerror!void{
        sui45TabsGeometry,
        sui45TabsTint,
    };
    for (cases) |case| try case();
}
