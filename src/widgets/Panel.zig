const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const fixedRange = @import("List.zig").fixedRange;
const Self = @This();
const Chord = @import("Chord.zig");
const Hover = @import("Hover.zig");
const key_list_step = @import("key_list_step.zig");
const panel_cursor = @import("panel_cursor.zig");
const cell_line = vxfw.cell_line;
const RowInset = @import("RowInset.zig");
const Rule = @import("Rule.zig");
const lit = @import("lit.zig");
const glyphs = @import("glyphs.zig");

pub const value_column: u16 = 19;

pub fn valueEnd(width: u16) u16 {
    return RowInset.bounds(width).end;
}

pub fn valueWidth(width: u16) u16 {
    return valueEnd(width) -| value_column;
}

pub const Field = struct {
    label: []const u8,
    value: []const u8,
    toggle: ?bool = null,
    tail: ?[]const u8 = null,
    right: ?[]const u8 = null,
    right_attention: bool = false,
    selectable: bool = true,
    visible: bool = true,
    reserve: u16 = 0,
    quiet: bool = false,

    fn valueText(self: Field) []const u8 {
        const enabled = self.toggle orelse return self.value;
        return if (enabled) "on" else "off";
    }
};
pub const Current = union(enum) {
    one: ?usize,
    each: []const bool,

    pub fn has(self: Current, at: usize) bool {
        return switch (self) {
            .one => |current| current == at,
            .each => |checked| at < checked.len and checked[at],
        };
    }
};
pub const List = struct {
    labels: []const []const u8,
    current: Current,
    drawn: ?[]const Target = null,
};
pub const Cursor = panel_cursor.State(List);
pub const CustomChoice = struct {
    field: usize,
    widget: vxfw.Widget,
    draw_with_value: ?*const fn (*anyopaque, vxfw.DrawContext, u16) std.mem.Allocator.Error!Drawn = null,
    reset_draw: ?*const fn (*anyopaque) void = null,
    height: u16 = 8,

    pub const Drawn = struct { rows: vxfw.Surface, value: ?vxfw.Surface = null };

    fn draw(self: CustomChoice, ctx: vxfw.DrawContext, input_width: u16) std.mem.Allocator.Error!Drawn {
        if (self.draw_with_value) |both| return both(self.widget.userdata, ctx, input_width);
        return .{ .rows = try self.widget.draw(ctx) };
    }
};
const Target = struct { row: u16, start: u16, end: u16, index: usize, toggle: ?bool = null };

pub const Style = struct {
    ground: vaxis.Style = .{},
    selection: vaxis.Style = .{ .reverse = true },
    hover: vaxis.Style = .{ .ul_style = .single },
    title: vaxis.Style = .{ .bold = true },
    quiet: vaxis.Style = .{},
    rule: ?vaxis.Cell = null,

    fn of(self: Style, which: lit.Look) vaxis.Style {
        return switch (which) {
            .plain, .kept => self.ground,
            .cursor => self.selection,
            .hover => self.hover,
        };
    }
};

pub const Footer = struct {
    pub const Place = struct { row: u16 = 0, col: u16 = 3 };
    places: []const Place,
    height: u16,
};

pub const Props = struct {
    title: []const u8 = "",
    subtitle: ?[]const u8 = null,
    title_widget: ?vxfw.Widget = null,
    show_title: bool = true,
    centered_heading: bool = false,
    field_value_column: u16 = value_column,
    top_rule: bool = true,
    bottom_gap: bool = false,
    unicode: bool = true,
    action_gap: u16 = 0,
    footer: ?Footer = null,
    stacked_actions: bool = false,
    idle_actions: u8 = 0,
    apart_last_action: bool = false,
    overlay_choices: bool = false,
    choice_divider: ?usize = null,
    reserve_rows: u16 = 0,
    status: ?[]const u8 = null,
    status_spans: []const vaxis.Segment = &.{},
    status_gap: u16 = 1,
    min_status_height: u16 = 1,
    fields: []const Field = &.{},
    actions: []const []const u8 = &.{},
    custom_choice: ?CustomChoice = null,
    userdata: ?*anyopaque = null,
    on_activate: ?*const fn (*anyopaque, *vxfw.EventContext, usize) anyerror!void = null,
    on_pick: ?*const fn (*anyopaque, *vxfw.EventContext, usize, usize) anyerror!void = null,
    style: Style = .{},
};

props: Props = .{},
body: struct { top: u16 = 2, height: u16 = 0 } = .{},
custom_origin: u16 = 0,
custom_height: u16 = 0,
cursor: Cursor = .{},
scroll: usize = 0,
targets: []const Target = &.{},
hover: Hover = .{},
status_height: u16 = 1,

pub fn present(self: *Self, props: Props) void {
    self.props = props;
    self.cursor.fit(self.cursorRows());
}

pub fn retireFrame(self: *Self) void {
    if (self.props.custom_choice) |choice| if (choice.reset_draw) |reset| reset(choice.widget.userdata);
    self.targets = &.{};
    self.body = .{};
    self.custom_origin = 0;
    self.custom_height = 0;
    if (self.cursor.choice) |*choice| choice.list.drawn = null;
}

pub fn select(self: *Self, index: usize) void {
    self.cursor.select(self.cursorRows(), index);
}

pub fn place(self: *Self, index: usize) void {
    self.cursor.place(index);
}

pub fn selectedIndex(self: *const Self) usize {
    return self.cursor.selected;
}

pub fn choosing(self: *const Self) bool {
    return self.cursor.choice != null;
}

pub fn listCursor(self: *const Self, field: usize) ?usize {
    const choice = self.cursor.choice orelse return null;
    return if (choice.field == field) choice.selected else null;
}

fn focusTargets(self: *const Self) []const Target {
    return if (self.cursor.choice) |choice| choice.list.drawn orelse &.{} else self.targets;
}

pub fn cursorShown(self: *const Self) bool {
    const at = self.cursor.current();
    for (self.focusTargets()) |target| if (target.index == at) return true;
    return false;
}

pub fn style(self: *const Self) Style {
    return self.props.style;
}

pub fn widget(self: *Self) vxfw.Widget {
    return .{ .userdata = self, .eventHandler = event, .drawFn = draw };
}

pub fn openChoice(self: *Self, labels: []const []const u8, current: ?usize) void {
    const checked = if (current) |at| if (at < labels.len) current else null else null;
    self.openWith(labels, .{ .one = checked }, checked orelse 0);
}

pub fn openChecklist(self: *Self, labels: []const []const u8, checked: []const bool) void {
    self.openWith(labels, .{ .each = checked }, 0);
}

fn openWith(self: *Self, labels: []const []const u8, current: Current, selected: usize) void {
    self.cursor.open(self.cursorRows(), .{ .labels = labels, .current = current }, selected);
}

pub fn selectChoice(self: *Self, index: usize) void {
    self.cursor.point(index);
}

pub fn closeChoice(self: *Self) void {
    self.cursor.close();
}

fn selectable(self: *const Self, at: usize) bool {
    if (at >= self.props.fields.len + self.props.actions.len) return false;
    if (at >= self.props.fields.len) return !self.actionIdle(at - self.props.fields.len);
    return self.props.fields[at].selectable and self.props.fields[at].visible;
}

fn actionIdle(self: *const Self, at: usize) bool {
    return at < 8 and self.props.idle_actions & (@as(u8, 1) << @intCast(at)) != 0;
}

const Rows = struct {
    panel: *const Self,

    pub fn count(self: Rows) usize {
        return self.panel.props.fields.len + self.panel.props.actions.len;
    }

    pub fn fields(self: Rows) usize {
        return self.panel.props.fields.len;
    }

    pub fn selectable(self: Rows, at: usize) bool {
        return self.panel.selectable(at);
    }
};

fn cursorRows(self: *const Self) Rows {
    return .{ .panel = self };
}

fn run(self: *Self, ctx: *vxfw.EventContext, activation: Cursor.Activation) !void {
    switch (activation) {
        .none => {},
        .pick => |pick| if (self.props.on_pick) |callback| try callback(self.props.userdata.?, ctx, pick.field, pick.value),
        .activate => |at| if (self.props.on_activate) |callback| try callback(self.props.userdata.?, ctx, at),
    }
}

pub fn takesKey(key: vaxis.Key) bool {
    return key.matches(vaxis.Key.up, .{}) or key.matches(vaxis.Key.down, .{}) or key.matches(vaxis.Key.enter, .{});
}

pub fn choiceEvent(self: *Self, ctx: *vxfw.EventContext, input: vxfw.Event, field: usize) !void {
    try self.eventFor(ctx, input, field);
}

fn event(raw: *anyopaque, ctx: *vxfw.EventContext, input: vxfw.Event) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    try self.eventFor(ctx, input, null);
}

pub fn traverse(self: *Self, ctx: *vxfw.EventContext, reverse: bool, comptime nextTarget: anytype) !void {
    self.cursor.fitChoice(self.cursorRows());
    const targets = self.focusTargets();
    const order = try ctx.alloc.alloc(usize, targets.len);
    defer ctx.alloc.free(order);
    var count: usize = 0;
    for (targets) |target| {
        if (!self.choosing() and !self.selectable(target.index)) continue;
        if (target.end <= target.start) continue;
        if (std.mem.indexOfScalar(usize, order[0..count], target.index) != null) continue;
        order[count] = target.index;
        count += 1;
    }
    if (nextTarget(usize, order[0..count], self.cursor.current(), reverse)) |next| self.cursor.land(next);
    ctx.consumeAndRedraw();
}

fn eventFor(self: *Self, ctx: *vxfw.EventContext, input: vxfw.Event, only: ?usize) !void {
    if (self.props.custom_choice) |choice| {
        try self.hover.handleEvent(ctx, .mouse_leave);
        if (input == .key_press and input.key_press.matches(vaxis.Key.escape, .{})) return;
        var local = input;
        if (local == .mouse) {
            if (local.mouse.row < self.custom_origin or local.mouse.row >= self.custom_origin + self.custom_height) return;
            local.mouse.row -= @intCast(self.custom_origin);
        }
        try choice.widget.handleEvent(ctx, local);
        return;
    }
    self.cursor.fitChoice(self.cursorRows());
    switch (input) {
        .key_press => |key| {
            if (key.matches(vaxis.Key.up, .{})) {
                self.cursor.move(self.cursorRows(), false, only);
            } else if (key.matches(vaxis.Key.down, .{})) {
                self.cursor.move(self.cursorRows(), true, only);
            } else if (key.matches(vaxis.Key.enter, .{})) {
                try self.run(ctx, self.cursor.activate(self.cursorRows(), only));
            } else return;
            ctx.consumeAndRedraw();
        },
        .mouse => |mouse| try self.hover.route(ctx, mouse, Pointer{ .panel = self, .only = only }, Pointer.hit, Pointer.dispatch),
        .mouse_leave => try self.hover.handleEvent(ctx, input),
        else => {},
    }
}

const Pointer = struct {
    panel: *Self,
    only: ?usize,

    fn at(targets: []const Target, mouse: vaxis.Mouse) ?usize {
        for (targets) |target| {
            if (mouse.row == target.row and mouse.col >= target.start and mouse.col < target.end) return target.index;
        }
        return null;
    }

    fn hit(self: Pointer, mouse: vaxis.Mouse) ?Cursor.Hit {
        if (self.panel.cursor.choice) |choice| {
            if (at(choice.list.drawn orelse &.{}, mouse)) |index| return .{ .choice = index };
        }
        if (at(self.panel.targets, mouse)) |index| return .{ .row = index };
        return null;
    }

    fn dispatch(self: Pointer, ctx: *vxfw.EventContext, mouse: vaxis.Mouse, target: ?Cursor.Hit) !void {
        const panel = self.panel;
        if (@import("pointer.zig").wheelDown(mouse.button)) |down| {
            panel.cursor.move(panel.cursorRows(), down, self.only);
        } else if (mouse.button == .left and mouse.type == .press) {
            if (target) |pressed| {
                try panel.run(ctx, panel.cursor.press(panel.cursorRows(), pressed, self.only));
            } else {
                const choice = panel.cursor.choice orelse return;
                if (!panel.props.overlay_choices or choice.list.drawn == null) return;
                panel.closeChoice();
            }
        } else return;
        ctx.consumeAndRedraw();
    }
};

fn statusRows(self: *const Self) usize {
    if (self.props.status == null and self.props.status_spans.len == 0) return 0;
    return self.props.status_gap + @as(usize, self.status_height);
}

fn rowOf(self: *const Self, field: usize) usize {
    var row: usize = 0;
    for (self.props.fields[0..@min(field, self.props.fields.len)]) |before| row += @intFromBool(before.visible);
    if (field >= self.props.fields.len and self.props.stacked_actions) row += field - self.props.fields.len;
    if (self.cursor.choice) |choice| if (field > choice.field and !self.props.overlay_choices) {
        row += choice.list.labels.len;
    };
    if (field >= self.props.fields.len) row += self.statusRows();
    if (self.props.custom_choice) |choice| if (field > choice.field) {
        row += self.custom_height;
    };
    if (field >= self.props.fields.len) row += self.props.action_gap;
    return row;
}

fn activeRow(self: *const Self) usize {
    if (self.props.custom_choice) |choice| return self.rowOf(choice.field) + @as(usize, if (choice.draw_with_value == null) 1 else 0);
    if (self.cursor.choice) |choice| return self.rowOf(choice.field) + 1 + self.choiceOffset(choice.selected);
    return self.rowOf(@min(self.cursor.selected, (self.props.fields.len + self.props.actions.len) -| 1));
}

fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *Self = @ptrCast(@alignCast(raw));
    self.retireFrame();
    self.cursor.fit(self.cursorRows());
    const room = ctx.max.size();
    const available: vxfw.Size = .{ .width = @intCast(@min(room.width, @max(ctx.min.width, try self.naturalWidth(ctx)))), .height = room.height };
    const title_row: u16 = @intFromBool(self.props.top_rule);
    const base_header: u16 = title_row + @as(u16, @intFromBool(self.props.show_title));
    const bottom_padding: u16 = @intFromBool(self.props.bottom_gap and available.height > 3);
    var subtitle_surface: ?vxfw.Surface = null;
    if (self.props.subtitle) |text| if (available.width > 3 and available.height > base_header + 2 + bottom_padding) {
        const subtitle = try ctx.arena.create(vxfw.Text);
        subtitle.* = .{ .text = text, .style = self.props.style.quiet, .width_basis = .parent, .text_align = if (self.props.centered_heading) .center else .left };
        subtitle_surface = try subtitle.draw(ctx.withConstraints(.{}, .{ .width = available.width - if (self.props.centered_heading) @as(u16, 2) else 3, .height = available.height - base_header - 2 - bottom_padding }));
    };
    const header: u16 = base_header + if (subtitle_surface) |surface| surface.size.height + 1 else @as(u16, 0);
    const available_body = available.height -| header -| bottom_padding;
    const footer = if (self.props.footer) |bar| if (available_body > bar.height) bar else null else null;
    const bar_height = if (footer) |bar| bar.height else 0;
    var custom: ?CustomChoice.Drawn = null;
    if (self.props.custom_choice) |choice| {
        if (available.width > 0 and available_body > bar_height and self.props.fields[choice.field].visible) {
            const list_height = @min(choice.height, available_body - bar_height - 1);
            const input_width = valueEnd(available.width) -| self.props.field_value_column;
            custom = try choice.draw(ctx.withConstraints(.{}, .{ .width = available.width, .height = list_height }), input_width);
            self.custom_height = custom.?.rows.size.height;
        }
    }
    var status_surface: ?vxfw.Surface = null;
    self.status_height = 1;
    if (self.statusRows() != 0 and valueEnd(available.width) > 3) {
        const area = ctx.withConstraints(.{}, .{ .width = valueEnd(available.width) - 3, .height = @max(1, available_body) });
        if (self.props.status_spans.len != 0) {
            const status: vxfw.RichText = .{ .text = self.props.status_spans, .base_style = self.props.style.ground, .width_basis = .parent };
            status_surface = try status.draw(area);
        } else {
            const status = try ctx.arena.create(vxfw.Text);
            status.* = .{ .text = try displayText(ctx.arena, self.props.status.?, self.props.unicode), .style = self.props.style.quiet, .width_basis = .parent };
            status_surface = try status.draw(area);
        }
        self.status_height = @max(self.props.min_status_height, status_surface.?.size.height);
    }
    var visible_fields: usize = 0;
    for (self.props.fields) |field| visible_fields += @intFromBool(field.visible);
    var rows = visible_fields + self.custom_height + self.statusRows();
    if (self.props.actions.len > 0) {
        rows += self.props.action_gap;
        if (footer == null) rows += if (self.props.stacked_actions) self.props.actions.len else 1;
    }
    if (self.cursor.choice) |choice| rows = if (self.props.overlay_choices) @max(rows, self.rowOf(choice.field) + 2 + self.choiceOffset(choice.list.labels.len)) else rows + choice.list.labels.len;
    var size = available;
    size.height = @intCast(@min(available.height, @max(ctx.min.height, header + @max(rows + bar_height, self.props.reserve_rows) + bottom_padding)));
    self.body = .{ .top = header, .height = size.height -| header -| bottom_padding -| bar_height };
    var surface = try vxfw.Surface.init(ctx.cell_arena, self.widget(), size);
    @memset(surface.buffer, .{ .style = self.props.style.ground });
    if (size.width == 0 or size.height == 0) {
        self.body.height = 0;
        return surface;
    }
    if (self.props.top_rule) for (0..size.width) |col| surface.writeCell(@intCast(col), 0, self.props.style.rule orelse @import("Rule.zig").cell(self.props.unicode, .horizontal, .{}));
    var children: std.array_list.Managed(vxfw.SubSurface) = .init(ctx.arena);
    if (self.props.show_title and size.height > title_row) {
        const title = try displayText(ctx.arena, self.props.title, self.props.unicode);
        const title_col: u16 = if (self.props.centered_heading) @intCast(@max(1, (size.width -| @as(u16, @intCast(@min(ctx.stringWidth(title), size.width)))) / 2)) else 1;
        _ = paint(ctx, surface, title, title_col, title_row, self.props.style.title);
        if (self.props.title_widget) |title_widget| if (size.width > 1) {
            try children.append(.{ .origin = .{ .row = title_row, .col = 1 }, .surface = try title_widget.draw(ctx.withConstraints(.{}, .{ .width = size.width - 1, .height = 1 })) });
        };
    }
    if (subtitle_surface) |surface_| try children.append(.{ .origin = .{ .row = base_header, .col = if (self.props.centered_heading) 1 else 3 }, .surface = surface_ });
    const body_height = self.body.height;
    if (body_height == 0) {
        surface.children = children.items;
        return surface;
    }
    const active = self.activeRow();
    if (active < self.scroll) self.scroll = active;
    const active_end = if (self.props.custom_choice) |choice| self.rowOf(choice.field) + self.custom_height else active;
    if (active_end >= self.scroll + body_height) self.scroll = active_end - body_height + 1;
    self.scroll = @min(self.scroll, rows -| body_height);
    var targets: std.array_list.Managed(Target) = .init(ctx.arena);
    for (self.props.fields, 0..) |field, index| {
        if (!field.visible) continue;
        if (self.visible(self.rowOf(index))) |row| {
            const live = self.props.custom_choice == null and self.cursor.choice == null and field.selectable;
            const cell_style = if (live) self.look(self.cursor.selected == index, .{ .row = row, .width = size.width }) else self.look(null, .{ .row = row, .width = size.width });
            fillRow(surface, row, cell_style);
            const label_end = paintTo(ctx, surface, try displayText(ctx.arena, field.label, self.props.unicode), 3, row, if (field.quiet) quietOn(self.props.style.quiet, cell_style) else cell_style, @min(self.props.field_value_column, RowInset.bounds(size.width).end));
            const value = if (custom) |drawn| if (self.props.custom_choice.?.field == index) drawn.value else null else null;
            try self.drawFieldValue(ctx, &surface, index, row, label_end, self.props.field_value_column, cell_style, value, &children, &targets);
        }
    }
    if (self.props.custom_choice) |choice| if (self.custom_height > 0) {
        if (self.visible(self.rowOf(choice.field) + 1)) |row| {
            self.custom_origin = row;
            try children.append(.{ .origin = .{ .row = row, .col = 0 }, .surface = custom.?.rows });
        }
    };
    {
        var col: u16 = @min(3, size.width);
        for (self.props.actions, 0..) |action, at| {
            const row = if (footer) |bar| blk: {
                col = @min(bar.places[at].col, size.width);
                break :blk header + body_height + bar.places[at].row;
            } else self.visible(self.rowOf(self.props.fields.len + at)) orelse continue;
            if (footer == null and self.props.stacked_actions) col = @min(3, size.width);
            if (self.props.apart_last_action and !self.props.stacked_actions and at + 1 == self.props.actions.len) {
                const own: u16 = @intCast(@min(try displayWidth(ctx, action, self.props.unicode), size.width));
                col = @max(col, size.width -| RowInset.right -| own);
            }
            const start = col;
            const selected = self.cursor.choice == null and self.props.custom_choice == null and self.cursor.selected == self.props.fields.len + at;
            const displayed = try displayText(ctx.arena, action, self.props.unicode);
            if (self.actionIdle(at)) {
                col = paint(ctx, surface, displayed, col, row, quietOn(self.props.style.quiet, self.props.style.ground));
            } else {
                const end = paint(ctx, surface, displayed, col, row, self.props.style.ground);
                const rect: Hover.Rect = .{ .row = row, .col = start, .width = end - start };
                col = paint(ctx, surface, displayed, start, row, if (self.props.custom_choice == null and self.cursor.choice == null) self.controlLook(selected, rect) else self.props.style.ground);
                if (col > start) try targets.append(.{ .row = row, .start = start, .end = col, .index = self.props.fields.len + at });
            }
            col = @intCast(@min(@as(u32, col) + 5, size.width));
        }
    }
    if (status_surface) |status| {
        const top = self.rowOf(self.props.fields.len) - self.props.action_gap - self.status_height;
        for (0..status.size.height) |line_at| {
            const row = self.visible(top + line_at) orelse continue;
            for (0..@min(status.size.width, size.width -| 3)) |col| surface.writeCell(@intCast(3 + col), @intCast(row), status.readCell(@intCast(col), @intCast(line_at)));
        }
    }
    var ordinary = targets.items.len;
    if (self.cursor.choice) |*choice| {
        if (self.props.overlay_choices) {
            targets.clearRetainingCapacity();
            ordinary = 0;
            try self.drawFloatingList(ctx, surface, choice.*, &targets);
        } else {
            for (choice.list.labels, 0..) |label, at| {
                const row = self.visible(self.rowOf(choice.field) + 1 + at) orelse continue;
                const cell_style = self.look(at == choice.selected, .{ .row = row, .width = size.width });
                fillRow(surface, row, cell_style);
                self.drawMark(ctx, surface, choice.list.current.has(at), 5, row, cell_style, RowInset.bounds(size.width).end);
                _ = paintTo(ctx, surface, try displayText(ctx.arena, label, self.props.unicode), 7, row, cell_style, RowInset.bounds(size.width).end);
                try targets.append(.{ .row = row, .start = 0, .end = size.width, .index = at });
            }
        }
        choice.list.drawn = targets.items[ordinary..];
    }
    self.targets = targets.items[0..ordinary];
    surface.children = children.items;
    return surface;
}

fn choiceOffset(self: *const Self, index: usize) usize {
    return index + @as(usize, @intFromBool(index >= (self.props.choice_divider orelse return index)));
}

fn drawFloatingList(self: *Self, ctx: vxfw.DrawContext, surface: vxfw.Surface, choice: Cursor.Open, targets: *std.array_list.Managed(Target)) std.mem.Allocator.Error!void {
    const widest = try self.widestLabel(ctx, choice.list.labels);
    const text: u16 = @intCast(std.math.clamp(@as(usize, surface.size.width) -| 2 -| widest, value_column - floating_left + 1, value_column));
    const left = text - (value_column - floating_left);
    const right: u16 = @intCast(@min(@as(usize, text) + widest + 1, surface.size.width -| 1));
    if (right <= left + 2) return;
    const rule = (self.props.style.rule orelse Rule.cell(self.props.unicode, .vertical, .{})).style;
    var edge = rule;
    edge.bg = self.props.style.ground.bg;
    const first = self.rowOf(choice.field) + 1;
    if (self.props.choice_divider) |at| if (self.visible(first + at)) |row| {
        for (left..right + 1) |col| surface.writeCell(@intCast(col), row, Rule.cell(self.props.unicode, if (col == left or col == right) .vertical else .horizontal, edge));
    };
    for (choice.list.labels, 0..) |label, at| {
        const row = self.visible(first + self.choiceOffset(at)) orelse continue;
        const cell_style = self.look(at == choice.selected, .{ .row = row, .col = left, .width = right + 1 - left });
        for (left + 1..right) |col| surface.writeCell(@intCast(col), row, .{ .style = cell_style });
        surface.writeCell(left, row, Rule.cell(self.props.unicode, .vertical, edge));
        surface.writeCell(right, row, Rule.cell(self.props.unicode, .vertical, edge));
        self.drawMark(ctx, surface, choice.list.current.has(at), text - 2, row, cell_style, right);
        _ = paintTo(ctx, surface, try displayText(ctx.arena, label, self.props.unicode), text, row, cell_style, right);
        try targets.append(.{ .row = row, .start = left, .end = right + 1, .index = at });
    }
    if (self.visible(first + self.choiceOffset(choice.list.labels.len))) |row| {
        surface.writeCell(left, row, Rule.cell(self.props.unicode, .bottom_left, edge));
        for (left + 1..right) |col| surface.writeCell(@intCast(col), row, Rule.cell(self.props.unicode, .horizontal, edge));
        surface.writeCell(right, row, Rule.cell(self.props.unicode, .bottom_right, edge));
    }
}

const floating_left: u16 = value_column - 4;

fn widestLabel(self: *const Self, ctx: vxfw.DrawContext, labels: []const []const u8) std.mem.Allocator.Error!usize {
    var widest: usize = 0;
    for (labels) |label| widest = @max(widest, ctx.stringWidth(try displayText(ctx.arena, label, self.props.unicode)));
    return widest;
}

fn naturalWidth(self: *const Self, ctx: vxfw.DrawContext) std.mem.Allocator.Error!usize {
    if (self.props.custom_choice != null or self.props.title_widget != null) return std.math.maxInt(u16);
    const unicode = self.props.unicode;
    const text = displayWidth;
    var widest: usize = 0;
    if (self.props.show_title) widest = 2 + try text(ctx, self.props.title, unicode);
    if (self.props.subtitle) |subtitle| widest = @max(widest, 4 + try text(ctx, subtitle, unicode));
    for (self.props.fields) |field| {
        if (!field.visible) continue;
        const value = @max(field.reserve, try text(ctx, field.valueText(), unicode) + try text(ctx, field.tail orelse "", unicode));
        widest = @max(widest, if (value == 0) 3 + try text(ctx, field.label, unicode) + RowInset.right else self.props.field_value_column + value + 1 + RowInset.right);
    }
    if (self.cursor.choice) |choice| {
        widest = @max(widest, if (self.props.overlay_choices) value_column + try self.widestLabel(ctx, choice.list.labels) + 1 + RowInset.right else blk: {
            var inline_width: usize = 0;
            for (choice.list.labels) |label| inline_width = @max(inline_width, 7 + try text(ctx, label, unicode) + RowInset.right);
            break :blk inline_width;
        });
    }
    var actions: usize = 3;
    for (self.props.actions, 0..) |action, at| {
        const own = try text(ctx, action, unicode);
        const gap: usize = if (self.props.apart_last_action and at + 1 == self.props.actions.len) 10 else 5;
        actions = if (self.props.stacked_actions) @max(actions, 3 + own) else actions + own + if (at == 0) @as(usize, 0) else gap;
    }
    if (self.props.actions.len > 0) widest = @max(widest, actions + RowInset.right);
    return widest;
}

fn placeValue(surface: *vxfw.Surface, children: *std.array_list.Managed(vxfw.SubSurface), value: vxfw.Surface, row: u16, col: u16) std.mem.Allocator.Error!void {
    try children.append(.{ .origin = .{ .row = row, .col = col }, .surface = value });
    if (value.cursor) |cursor| {
        surface.cursor = cursor;
        surface.cursor.?.row += row;
        surface.cursor.?.col += col;
    }
}

fn drawFieldValue(self: *Self, ctx: vxfw.DrawContext, surface: *vxfw.Surface, index: usize, row: u16, label_end: u16, start: u16, cell_style: vaxis.Style, value: ?vxfw.Surface, children: *std.array_list.Managed(vxfw.SubSurface), targets: *std.array_list.Managed(Target)) std.mem.Allocator.Error!void {
    const field = self.props.fields[index];
    var toggle: ?bool = null;
    if (value) |drawn| {
        try placeValue(surface, children, drawn, row, start);
    } else {
        const tail = try displayText(ctx.arena, field.tail orelse "", self.props.unicode);
        const limit: u16 = @intCast(valueEnd(surface.size.width) -| ctx.stringWidth(tail));
        const text = try displayText(ctx.arena, field.valueText(), self.props.unicode);
        const end = paintTo(ctx, surface.*, text, start, row, cell_style, limit);
        if (field.toggle != null and end -| start == ctx.stringWidth(text)) toggle = field.toggle;
        if (tail.len > 0) {
            const right = if (limit < label_end) surface.size.width else valueEnd(surface.size.width);
            _ = paintTo(ctx, surface.*, tail, @max(label_end, end), row, quietOn(self.props.style.quiet, cell_style), right);
        }
    }
    if (field.selectable) try targets.append(.{ .row = row, .start = 0, .end = surface.size.width, .index = index, .toggle = toggle });
}

pub fn drawChoice(self: *Self, ctx: vxfw.DrawContext, index: usize) std.mem.Allocator.Error!vxfw.Surface {
    self.retireFrame();
    self.cursor.fit(self.cursorRows());
    const available = ctx.max.size();
    if (index >= self.props.fields.len or available.width == 0 or available.height == 0) return .empty(self.widget());
    const field = self.props.fields[index];
    if (!field.visible) return .empty(self.widget());
    var children: std.array_list.Managed(vxfw.SubSurface) = .init(ctx.arena);
    var targets: std.array_list.Managed(Target) = .init(ctx.arena);
    var custom: ?CustomChoice.Drawn = null;
    const input_rows: u16 = if (self.props.custom_choice) |choice| @intFromBool(choice.draw_with_value != null and available.height > 1) else 0;
    if (self.props.custom_choice) |choice| {
        const list_height = @min(choice.height, available.height - 1 - input_rows);
        custom = try choice.draw(ctx.withConstraints(.{}, .{ .width = available.width, .height = list_height }), if (input_rows > 0) available.width else 0);
        self.custom_height = custom.?.rows.size.height;
    }
    const rows: usize = if (self.cursor.choice) |choice| choice.list.labels.len else if (custom != null) self.custom_height + input_rows else 1;
    const size: vxfw.Size = .{ .width = available.width, .height = @intCast(@min(available.height, 1 + rows)) };
    var surface = try vxfw.Surface.init(ctx.cell_arena, self.widget(), size);
    @memset(surface.buffer, .{ .style = self.props.style.ground });
    _ = paint(ctx, surface, try displayText(ctx.arena, field.label, self.props.unicode), 1, 0, self.props.style.title);
    if (custom) |drawn| {
        if (drawn.value) |value| try placeValue(&surface, &children, value, 1, 0);
        self.custom_origin = 1 + input_rows;
        if (self.custom_height > 0) try children.append(.{ .origin = .{ .row = self.custom_origin, .col = 0 }, .surface = drawn.rows });
    } else if (self.cursor.choice) |*choice| {
        const range = fixedRange(self.scroll, choice.selected, choice.list.labels.len, size.height -| 1);
        self.scroll = range.first;
        for (range.first..range.end, 0..) |at, offset| {
            const row: u16 = @intCast(offset + 1);
            const rect: Hover.Rect = .{ .row = row, .width = size.width };
            const cell_style = self.look(at == choice.selected, rect);
            fillRow(surface, row, cell_style);
            self.drawMark(ctx, surface, choice.list.current.has(at), 3, row, cell_style, RowInset.bounds(size.width).end);
            _ = paintTo(ctx, surface, try displayText(ctx.arena, choice.list.labels[at], self.props.unicode), 5, row, cell_style, RowInset.bounds(size.width).end);
            try targets.append(.{ .row = row, .start = 0, .end = size.width, .index = at });
        }
        choice.list.drawn = targets.items;
    } else if (size.height > 1) {
        const cell_style = self.look(if (field.selectable) false else null, .{ .row = 1, .width = size.width });
        fillRow(surface, 1, cell_style);
        try self.drawFieldValue(ctx, &surface, index, 1, 3, 3, cell_style, null, &children, &targets);
        self.targets = targets.items;
    }
    surface.children = children.items;
    return surface;
}

pub fn quietOn(quiet: vaxis.Style, row: vaxis.Style) vaxis.Style {
    var drawn = quiet;
    drawn.bg = row.bg;
    drawn.reverse = row.reverse;
    drawn.ul_style = row.ul_style;
    return drawn;
}

fn drawMark(self: *const Self, ctx: vxfw.DrawContext, surface: vxfw.Surface, current: bool, col: u16, row: u16, cell_style: vaxis.Style, end: u16) void {
    _ = paintTo(ctx, surface, lit.mark(.{ .live = .{ .current = current } }, self.props.unicode), col, row, quietOn(self.props.style.quiet, cell_style), end);
}

fn look(self: *const Self, selected: ?bool, rect: Hover.Rect) vaxis.Style {
    const facts: lit.Row = if (selected) |cursor| .{ .live = .{ .cursor = if (cursor) .enter else .none, .hovered = self.hover.contains(rect) } } else .inert;
    return self.props.style.of(lit.row(facts));
}

fn controlLook(self: *const Self, cursor: bool, rect: Hover.Rect) vaxis.Style {
    const control = lit.control(.{ .cursor = if (cursor) .enter else .none, .hovered = self.hover.contains(rect) });
    var drawn = if (control.tint == .hover) self.props.style.hover else self.props.style.ground;
    if (control.underline) drawn.ul_style = .single;
    return drawn;
}

fn visible(self: *const Self, logical: usize) ?u16 {
    if (logical < self.scroll or logical - self.scroll >= self.body.height) return null;
    return @intCast(logical - self.scroll + self.body.top);
}

pub fn drawnToggle(self: *const Self, index: usize) ?bool {
    for (self.targets) |target| if (target.index == index) return target.toggle;
    return null;
}

pub fn fieldRow(self: *const Self, index: usize) ?u16 {
    if (index >= self.props.fields.len or !self.props.fields[index].visible) return null;
    return self.visible(self.rowOf(index));
}

fn fillRow(surface: vxfw.Surface, row: u16, cell_style: vaxis.Style) void {
    for (0..surface.size.width) |col| surface.writeCell(@intCast(col), row, .{ .style = cell_style });
}

pub fn displayWidth(ctx: vxfw.DrawContext, text: []const u8, unicode: bool) std.mem.Allocator.Error!usize {
    return ctx.stringWidth(try displayText(ctx.arena, text, unicode));
}

pub fn displayText(arena: std.mem.Allocator, text: []const u8, unicode: bool) std.mem.Allocator.Error![]const u8 {
    if (unicode) return text;
    for (text) |byte| {
        if (byte >= 0x80) break;
    } else return text;
    const out = try arena.alloc(u8, text.len);
    var used: usize = 0;
    var at: usize = 0;
    while (at < text.len) {
        const length = std.unicode.utf8ByteSequenceLength(text[at]) catch 1;
        const end = @min(at + length, text.len);
        const scalar = std.unicode.utf8Decode(text[at..end]) catch 0xfffd;
        const shown: []const u8 = glyphs.spell(text[at..end], .ascii) orelse switch (scalar) {
            0...0x7f => text[at..end],
            '┄' => "-",
            '✓' => "+",
            '↑' => "^",
            '↓' => "v",
            '‹' => "<",
            '›' => ">",
            else => "?",
        };
        @memcpy(out[used..][0..shown.len], shown);
        used += shown.len;
        at = end;
    }
    return out[0..used];
}

fn paint(ctx: vxfw.DrawContext, surface: vxfw.Surface, text: []const u8, start: u16, row: u16, cell_style: vaxis.Style) u16 {
    return cell_line.paint(ctx, surface, text, start, row, cell_style, surface.size.width);
}

const paintTo = cell_line.paint;

const Fixture = struct {
    activated: ?usize = null,
    picked_field: ?usize = null,
    picked: ?usize = null,
    fn wrapTarget(comptime T: type, order: []const T, _: T, reverse: bool) ?T {
        if (order.len == 0) return null;
        return if (reverse) order[order.len - 1] else order[0];
    }
    fn activateRow(raw: *anyopaque, _: *vxfw.EventContext, index: usize) !void {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        self.activated = index;
    }
    fn pickRow(raw: *anyopaque, _: *vxfw.EventContext, field: usize, index: usize) !void {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        self.picked_field = field;
        self.picked = index;
    }
};

fn pressKey(panel: *Self, ctx: *vxfw.EventContext, codepoint: u21) !void {
    ctx.consume_event = false;
    try panel.widget().handleEvent(ctx, .{ .key_press = .{ .codepoint = codepoint } });
}

test "Panel draws bounded text ground selection and quiet tails without wrapping" {
    var panel: Self = .{ .props = .{ .title = "Title", .fields = &.{ .{ .label = "Field", .value = "long value that must not wrap", .tail = " quiet" }, .{ .label = "Other", .value = "x", .tail = " tail" } }, .style = .{ .ground = .{ .bg = .{ .index = 1 } }, .selection = .{ .bg = .{ .index = 2 } }, .quiet = .{ .fg = .{ .index = 3 } } } } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{ .width = 30, .height = 7 }, .max = .{ .width = 30, .height = 7 }, .cell_size = .{} };
    const surface = try panel.widget().draw(ctx);
    try std.testing.expectEqualStrings("T", surface.readCell(1, 1).char.grapheme);
    try std.testing.expect(surface.readCell(1, 1).style.bold);
    try std.testing.expectEqualStrings("F", surface.readCell(3, 2).char.grapheme);
    try std.testing.expectEqualStrings("l", surface.readCell(19, 2).char.grapheme);
    try std.testing.expectEqualStrings("t", surface.readCell(27, 2).char.grapheme);
    try std.testing.expectEqual(panel.style().quiet.fg, surface.readCell(27, 2).style.fg);
    try std.testing.expectEqualStrings("O", surface.readCell(3, 3).char.grapheme);
    try std.testing.expectEqualStrings("t", surface.readCell(21, 3).char.grapheme);
    try std.testing.expectEqual(panel.style().quiet.fg, surface.readCell(21, 3).style.fg);
    try std.testing.expectEqual(panel.style().selection.bg, surface.readCell(0, 2).style.bg);
    try std.testing.expectEqual(panel.style().ground.bg, surface.readCell(0, 6).style.bg);
    for (0..27) |width| for (0..8) |height| {
        const tiny = try panel.widget().draw(ctx.withConstraints(.{ .width = @intCast(width) }, .{ .width = @intCast(width), .height = @intCast(height) }));
        try std.testing.expectEqual(@as(u16, @intCast(width)), tiny.size.width);
        for (tiny.buffer, 0..) |cell, at| try std.testing.expect(at % @max(width, 1) + cell.char.width <= width);
    };
    var unicode_props = panel.props;
    unicode_props.fields = &.{.{ .label = "界", .value = "界e\u{301}q\nnever" }};
    panel.present(unicode_props);
    const unicode = try panel.widget().draw(ctx.withConstraints(.{ .width = 24, .height = 4 }, .{ .width = 24, .height = 4 }));
    try std.testing.expectEqualStrings("界", unicode.readCell(19, 2).char.grapheme);
    try std.testing.expectEqualStrings("e\u{301}", unicode.readCell(21, 2).char.grapheme);
    try std.testing.expectEqualStrings(" ", unicode.readCell(0, 3).char.grapheme);
}

test "Panel key and mouse movement stops at ends and activates distinct actions" {
    var fixture: Fixture = .{};
    var panel: Self = .{ .props = .{ .title = "Title", .fields = &.{ .{ .label = "One", .value = "1" }, .{ .label = "Two", .value = "2" } }, .actions = &.{ "Rename", "Archive", "Copy last answer" }, .userdata = &fixture, .on_activate = Fixture.activateRow } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    try pressKey(&panel, &ctx, vaxis.Key.up);
    try std.testing.expectEqual(@as(usize, 0), panel.cursor.selected);
    for (0..7) |_| try pressKey(&panel, &ctx, vaxis.Key.down);
    try std.testing.expectEqual(@as(usize, 4), panel.cursor.selected);
    try pressKey(&panel, &ctx, vaxis.Key.enter);
    try std.testing.expectEqual(@as(?usize, 4), fixture.activated);
    try panel.widget().handleEvent(&ctx, .{ .mouse = .{ .button = .wheel_up, .type = .press, .mods = .{}, .row = 0, .col = 0 } });
    try std.testing.expectEqual(@as(usize, 3), panel.cursor.selected);
    const draw_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 60, .height = 8 }, .cell_size = .{} };
    _ = try panel.widget().draw(draw_ctx);
    try panel.widget().handleEvent(&ctx, .{ .mouse = .{ .button = .left, .type = .press, .mods = .{}, .row = 3, .col = 2 } });
    try std.testing.expectEqual(@as(usize, 1), panel.cursor.selected);
    try std.testing.expectEqual(@as(?usize, 1), fixture.activated);
    for ([_]i16{ 3, 14, 26 }, 2..) |col, index| {
        try panel.widget().handleEvent(&ctx, .{ .mouse = .{ .button = .left, .type = .press, .mods = .{}, .row = 4, .col = col } });
        try std.testing.expectEqual(index, panel.cursor.selected);
        try std.testing.expectEqual(@as(?usize, index), fixture.activated);
    }
    fixture.activated = null;
    try panel.widget().handleEvent(&ctx, .{ .mouse = .{ .button = .left, .type = .press, .mods = .{}, .row = 4, .col = 10 } });
    try std.testing.expectEqual(@as(?usize, null), fixture.activated);
}

test "Panel inline choices open pick cancel and scroll in the same field" {
    var fixture: Fixture = .{};
    var panel: Self = .{ .props = .{ .title = "Title", .fields = &.{ .{ .label = "One", .value = "1" }, .{ .label = "Two", .value = "2" } }, .userdata = &fixture, .on_pick = Fixture.pickRow } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    panel.openChoice(&.{ "alpha", "beta", "gamma", "delta" }, 1);
    try std.testing.expectEqual(@as(usize, 1), panel.cursor.choice.?.selected);
    const draw_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 28, .height = 8 }, .cell_size = .{} };
    const drawn = try panel.widget().draw(draw_ctx);
    try std.testing.expectEqualStrings("✓", drawn.readCell(5, 4).char.grapheme);
    try std.testing.expect(drawn.readCell(7, 4).style.reverse);
    try pressKey(&panel, &ctx, vaxis.Key.up);
    try pressKey(&panel, &ctx, vaxis.Key.up);
    try std.testing.expectEqual(@as(usize, 0), panel.cursor.choice.?.selected);
    try pressKey(&panel, &ctx, vaxis.Key.down);
    try pressKey(&panel, &ctx, vaxis.Key.enter);
    try std.testing.expect(panel.cursor.choice == null);
    try std.testing.expectEqual(@as(?usize, 0), fixture.picked_field);
    try std.testing.expectEqual(@as(?usize, 1), fixture.picked);
    panel.openChoice(&.{ "alpha", "beta" }, 0);
    try pressKey(&panel, &ctx, vaxis.Key.escape);
    try std.testing.expect(!ctx.consume_event);
    try std.testing.expect(panel.cursor.choice != null);
    panel.closeChoice();
    try std.testing.expect(panel.cursor.choice == null);
    try std.testing.expectEqual(@as(?usize, 1), fixture.picked);
    panel.openChoice(&.{ "alpha", "beta", "gamma", "delta" }, 0);
    for (0..5) |_| try pressKey(&panel, &ctx, vaxis.Key.down);
    try std.testing.expectEqual(@as(usize, 3), panel.cursor.choice.?.selected);
    const clipped = try panel.widget().draw(draw_ctx.withConstraints(.{}, .{ .width = 28, .height = 4 }));
    try std.testing.expectEqualStrings("d", clipped.readCell(7, 3).char.grapheme);
    try std.testing.expect(panel.scroll > 0);
    try panel.widget().handleEvent(&ctx, .{ .mouse = .{ .button = .wheel_up, .type = .press, .mods = .{}, .row = 3, .col = 7 } });
    try std.testing.expectEqual(@as(usize, 2), panel.cursor.choice.?.selected);
    _ = try panel.widget().draw(draw_ctx);
    try panel.widget().handleEvent(&ctx, .{ .mouse = .{ .button = .left, .type = .press, .mods = .{}, .row = 3, .col = 7 } });
    try std.testing.expect(panel.cursor.choice == null);
    try std.testing.expectEqual(@as(?usize, 0), fixture.picked);
}

fn clickCell(panel: *Self, ctx: *vxfw.EventContext, cell: [2]u16) !void {
    try panel.widget().handleEvent(ctx, .{ .mouse = .{ .button = .left, .type = .press, .mods = .{}, .col = @intCast(cell[0]), .row = @intCast(cell[1]) } });
}

test "Panel traversal without drawn rows preserves focus placed for the next form" {
    var panel: Self = .{};
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = std.testing.allocator, .cmds = .empty };
    panel.place(1);
    try panel.traverse(&ctx, false, Fixture.wrapTarget);
    panel.present(.{ .fields = &.{ .{ .label = "First", .value = "a" }, .{ .label = "Second", .value = "b" } } });
    try std.testing.expectEqual(1, panel.selectedIndex());
}

test "Panel choices close when their field becomes hidden or read-only" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const dc = testContext(&arena, 10);
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    for ([_]bool{ false, true }) |hidden| {
        var fixture: Fixture = .{};
        var fields = [_]Field{ .{ .label = "Mode", .value = "auto" }, .{ .label = "Next", .value = "x" } };
        var panel: Self = .{};
        const props: Props = .{ .fields = &fields, .userdata = &fixture, .on_pick = Fixture.pickRow };
        panel.present(props);
        panel.openChoice(&.{ "A", "B" }, 0);
        const old = findGrapheme(try panel.widget().draw(dc), "B") orelse return error.MissingChoice;
        fields[0].visible = !hidden;
        fields[0].selectable = hidden;
        panel.present(props);
        try clickCell(&panel, &ctx, old);
        try std.testing.expectEqual(null, fixture.picked);
        try std.testing.expect(!panel.choosing());
        try std.testing.expect(findGrapheme(try panel.widget().draw(dc), "B") == null);
        const standalone = try panel.drawChoice(dc, 0);
        try std.testing.expectEqual(!hidden, findGrapheme(standalone, "M") != null);
        try std.testing.expect(findGrapheme(standalone, "B") == null);
        try pressKey(&panel, &ctx, vaxis.Key.enter);
        try std.testing.expectEqual(null, fixture.picked);
        fields[0].visible = true;
        fields[0].selectable = true;
        panel.present(props);
        panel.openChoice(&.{ "A", "B" }, 1);
        panel.present(props);
        try pressKey(&panel, &ctx, vaxis.Key.enter);
        try std.testing.expectEqual(1, fixture.picked);
    }
}

test "Panel choice clicks and Tab follow only the rows drawn for this opening" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const dc = testContext(&arena, 10);
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    const labels = [_][]const u8{ "X", "Y", "Z" };
    for ([_]bool{ false, true }) |overlay| for ([_]usize{ 0, 1 }) |field| for ([_]usize{ 1, 3 }) |count| {
        var fixture: Fixture = .{};
        var panel: Self = .{};
        panel.present(.{ .fields = &.{ .{ .label = "First", .value = "a" }, .{ .label = "Second", .value = "b" } }, .overlay_choices = overlay, .userdata = &fixture, .on_pick = Fixture.pickRow });
        panel.openChoice(&.{ "A", "B", "C" }, 0);
        const old = findGrapheme(try panel.widget().draw(dc), "C") orelse return error.MissingChoice;
        panel.select(field);
        panel.openChoice(labels[0..count], 0);
        try panel.traverse(&ctx, true, Fixture.wrapTarget);
        try std.testing.expectEqual(0, panel.listCursor(field));
        try clickCell(&panel, &ctx, old);
        try std.testing.expectEqual(null, fixture.picked);
        try std.testing.expectEqual(0, panel.listCursor(field));
        const fresh = findGrapheme(try panel.widget().draw(dc), labels[count - 1]) orelse return error.MissingChoice;
        try panel.traverse(&ctx, true, Fixture.wrapTarget);
        try std.testing.expectEqual(count - 1, panel.listCursor(field));
        try panel.traverse(&ctx, false, Fixture.wrapTarget);
        try std.testing.expectEqual(0, panel.listCursor(field));
        try clickCell(&panel, &ctx, fresh);
        try std.testing.expectEqual(field, fixture.picked_field);
        try std.testing.expectEqual(count - 1, fixture.picked);
        try std.testing.expect(!panel.choosing());
    };
}

test "Panel read-only fields skip navigation clicks and activation" {
    var fixture: Fixture = .{};
    var panel: Self = .{ .props = .{ .title = "Title", .fields = &.{ .{ .label = "One", .value = "1" }, .{ .label = "Read only", .value = "2", .selectable = false }, .{ .label = "Three", .value = "3" } }, .userdata = &fixture, .on_activate = Fixture.activateRow } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    try pressKey(&panel, &ctx, vaxis.Key.down);
    try std.testing.expectEqual(@as(usize, 2), panel.cursor.selected);
    try pressKey(&panel, &ctx, vaxis.Key.up);
    try std.testing.expectEqual(@as(usize, 0), panel.cursor.selected);
    _ = try panel.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 46, .height = 8 }, .cell_size = .{} });
    try panel.widget().handleEvent(&ctx, .{ .mouse = .{ .button = .left, .type = .press, .mods = .{}, .row = 3, .col = 2 } });
    try std.testing.expectEqual(@as(usize, 0), panel.cursor.selected);
    try std.testing.expectEqual(@as(?usize, null), fixture.activated);
    panel.cursor.selected = 1;
    try pressKey(&panel, &ctx, vaxis.Key.enter);
    try std.testing.expectEqual(@as(?usize, null), fixture.activated);
    panel.openChoice(&.{"no"}, null);
    try std.testing.expect(panel.cursor.choice == null);
}

test "Panel full-width choice and editable title remain bounded and own input" {
    const Child = struct {
        event_row: ?i16 = null,
        fn widget(self: *@This()) vxfw.Widget {
            return .{ .userdata = self, .eventHandler = eventChild, .drawFn = drawChild };
        }
        fn eventChild(raw: *anyopaque, ctx: *vxfw.EventContext, input: vxfw.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (input == .mouse) self.event_row = input.mouse.row;
            ctx.consumeAndRedraw();
        }
        fn drawChild(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return vxfw.Surface.init(ctx.cell_arena, self.widget(), ctx.max.size());
        }
    };
    var child: Child = .{};
    var title: Child = .{};
    var panel: Self = .{ .props = .{ .title = "Title", .title_widget = title.widget(), .fields = &.{ .{ .label = "One", .value = "1" }, .{ .label = "Model", .value = "x" } }, .custom_choice = .{ .field = 1, .widget = child.widget() } }, .cursor = .{ .selected = 1 } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    for ([_]u16{ 99, 46 }) |width| {
        const drawn = try panel.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 9 }, .cell_size = .{} });
        try std.testing.expectEqual(@as(u16, width - 1), drawn.children[0].surface.size.width);
        try std.testing.expectEqual(width, drawn.children[1].surface.size.width);
        try std.testing.expectEqual(@as(i17, 0), drawn.children[1].origin.col);
        try panel.widget().handleEvent(&ctx, .{ .mouse = .{ .button = .left, .type = .press, .mods = .{}, .row = @intCast(panel.custom_origin + 1), .col = 30 } });
        try std.testing.expectEqual(@as(?i16, 1), child.event_row);
        try pressKey(&panel, &ctx, vaxis.Key.escape);
        try std.testing.expect(!ctx.consume_event);
        try std.testing.expect(panel.props.custom_choice != null);
    }
    for (0..6) |width| for (0..9) |height| {
        const drawn = try panel.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = @intCast(width), .height = @intCast(height) }, .cell_size = .{} });
        for (drawn.children) |part| try std.testing.expect(part.origin.row + part.surface.size.height <= height);
    };
}

test "Panel stacked actions retain independent navigation and mouse targets" {
    var fixture: Fixture = .{};
    var panel: Self = .{ .props = .{ .title = "Title", .fields = &.{.{ .label = "One", .value = "1" }}, .actions = &.{ "Rename", "Archive: couldn't archive", "Copy: couldn't copy" }, .stacked_actions = true, .userdata = &fixture, .on_activate = Fixture.activateRow } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    _ = try panel.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 46, .height = 8 }, .cell_size = .{} });
    for (0..3) |at| {
        const selected = panel.cursor.selected;
        try panel.widget().handleEvent(&ctx, .{ .mouse = .{ .button = .none, .type = .motion, .mods = .{}, .row = @intCast(3 + at), .col = 3 } });
        const hovered = try panel.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 46, .height = 8 }, .cell_size = .{} });
        try std.testing.expectEqual(panel.style().hover, hovered.readCell(3, @intCast(3 + at)).style);
        try std.testing.expect(panel.hover.pointing);
        try std.testing.expectEqual(selected, panel.cursor.selected);
        try panel.widget().handleEvent(&ctx, .{ .mouse = .{ .button = .left, .type = .press, .mods = .{}, .row = @intCast(3 + at), .col = 3 } });
        try std.testing.expectEqual(at + 1, panel.cursor.selected);
        try std.testing.expectEqual(@as(?usize, at + 1), fixture.activated);
    }
    for (0..10) |width| for (0..8) |height| {
        const drawn = try panel.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = @intCast(width), .height = @intCast(height) }, .cell_size = .{} });
        for (drawn.buffer, 0..) |cell, at| try std.testing.expect(at % @max(width, 1) + cell.char.width <= width);
    };
}

test "Panel reserves failure words beside long ASCII and Unicode field values" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ &(@as([100]u8, @splat('n'))), "界界界界界界界界界界界界界界界界界界界界界界" }) |value| for ([_]u16{ 99, 46 }) |width| {
        var panel: Self = .{ .props = .{ .title = "Title", .fields = &.{.{ .label = "Model", .value = value, .tail = " · couldn't save" }} } };
        const drawn = try panel.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{ .width = width }, .max = .{ .width = width, .height = 4 }, .cell_size = .{} });
        var text: std.Io.Writer.Allocating = .init(arena.allocator());
        for (0..width) |x| try text.writer.writeAll(drawn.readCell(@intCast(x), 2).char.grapheme);
        try std.testing.expect(std.mem.indexOf(u8, text.written(), "couldn't save") != null);
        try std.testing.expectEqualStrings(value, panel.props.fields[0].value);
    };
}

test "Panel keeps the field label when a status exceeds the value column" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var panel: Self = .{ .props = .{ .title = "Settings", .fields = &.{.{ .label = "Version", .value = "unreleased", .tail = " · couldn't check for updates" }} } };
    for ([_]u16{ 24, 40, 46 }) |width| {
        const drawn = try panel.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{ .width = width }, .max = .{ .width = width, .height = 4 }, .cell_size = .{} });
        var text: std.Io.Writer.Allocating = .init(arena.allocator());
        for (0..width) |x| try text.writer.writeAll(drawn.readCell(@intCast(x), 2).char.grapheme);
        try std.testing.expect(std.mem.startsWith(u8, text.written(), "   Version"));
        if (width >= 40) try std.testing.expect(std.mem.indexOf(u8, text.written(), "couldn't check for updates") != null);
    }
}

test "Panel shared ASCII rendering keeps rules choices tails and canonical values" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("- + - ... ^v <> ?", try displayText(arena.allocator(), "┄ ✓ · … ↑↓ ‹› 界", false));
    const original = "model 界";
    var panel: Self = .{ .props = .{ .title = "Title", .unicode = false, .fields = &.{.{ .label = "Model", .value = original, .tail = " · saving…" }} } };
    panel.openChoice(&.{ "one", "✓ two" }, 1);
    for ([_]u16{ 1, 19, 28, 46, 99 }) |width| {
        const drawn = try panel.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 9 }, .cell_size = .{} });
        for (drawn.buffer) |cell| for (cell.char.grapheme) |byte| try std.testing.expect(byte < 0x80);
        try std.testing.expectEqualStrings("-", drawn.readCell(0, 0).char.grapheme);
        if (width > 7) try std.testing.expectEqualStrings("+", drawn.readCell(5, 4).char.grapheme);
    }
    try std.testing.expectEqualStrings(original, panel.props.fields[0].value);
}

test "Panel spells its status and measures the last action as drawn on ASCII terminals" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var panel: Self = .{ .props = .{ .title = "Title", .unicode = false, .status = "Testing connection…", .actions = &.{ "Save", "Testing…" }, .apart_last_action = true, .fields = &.{.{ .label = "Model", .value = "m" }} } };
    const width: u16 = 40;
    const drawn = try panel.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 12 }, .cell_size = .{} });
    var text: std.Io.Writer.Allocating = .init(arena.allocator());
    for (0..drawn.size.height) |row| {
        for (0..drawn.size.width) |col| try text.writer.writeAll(drawn.readCell(@intCast(col), @intCast(row)).char.grapheme);
        try text.writer.writeByte('\n');
    }
    for (text.written()) |byte| try std.testing.expect(byte < 0x80);
    try std.testing.expect(std.mem.indexOf(u8, text.written(), "Testing connection...") != null);
    var lines = std.mem.splitScalar(u8, text.written(), '\n');
    const action_line = while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "Testing...") != null) break line;
    } else return error.TestUnexpectedResult;
    const end = std.mem.indexOf(u8, action_line, "Testing...").? + "Testing...".len;
    try std.testing.expectEqual(@as(usize, drawn.size.width - RowInset.right), end);
}

test "Panel hidden fields compact rows while preserving navigation actions and choice identities" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    for ([_]bool{ false, true }) |context_visible| for ([_]bool{ false, true }) |stacked| {
        var fixture: Fixture = .{};
        const fields: [4]Field = .{
            .{ .label = "Effort", .value = "high" },
            .{ .label = "Hidden", .value = "never shown", .visible = false },
            .{ .label = "Context", .value = "18 of 244,800", .visible = context_visible, .selectable = false },
            .{ .label = "Model", .value = "gpt-5.5" },
        };
        var panel: Self = .{ .props = .{ .title = "Chat", .fields = &fields, .actions = &.{ "Rename", "Archive" }, .action_gap = 1, .stacked_actions = stacked, .userdata = &fixture, .on_activate = Fixture.activateRow } };
        const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{ .width = 46 }, .max = .{ .width = 46, .height = 16 }, .cell_size = .{} };
        const drawn = try panel.widget().draw(ctx);
        const model_row: u16 = if (context_visible) 4 else 3;
        try std.testing.expectEqualStrings("M", drawn.readCell(3, model_row).char.grapheme);
        const actions_row = model_row + 2;
        for (0..46) |col| try std.testing.expectEqualStrings(" ", drawn.readCell(@intCast(col), actions_row - 1).char.grapheme);
        try pressKey(&panel, &events, vaxis.Key.down);
        try std.testing.expectEqual(@as(usize, 3), panel.cursor.selected);
        try pressKey(&panel, &events, vaxis.Key.down);
        try std.testing.expectEqual(@as(usize, 4), panel.cursor.selected);
        try panel.widget().handleEvent(&events, .{ .mouse = .{ .button = .left, .type = .press, .mods = .{}, .row = @intCast(actions_row), .col = 3 } });
        try std.testing.expectEqual(@as(?usize, 4), fixture.activated);
        panel.cursor.selected = 3;
        panel.openChoice(&.{ "first", "second" }, 0);
        const choice = try panel.widget().draw(ctx);
        try std.testing.expectEqualStrings("f", choice.readCell(7, model_row + 1).char.grapheme);
        panel.closeChoice();
        const content: vxfw.Text = .{ .text = "Model choice" };
        var custom_props = panel.props;
        custom_props.custom_choice = .{ .field = 3, .widget = content.widget(), .height = 3 };
        panel.present(custom_props);
        const custom = try panel.widget().draw(ctx);
        try std.testing.expectEqual(@as(i17, model_row + 1), custom.children[0].origin.row);
    };
}

test "Panel height counts visible rows choices gaps and stacked actions, with or without the bottom gap" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]bool{ false, true }) |gap| for ([_]bool{ false, true }) |context| for ([_]bool{ false, true }) |actions| for ([_]bool{ false, true }) |stacked| for ([_]bool{ false, true }) |choice| {
        const fields = [_]Field{
            .{ .label = "Effort", .value = "high" },
            .{ .label = "Context", .value = "0 of 100", .visible = context, .selectable = false },
            .{ .label = "Model", .value = "model" },
        };
        var panel: Self = .{ .props = .{ .title = "Chat", .bottom_gap = gap, .fields = &fields, .actions = if (actions) &.{ "Rename", "Archive" } else &.{}, .action_gap = 1, .stacked_actions = stacked } };
        if (choice) panel.openChoice(&.{ "high", "low" }, 0);
        const rows: u16 = @as(u16, 2) + @intFromBool(context) + (if (actions) @as(u16, if (stacked) 3 else 2) else 0) + (if (choice) @as(u16, 2) else 0);
        for ([_]u16{ 0, 1, 19, 46, 99 }) |width| for (0..20) |height| {
            const drawn = try panel.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = @intCast(height) }, .cell_size = .{} });
            const expected = @min(height, rows + 2 + @intFromBool(gap and height > 3));
            try std.testing.expectEqual(@as(u16, @intCast(expected)), drawn.size.height);
            for (drawn.children) |child| {
                try std.testing.expect(child.origin.row + child.surface.size.height <= drawn.size.height);
                try std.testing.expect(child.origin.col + child.surface.size.width <= drawn.size.width);
            }
            _ = arena.reset(.retain_capacity);
        };
    };
}

test "Panel natural custom choice measures once shrinks and keeps cursor and mouse inside its bounded window" {
    const Child = struct {
        count: u16 = 5,
        draws: usize = 0,
        clicked: ?i16 = null,
        fn widget(self: *@This()) vxfw.Widget {
            return .{ .userdata = self, .drawFn = drawList, .eventHandler = click };
        }
        fn drawList(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.draws += 1;
            return vxfw.Surface.init(ctx.cell_arena, self.widget(), .{ .width = ctx.max.width.?, .height = @min(self.count, ctx.max.height.?) });
        }
        fn drawBoth(raw: *anyopaque, ctx: vxfw.DrawContext, width: u16) std.mem.Allocator.Error!CustomChoice.Drawn {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const rows = try drawList(raw, ctx);
            if (width == 0) return .{ .rows = rows };
            var shown = try vxfw.Surface.init(ctx.cell_arena, self.widget(), .{ .width = width, .height = 1 });
            shown.cursor = .{ .row = 0, .col = @min(2, width - 1) };
            return .{ .rows = rows, .value = shown };
        }
        fn click(raw: *anyopaque, _: *vxfw.EventContext, input: vxfw.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (input == .mouse) self.clicked = input.mouse.row;
        }
    };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    var child: Child = .{};
    var panel: Self = .{ .props = .{ .title = "Chat", .bottom_gap = true, .fields = &.{ .{ .label = "Effort", .value = "high" }, .{ .label = "Hidden", .value = "", .visible = false }, .{ .label = "Model", .value = "model" }, .{ .label = "Context", .value = "0 of 100" } }, .actions = &.{ "Rename", "Archive" }, .action_gap = 1, .custom_choice = .{ .field = 2, .widget = child.widget(), .draw_with_value = Child.drawBoth } } };
    const roomy: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{ .width = 99 }, .max = .{ .width = 99, .height = 40 }, .cell_size = .{} };
    const initial = try panel.widget().draw(roomy);
    try std.testing.expectEqual(@as(u16, 13), initial.size.height);
    try std.testing.expectEqual(@as(u16, 5), panel.custom_height);
    try std.testing.expectEqual(@as(usize, 1), child.draws);
    try std.testing.expectEqual(@as(u16, 3), initial.cursor.?.row);
    try std.testing.expectEqual(@as(u16, 21), initial.cursor.?.col);
    child.count = 2;
    const narrowed = try panel.widget().draw(roomy);
    try std.testing.expectEqual(@as(u16, 10), narrowed.size.height);
    try std.testing.expectEqual(@as(u16, 2), panel.custom_height);
    try std.testing.expectEqual(@as(usize, 2), child.draws);
    for ([_]u16{ 0, 1, 19, 20, 46, 99 }) |width| for (0..21) |height| {
        child.count = 8;
        child.clicked = null;
        const before = child.draws;
        const drawn = try panel.widget().draw(roomy.withConstraints(.{ .width = width }, .{ .width = width, .height = @intCast(height) }));
        try std.testing.expect(drawn.size.height <= height);
        try std.testing.expect(child.draws - before <= 1);
        if (drawn.cursor) |cursor| {
            try std.testing.expect(cursor.row < drawn.size.height);
            try std.testing.expect(cursor.col < drawn.size.width);
        }
        for (drawn.children) |part| {
            try std.testing.expect(part.origin.row + part.surface.size.height <= drawn.size.height);
            try std.testing.expect(part.origin.col + part.surface.size.width <= drawn.size.width);
        }
        try panel.widget().handleEvent(&events, .{ .mouse = .{ .button = .left, .type = .press, .mods = .{}, .row = @intCast(panel.custom_origin + panel.custom_height), .col = 0 } });
        try std.testing.expect(child.clicked == null);
        if (panel.custom_height > 0) {
            try panel.widget().handleEvent(&events, .{ .mouse = .{ .button = .left, .type = .press, .mods = .{}, .row = @intCast(panel.custom_origin + panel.custom_height - 1), .col = 0 } });
            try std.testing.expectEqual(@as(?i16, @intCast(panel.custom_height - 1)), child.clicked);
        }
        _ = arena.reset(.retain_capacity);
    };
}

fn blockRect(block: Block, offset: usize, width: u16, height: usize) Hover.Rect {
    const top = @max(block.first, offset);
    const bottom = @min(block.end, offset + height);
    if (top >= bottom) return .{ .row = 0, .width = width, .height = 0 };
    return .{ .row = @intCast(top - offset), .width = width, .height = @intCast(bottom - top) };
}

fn tinted(base: vaxis.Style, tint: ?vaxis.Style) vaxis.Style {
    const colour = tint orelse return base;
    var out = base;
    out.bg = colour.bg;
    out.reverse = base.reverse or colour.reverse;
    if (colour.ul_style != .off) {
        out.ul_style = colour.ul_style;
        out.ul = colour.ul;
    }
    return out;
}

pub const Block = key_list_step.Block;

pub const KeyList = struct {
    fields: []const Field = &.{},
    style: Style = .{},
    strong: vaxis.Style = .{ .bold = true },
    attention: vaxis.Style = .{},
    single_column: bool = false,
    blocks: []const Block = &.{},
    picked: Picked = .{},
    row_offset: usize = 0,
    hover: Hover = .{},
    total_rows: usize = 0,
    viewport_height: usize = 0,
    buttons: ?Buttons = null,
    button_rects: []const Placed = &.{},
    pin_last: bool = false,

    pub const Control = struct {
        label: []const u8,
        id: usize,
        idle: bool = false,
        apart: bool = false,
    };

    pub const ButtonRow = struct {
        row: usize,
        col: u16,
        controls: []const Control,
        through: ?usize = null,
    };

    pub const Buttons = struct {
        rows: []const ButtonRow,
        focused: ?usize = null,
        userdata: *anyopaque,
        pressed: *const fn (*anyopaque, *vxfw.EventContext, usize) anyerror!void,
    };

    pub const Placed = struct { rect: Hover.Rect, id: usize, idle: bool };

    const button_gap = 3;

    pub const Picked = struct {
        selected: usize = 0,
        on_pick: ?Pick = null,
        on_open: ?Pick = null,
    };

    pub const Pick = struct {
        userdata: *anyopaque,
        picked: *const fn (*anyopaque, usize) void,
    };

    pub fn widget(self: *KeyList) vxfw.Widget {
        return .{ .userdata = self, .eventHandler = KeyList.event, .drawFn = drawReference };
    }

    pub fn present(self: *KeyList, next: KeyList, picked: Picked) void {
        self.fields = next.fields;
        self.style = next.style;
        self.strong = next.strong;
        self.attention = next.attention;
        self.single_column = next.single_column;
        self.blocks = next.blocks;
        self.buttons = next.buttons;
        self.pin_last = next.pin_last;
        self.picked = picked;
    }

    pub fn retireFrame(self: *KeyList) void {
        self.hover = .{};
        self.button_rects = &.{};
    }

    fn event(raw: *anyopaque, ctx: *vxfw.EventContext, input: vxfw.Event) !void {
        const self: *KeyList = @ptrCast(@alignCast(raw));
        try self.hover.handleEvent(ctx, input);
        switch (input) {
            .key_press => |key| {
                if (key.matches(vaxis.Key.up, .{})) {
                    self.apply(.{ .step = -1 });
                } else if (key.matches(vaxis.Key.down, .{})) {
                    self.apply(.{ .step = 1 });
                } else if (Chord.matchesAny(key, Chord.page_up)) {
                    self.apply(.{ .page = -1 });
                } else if (Chord.matchesAny(key, Chord.page_down)) {
                    self.apply(.{ .page = 1 });
                } else return;
            },
            .mouse => |mouse| {
                if (mouse.button != .left or mouse.type != .press) return;
                if (self.buttons) |buttons| for (self.button_rects) |placed| {
                    if (!placed.rect.contains(mouse.col, mouse.row)) continue;
                    if (!placed.idle) try buttons.pressed(buttons.userdata, ctx, placed.id);
                    ctx.consumeAndRedraw();
                    return;
                };
                for (self.hover.targets, 0..) |rect, at| {
                    if (!rect.contains(mouse.col, mouse.row)) continue;
                    self.apply(.{ .press = at });
                    if (self.picked.on_open) |open| open.picked(open.userdata, at);
                    break;
                } else return;
            },
            else => return,
        }
        ctx.consumeAndRedraw();
    }

    fn shape(self: *const KeyList) key_list_step.Shape {
        return .{ .blocks = self.blocks, .total_rows = self.total_rows, .viewport_height = self.viewport_height };
    }

    fn position(self: *const KeyList) key_list_step.Position {
        return .{ .selected = self.picked.selected, .row_offset = self.row_offset };
    }

    fn apply(self: *KeyList, step: key_list_step.Event) void {
        self.setPosition(key_list_step.next(self.shape(), self.position(), step));
    }

    fn setPosition(self: *KeyList, at: key_list_step.Position) void {
        self.row_offset = at.row_offset;
        if (at.selected == self.picked.selected) return;
        self.picked.selected = at.selected;
        if (self.picked.on_pick) |pick| pick.picked(pick.userdata, at.selected);
    }

    fn tintAt(self: *const KeyList, shown: usize, index: usize, targets: []const Hover.Rect) ?vaxis.Style {
        for (self.blocks, 0..) |block, at| {
            if (index < block.first or index >= block.end) continue;
            return switch (lit.row(.{ .live = .{ .cursor = if (at == shown) .enter else .none, .hovered = self.hover.contains(targets[at]) } })) {
                .plain, .kept => null,
                else => |which| self.style.of(which),
            };
        }
        return null;
    }

    const margin = 1;
    const key_gap = 3;
    const right_gap = 2;

    pub const Column = struct {
        key: usize = 0,

        pub fn include(self: *Column, ctx: vxfw.DrawContext, label: []const u8) void {
            self.key = @max(self.key, ctx.stringWidth(label));
        }

        fn valueStart(self: Column, field: Field, single: bool) usize {
            return if (single and field.label.len == 0) margin else margin + self.key + key_gap;
        }

        fn width(self: Column, ctx: vxfw.DrawContext, field: Field, single: bool) usize {
            const right: usize = if (field.right) |text| right_gap + ctx.stringWidth(text) else 0;
            return self.valueStart(field, single) + ctx.stringWidth(field.value) + right;
        }

        pub fn rightOverflow(self: Column, ctx: vxfw.DrawContext, field: Field) usize {
            return self.width(ctx, field, true) -| ctx.max.width.?;
        }

        pub fn wrapRight(self: Column, ctx: vxfw.DrawContext, field: *Field) ?Field {
            const right = field.right orelse return null;
            if (self.rightOverflow(ctx, field.*) == 0) return null;
            const next: Field = .{ .label = "", .value = "", .right = right, .right_attention = field.right_attention };
            field.right = null;
            field.right_attention = false;
            return next;
        }
    };

    fn drawReference(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *KeyList = @ptrCast(@alignCast(raw));
        const available = ctx.max.size();
        var layout: [2]Column = @splat(.{});
        var value_widths = [_]usize{ 0, 0 };
        for (self.fields, 0..) |field, index| {
            const column = index % 2;
            layout[column].include(ctx, field.label);
            value_widths[column] = @max(value_widths[column], ctx.stringWidth(field.value));
        }
        const column_gap = 2;
        const left_width = margin + layout[0].key + key_gap + value_widths[0];
        const right_width = margin + layout[1].key + key_gap + value_widths[1];
        const columns: usize = if (!self.single_column and self.blocks.len == 0 and self.fields.len > 1 and left_width + column_gap + right_width <= available.width) 2 else 1;
        if (columns == 1) layout[0].key = @max(layout[0].key, layout[1].key);
        self.total_rows = (self.fields.len + columns - 1) / columns;
        var natural: usize = if (columns == 2) left_width + column_gap + right_width else 0;
        if (columns == 1) for (self.fields) |field| {
            natural = @max(natural, layout[0].width(ctx, field, self.single_column));
        };
        if (self.buttons) |buttons| for (buttons.rows) |button_row| {
            var row_width: usize = button_row.col;
            for (button_row.controls, 0..) |control, at| row_width += ctx.stringWidth(control.label) + if (at == 0) @as(usize, 0) else if (control.apart) @as(usize, 2 * button_gap) else @as(usize, button_gap);
            natural = @max(natural, row_width);
        };
        const size: vxfw.Size = .{ .width = @intCast(@min(available.width, @max(natural, ctx.min.width))), .height = @intCast(@min(available.height, @max(self.total_rows, ctx.min.height))) };
        const surface = try vxfw.Surface.init(ctx.cell_arena, self.widget(), size);
        if (size.width == 0 or size.height == 0) {
            self.retireFrame();
            return surface;
        }
        @memset(surface.buffer, .{ .style = self.style.ground });
        const pinned = self.pin_last and columns == 1 and size.height >= 2 and self.total_rows > size.height;
        const scroll_height: u16 = if (pinned) size.height - 1 else size.height;
        if (pinned) self.total_rows -= 1;
        self.viewport_height = scroll_height;
        var placed: std.array_list.Managed(Placed) = .init(ctx.arena);
        var at = key_list_step.settle(self.shape(), self.position());
        if (self.focusedRows()) |kept| at = key_list_step.keep(self.shape(), at, kept);
        self.setPosition(at);
        const targets = try ctx.arena.alloc(Hover.Rect, self.blocks.len);
        for (self.blocks, targets) |block, *rect| rect.* = blockRect(block, at.row_offset, size.width, scroll_height);
        self.hover.targets = targets;
        for (self.fields, 0..) |field, index| {
            const logical_row = index / columns;
            const row: u16 = if (pinned and index + 1 == self.fields.len) size.height - 1 else row: {
                if (logical_row < at.row_offset or logical_row - at.row_offset >= scroll_height) continue;
                break :row @intCast(logical_row - at.row_offset);
            };
            const tint = self.tintAt(at.selected, index, targets);
            if (tint != null) fillRow(surface, row, tinted(self.style.ground, tint));
            const column = index % columns;
            const start = if (column == 0) 0 else left_width + column_gap;
            const column_width = if (column == 0) left_width else right_width;
            const limit: u16 = if (columns == 1) size.width else @intCast(start + column_width);
            const label: u16 = @intCast(@min(start + margin, limit));
            const name_end = paintTo(ctx, surface, field.label, label, row, tinted(self.strong, tint), limit);
            var value_limit = limit;
            if (field.right) |right| {
                const right_start = @max(size.width -| @as(u16, @intCast(ctx.stringWidth(right))), name_end +| right_gap);
                _ = paintTo(ctx, surface, right, right_start, row, tinted(if (field.right_attention) self.attention else self.style.quiet, tint), size.width);
                value_limit = @min(limit, right_start -| right_gap);
            }
            const value: u16 = @intCast(@min(start + layout[column].valueStart(field, self.single_column), value_limit));
            _ = paintTo(ctx, surface, field.value, value, row, tinted(self.style.ground, tint), value_limit);
            if (self.buttons) |buttons| for (buttons.rows) |button_row| {
                if (button_row.row == index) try self.drawButtons(ctx, surface, buttons, button_row, row, tinted(self.style.ground, tint), &placed);
            };
        }
        self.button_rects = placed.items;
        return surface;
    }

    fn focusedRows(self: *const KeyList) ?Block {
        const buttons = self.buttons orelse return null;
        const focused = buttons.focused orelse return null;
        for (buttons.rows) |button_row| for (button_row.controls) |control| {
            if (control.id == focused) return .{ .first = button_row.row, .end = @max(button_row.row, button_row.through orelse button_row.row) + 1 };
        };
        return null;
    }

    fn drawButtons(self: *KeyList, ctx: vxfw.DrawContext, surface: vxfw.Surface, buttons: Buttons, button_row: ButtonRow, row: u16, base: vaxis.Style, placed: *std.array_list.Managed(Placed)) std.mem.Allocator.Error!void {
        var col: u16 = @min(button_row.col, surface.size.width);
        for (button_row.controls) |control| {
            const width: u16 = @intCast(@min(ctx.stringWidth(control.label), surface.size.width));
            const start: u16 = if (control.apart) @max(col, surface.size.width - width) else col;
            const rect: Hover.Rect = .{ .row = row, .col = start, .width = @min(width, surface.size.width - start) };
            const drawn = if (control.idle) quietOn(self.style.quiet, base) else drawn: {
                const look_ = lit.control(.{ .cursor = if (buttons.focused == control.id) .enter else .none, .hovered = self.hover.contains(rect) });
                var style_ = if (look_.tint == .hover) tinted(base, self.style.hover) else base;
                if (look_.underline) style_.ul_style = .single;
                break :drawn style_;
            };
            const end = paintTo(ctx, surface, control.label, start, row, drawn, surface.size.width);
            try placed.append(.{ .rect = rect, .id = control.id, .idle = control.idle });
            col = @intCast(@min(@as(u32, end) + button_gap, surface.size.width));
        }
    }
};

fn testBlockFields(fields: []Field, blocks: []Block, count: usize) usize {
    var rows: usize = 0;
    for (0..count) |index| {
        if (index > 0) {
            fields[rows] = .{ .label = "", .value = "" };
            rows += 1;
        }
        blocks[index] = .{ .first = rows, .end = rows + 2 };
        fields[rows] = .{ .label = "name", .value = "" };
        fields[rows + 1] = .{ .label = "", .value = "status" };
        rows += 2;
    }
    return rows;
}

fn pickBack(raw: *anyopaque, entry: usize) void {
    const list: *KeyList = @ptrCast(@alignCast(raw));
    list.picked.selected = entry;
}

fn testContext(arena: *std.heap.ArenaAllocator, height: u16) vxfw.DrawContext {
    return .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{ .width = 40 }, .max = .{ .width = 40, .height = height }, .cell_size = .{} };
}

test "SUI-208 Up and Down move the selected block through zero, one, many and sixteen blocks" {
    for ([_]usize{ 0, 1, 3, 16 }) |count| {
        var fields: [48]Field = undefined;
        var blocks: [16]Block = undefined;
        const rows = testBlockFields(&fields, &blocks, count);
        var list: KeyList = .{ .fields = fields[0..rows], .blocks = blocks[0..count], .style = .{ .selection = .{ .bg = .{ .index = 2 } } } };
        list.picked.on_pick = .{ .userdata = &list, .picked = pickBack };
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        _ = try list.widget().draw(testContext(&arena, 60));
        for (0..count + 2) |step| {
            try list.widget().handleEvent(&events, .{ .key_press = .{ .codepoint = vaxis.Key.down } });
            try std.testing.expectEqual(@min(step + 1, count -| 1), list.picked.selected);
            if (count == 0) continue;
            const surface = try list.widget().draw(testContext(&arena, 60));
            const selected = blocks[list.picked.selected];
            for (selected.first..selected.end) |row| {
                try std.testing.expectEqual(list.style.selection.bg, surface.readCell(0, @intCast(row)).style.bg);
            }
        }
        for (0..count + 2) |_| try list.widget().handleEvent(&events, .{ .key_press = .{ .codepoint = vaxis.Key.up } });
        try std.testing.expectEqual(@as(usize, 0), list.picked.selected);
    }
}

test "SUI-210 a left press selects the block under the pointer through zero, one, many and sixteen blocks" {
    for ([_]usize{ 0, 1, 3, 16 }) |count| {
        var fields: [48]Field = undefined;
        var blocks: [16]Block = undefined;
        const rows = testBlockFields(&fields, &blocks, count);
        var list: KeyList = .{ .fields = fields[0..rows], .blocks = blocks[0..count] };
        list.picked.on_pick = .{ .userdata = &list, .picked = pickBack };
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        _ = try list.widget().draw(testContext(&arena, 60));
        for (blocks[0..count], 0..) |block, index| {
            list.picked.selected = 0;
            try list.widget().handleEvent(&events, .{ .mouse = .{ .button = .left, .type = .press, .mods = .{}, .row = @intCast(block.end - 1), .col = 5 } });
            try std.testing.expectEqual(index, list.picked.selected);
            list.picked.selected = 0;
            try list.widget().handleEvent(&events, .{ .mouse = .{ .button = .right, .type = .press, .mods = .{}, .row = @intCast(block.first), .col = 5 } });
            try std.testing.expectEqual(@as(usize, 0), list.picked.selected);
            if (index + 1 < count) {
                try list.widget().handleEvent(&events, .{ .mouse = .{ .button = .left, .type = .press, .mods = .{}, .row = @intCast(block.end), .col = 5 } });
                try std.testing.expectEqual(@as(usize, 0), list.picked.selected);
            }
        }
    }
}

test "consecutive moves before the next draw build on each other while the parent only records them" {
    const Record = struct {
        last: usize = 0,
        fn back(raw: *anyopaque, entry: usize) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.last = entry;
        }
    };
    var fields: [48]Field = undefined;
    var blocks: [16]Block = undefined;
    const rows = testBlockFields(&fields, &blocks, 4);
    var record: Record = .{};
    var list: KeyList = .{ .fields = fields[0..rows], .blocks = blocks[0..4] };
    list.picked.on_pick = .{ .userdata = &record, .picked = Record.back };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    _ = try list.widget().draw(testContext(&arena, 60));
    try list.widget().handleEvent(&events, .{ .key_press = .{ .codepoint = vaxis.Key.down } });
    try list.widget().handleEvent(&events, .{ .key_press = .{ .codepoint = vaxis.Key.down } });
    try std.testing.expectEqual(@as(usize, 2), record.last);
    try list.widget().handleEvent(&events, .{ .key_press = .{ .codepoint = vaxis.Key.up } });
    try std.testing.expectEqual(@as(usize, 1), record.last);
}

test "SUI-207 Down scrolls a block taller than the viewport until its last row shows" {
    const labels = [_][]const u8{ "a", "b", "c", "d", "e", "f" };
    var fields: [6]Field = undefined;
    for (&fields, labels) |*field, label| field.* = .{ .label = label, .value = "" };
    var blocks = [_]Block{.{ .first = 0, .end = 6 }};
    var list: KeyList = .{ .fields = &fields, .blocks = &blocks };
    list.picked.on_pick = .{ .userdata = &list, .picked = pickBack };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    _ = try list.widget().draw(testContext(&arena, 4));
    try list.widget().handleEvent(&events, .{ .key_press = .{ .codepoint = vaxis.Key.down } });
    try list.widget().handleEvent(&events, .{ .key_press = .{ .codepoint = vaxis.Key.down } });
    const surface = try list.widget().draw(testContext(&arena, 4));
    try std.testing.expectEqual(@as(usize, 2), list.row_offset);
    try std.testing.expectEqual(@as(usize, 0), list.picked.selected);
    try std.testing.expectEqualStrings("c", surface.readCell(1, 0).char.grapheme);
    try std.testing.expectEqualStrings("f", surface.readCell(1, 3).char.grapheme);
}

test "Panel KeyList fits measured columns and aligns values after the widest key in cells" {
    var reference: KeyList = .{ .fields = &.{
        .{ .label = "界界界", .value = "one" },
        .{ .label = "x", .value = "two" },
        .{ .label = "long", .value = "three" },
        .{ .label = "xy", .value = "four" },
    } };
    for ([_]u16{ 26, 27 }) |width| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const surface = try reference.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 4 }, .cell_size = .{} });
        const columns: usize = if (width == 27) 2 else 1;
        for ([_][]const u8{ "one", "two", "three", "four" }, 0..) |value, index| {
            const start: usize = if (columns == 2 and index % 2 == 1) 23 else 10;
            for (value, 0..) |byte, col| {
                const cell = surface.readCell(@intCast(start + col), @intCast(index / columns));
                try std.testing.expectEqualStrings(&.{byte}, cell.char.grapheme);
            }
        }
    }
}

test "Panel hover highlights a floating choice and leaves the selected one" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fixture: Fixture = .{};
    var panel: Self = .{ .props = .{ .title = "Settings", .overlay_choices = true, .choice_divider = 1, .fields = &.{.{ .label = "Format", .value = "One" }}, .userdata = &fixture, .on_activate = Fixture.activateRow, .on_pick = Fixture.pickRow, .style = .{ .ground = .{ .bg = .{ .index = 1 } }, .selection = .{ .bg = .{ .index = 2 } }, .hover = .{ .bg = .{ .index = 5 } } } } };
    panel.openChoice(&.{ "One", "Two" }, 0);
    const draw_ctx: vxfw.DrawContext = .{ .arena = a, .cell_arena = a, .min = .{}, .max = .{ .width = 46, .height = 12 }, .cell_size = .{} };
    const drawn = try panel.widget().draw(draw_ctx);
    const first = findGrapheme(drawn, "✓") orelse return error.MissingChoice;
    const second = findGrapheme(drawn, "T") orelse return error.MissingChoice;
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = a, .cmds = .empty };
    try panel.widget().handleEvent(&ctx, .{ .mouse = .{ .row = @intCast(second[1]), .col = @intCast(second[0]), .button = .none, .type = .motion, .mods = .{} } });
    const shown = try panel.widget().draw(draw_ctx);
    try std.testing.expectEqual(panel.style().hover.bg, shown.readCell(second[0], second[1]).style.bg);
    try std.testing.expectEqual(panel.style().selection.bg, shown.readCell(first[0], first[1]).style.bg);
}

test "Panel hover highlights fields choices and actions without changing keyboard state" {
    var fixture: Fixture = .{};
    var panel: Self = .{ .props = .{ .title = "Settings", .fields = &.{ .{ .label = "One", .value = "1" }, .{ .label = "Two", .value = "2" } }, .actions = &.{ "Rename", "Archive" }, .userdata = &fixture, .on_activate = Fixture.activateRow, .on_pick = Fixture.pickRow, .style = .{ .ground = .{ .bg = .{ .index = 1 } }, .selection = .{ .bg = .{ .index = 2 } }, .hover = .{ .bg = .{ .index = 5 } } } } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{ .width = 40 }, .max = .{ .width = 40, .height = 10 }, .cell_size = .{} };
    _ = try panel.widget().draw(ctx);
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    try panel.widget().handleEvent(&events, .mouse_enter);
    for ([_]struct { row: i16, col: i16 }{ .{ .row = 3, .col = 39 }, .{ .row = 4, .col = 14 } }) |point| {
        try panel.widget().handleEvent(&events, .{ .mouse = .{ .col = point.col, .row = point.row, .button = .none, .type = .motion, .mods = .{} } });
        const surface = try panel.widget().draw(ctx);
        try std.testing.expectEqual(panel.style().hover.bg, surface.readCell(@intCast(point.col), @intCast(point.row)).style.bg);
        try std.testing.expectEqual(panel.style().selection.bg, surface.readCell(39, 2).style.bg);
        try std.testing.expectEqual(@as(usize, 0), panel.cursor.selected);
        try std.testing.expectEqual(@as(?usize, null), fixture.activated);
        try std.testing.expect(panel.hover.pointing);
    }
    try panel.widget().handleEvent(&events, .mouse_leave);
    var surface = try panel.widget().draw(ctx);
    try std.testing.expectEqual(panel.style().ground.bg, surface.readCell(39, 3).style.bg);
    panel.openChoice(&.{ "First", "Second" }, 0);
    _ = try panel.widget().draw(ctx);
    try panel.widget().handleEvent(&events, .mouse_enter);
    try panel.widget().handleEvent(&events, .{ .mouse = .{ .col = 39, .row = 3, .button = .none, .type = .motion, .mods = .{} } });
    surface = try panel.widget().draw(ctx);
    try std.testing.expectEqual(panel.style().selection.bg, surface.readCell(39, 3).style.bg);
    try panel.widget().handleEvent(&events, .{ .mouse = .{ .col = 39, .row = 4, .button = .none, .type = .motion, .mods = .{} } });
    surface = try panel.widget().draw(ctx);
    try std.testing.expectEqual(panel.style().hover.bg, surface.readCell(39, 4).style.bg);
    try std.testing.expectEqual(panel.style().selection.bg, surface.readCell(39, 3).style.bg);
    try std.testing.expectEqual(@as(usize, 0), panel.cursor.choice.?.selected);
    try std.testing.expectEqual(@as(?usize, null), fixture.picked);
    try panel.widget().handleEvent(&events, .{ .mouse = .{ .col = 39, .row = 4, .button = .left, .type = .press, .mods = .{} } });
    try std.testing.expectEqual(@as(?usize, 1), fixture.picked);
    try panel.widget().handleEvent(&events, .mouse_leave);
    _ = try panel.widget().draw(ctx);
    try std.testing.expect(!panel.hover.pointing);
}

fn findGrapheme(surface: vxfw.Surface, text: []const u8) ?[2]u16 {
    for (0..surface.size.height) |row| for (0..surface.size.width) |col| {
        if (std.mem.eql(u8, surface.readCell(@intCast(col), @intCast(row)).char.grapheme, text)) return .{ @intCast(col), @intCast(row) };
    };
    return null;
}

test "Panel marks the value in force in quiet ink on its own row, and a current row that is not the cursor stays plain" {
    var panel: Self = .{ .props = .{ .title = "Settings", .fields = &.{.{ .label = "Effort", .value = "high" }}, .style = .{ .ground = .{ .bg = .{ .index = 1 } }, .selection = .{ .bg = .{ .index = 2 }, .reverse = true }, .quiet = .{ .fg = .{ .index = 3 } } } } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 40, .height = 10 }, .cell_size = .{} };
    panel.openChoice(&.{ "low", "high", "xhigh" }, 1);

    var surface = try panel.widget().draw(ctx);
    const on_cursor = findGrapheme(surface, "✓") orelse return error.TestUnexpectedResult;
    const cursor_mark = surface.readCell(on_cursor[0], on_cursor[1]).style;
    const cursor_label = surface.readCell(on_cursor[0] + 2, on_cursor[1]).style;
    try std.testing.expectEqual(panel.style().quiet.fg, cursor_mark.fg);
    try std.testing.expectEqual(panel.style().selection.bg, cursor_mark.bg);
    try std.testing.expect(cursor_mark.reverse);
    try std.testing.expectEqual(cursor_label.bg, cursor_mark.bg);
    try std.testing.expectEqual(cursor_label.reverse, cursor_mark.reverse);

    panel.selectChoice(0);
    surface = try panel.widget().draw(ctx);
    const plain_at = findGrapheme(surface, "✓") orelse return error.TestUnexpectedResult;
    const plain_mark = surface.readCell(plain_at[0], plain_at[1]).style;
    const plain_label = surface.readCell(plain_at[0] + 2, plain_at[1]).style;
    try std.testing.expectEqual(panel.style().quiet.fg, plain_mark.fg);
    try std.testing.expectEqual(panel.style().ground.bg, plain_mark.bg);
    try std.testing.expect(!plain_mark.reverse);
    try std.testing.expectEqual(panel.style().ground.bg, plain_label.bg);
    try std.testing.expect(!plain_label.reverse);
    const cursor_row = plain_at[1] - 1;
    try std.testing.expectEqualStrings(" ", surface.readCell(5, cursor_row).char.grapheme);
    try std.testing.expectEqual(panel.style().selection.bg, surface.readCell(5, cursor_row).style.bg);

    const drawn = try panel.drawChoice(ctx, 0);
    try std.testing.expectEqualStrings("✓", drawn.readCell(3, 2).char.grapheme);
    try std.testing.expectEqual(panel.style().quiet.fg, drawn.readCell(3, 2).style.fg);
    try std.testing.expectEqual(panel.style().ground.bg, drawn.readCell(3, 2).style.bg);
    try std.testing.expectEqual(panel.style().selection.bg, drawn.readCell(3, 1).style.bg);
}

test "Panel checklist marks every checked row and shares the choice guard" {
    var panel: Self = .{ .props = .{ .title = "Tools", .fields = &.{ .{ .label = "Tools", .value = "2" }, .{ .label = "Heading", .value = "", .selectable = false } } }, .cursor = .{ .selected = 1 } };
    const labels = [_][]const u8{ "bash", "web search", "skill" };
    const checked = [_]bool{ true, false, true };
    panel.openChecklist(&labels, &checked);
    try std.testing.expect(panel.cursor.choice == null);

    panel.select(0);
    panel.openChecklist(&labels, &checked);
    try std.testing.expectEqual(@as(usize, 0), panel.cursor.choice.?.selected);
    for (checked, 0..) |want, at| try std.testing.expectEqual(want, panel.cursor.choice.?.list.current.has(at));
    try std.testing.expect(!panel.cursor.choice.?.list.current.has(3));

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 40, .height = 10 }, .cell_size = .{} };
    const drawn = try panel.drawChoice(ctx, 0);
    try std.testing.expectEqualStrings("✓", drawn.readCell(3, 1).char.grapheme);
    try std.testing.expectEqualStrings(" ", drawn.readCell(3, 2).char.grapheme);
    try std.testing.expectEqualStrings("✓", drawn.readCell(3, 3).char.grapheme);
    try std.testing.expectEqualStrings("w", drawn.readCell(5, 2).char.grapheme);
}

test "SUI-247 a Panel action is underlined under the keyboard, never reversed, and only the pointer tints it" {
    var fixture: Fixture = .{};
    var panel: Self = .{ .props = .{ .title = "Settings", .fields = &.{ .{ .label = "One", .value = "1" }, .{ .label = "Two", .value = "2" } }, .actions = &.{ "Rename", "Archive" }, .userdata = &fixture, .on_activate = Fixture.activateRow, .on_pick = Fixture.pickRow, .style = .{ .ground = .{ .bg = .{ .index = 1 } }, .selection = .{ .bg = .{ .index = 2 } }, .hover = .{ .bg = .{ .index = 5 } } } } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 40, .height = 10 }, .cell_size = .{} };
    panel.cursor.selected = panel.props.fields.len;
    var surface = try panel.widget().draw(ctx);
    var at: ?[2]u16 = null;
    for (0..surface.size.height) |row| for (0..surface.size.width) |col| {
        if (at == null and std.mem.eql(u8, surface.readCell(@intCast(col), @intCast(row)).char.grapheme, "R")) at = .{ @intCast(col), @intCast(row) };
    };
    try std.testing.expect(at != null);
    const cell = at.?;
    const cursor = surface.readCell(cell[0], cell[1]).style;
    try std.testing.expect(!cursor.reverse);
    try std.testing.expectEqual(vaxis.Style.Underline.single, cursor.ul_style);
    try std.testing.expectEqual(panel.style().ground.bg, cursor.bg);

    panel.cursor.selected = 0;
    surface = try panel.widget().draw(ctx);
    const plain = surface.readCell(cell[0], cell[1]).style;
    try std.testing.expect(!plain.reverse);
    try std.testing.expectEqual(vaxis.Style.Underline.off, plain.ul_style);
    try std.testing.expectEqual(panel.style().ground.bg, plain.bg);

    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    try panel.widget().handleEvent(&events, .mouse_enter);
    try panel.widget().handleEvent(&events, .{ .mouse = .{ .col = @intCast(cell[0]), .row = @intCast(cell[1]), .button = .none, .type = .motion, .mods = .{} } });
    surface = try panel.widget().draw(ctx);
    const pointed = surface.readCell(cell[0], cell[1]).style;
    try std.testing.expect(!pointed.reverse);
    try std.testing.expectEqual(panel.style().hover.bg, pointed.bg);
    try std.testing.expectEqual(@as(usize, 0), panel.cursor.selected);
}

test "Panel choice-only renders title checked rows and bounded natural content without page chrome" {
    var fixture: Fixture = .{};
    var panel: Self = .{ .props = .{ .title = "Settings must not appear", .fields = &.{ .{ .label = "Hidden", .value = "hidden" }, .{ .label = "Effort", .value = "high" } }, .actions = &.{"No action"}, .userdata = &fixture, .on_pick = Fixture.pickRow }, .cursor = .{ .selected = 1 } };
    panel.openChoice(&.{ "low", "high", "xhigh" }, 1);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 46, .height = 30 }, .cell_size = .{} };
    const drawn = try panel.drawChoice(ctx, 1);
    try std.testing.expectEqual(@as(u16, 4), drawn.size.height);
    try std.testing.expectEqualStrings("E", drawn.readCell(1, 0).char.grapheme);
    try std.testing.expectEqualStrings("✓", drawn.readCell(3, 2).char.grapheme);
    try std.testing.expectEqualStrings("h", drawn.readCell(5, 2).char.grapheme);
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    try panel.choiceEvent(&events, .{ .mouse = .{ .button = .left, .type = .press, .mods = .{}, .row = 3, .col = 2 } }, 1);
    try std.testing.expectEqual(@as(?usize, 1), fixture.picked_field);
    try std.testing.expectEqual(@as(?usize, 2), fixture.picked);
    for ([_]u16{ 0, 1, 2, 3, 46 }) |width| for (0..8) |height| {
        panel.openChoice(&.{ "low", "high", "xhigh" }, 1);
        const tiny = try panel.drawChoice(ctx.withConstraints(.{}, .{ .width = width, .height = @intCast(height) }), 1);
        try std.testing.expect(tiny.size.height <= height);
        try std.testing.expect(tiny.size.width <= width);
        for (tiny.children) |child| {
            try std.testing.expect(child.origin.row + child.surface.size.height <= tiny.size.height);
            try std.testing.expect(child.origin.col + child.surface.size.width <= tiny.size.width);
        }
    };
}

test "Panel choice-only outcome navigation never activates hidden fields" {
    var fixture: Fixture = .{};
    var panel: Self = .{ .props = .{ .title = "Settings", .fields = &.{ .{ .label = "Permissions", .value = "ask" }, .{ .label = "Effort", .value = "high", .tail = " · couldn't save" }, .{ .label = "Notifications", .value = "on" } }, .userdata = &fixture, .on_activate = Fixture.activateRow }, .cursor = .{ .selected = 1 } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    for ([_]u21{ vaxis.Key.up, vaxis.Key.down }) |key| {
        try panel.choiceEvent(&ctx, .{ .key_press = .{ .codepoint = key } }, 1);
        try std.testing.expectEqual(@as(usize, 1), panel.cursor.selected);
        try panel.choiceEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.enter } }, 1);
        try std.testing.expectEqual(@as(?usize, 1), fixture.activated);
    }
    for ([_]vaxis.Mouse.Button{ .wheel_up, .wheel_down }) |button| {
        try panel.choiceEvent(&ctx, .{ .mouse = .{ .button = button, .type = .press, .mods = .{}, .row = 1, .col = 0 } }, 1);
        try std.testing.expectEqual(@as(usize, 1), panel.cursor.selected);
        try panel.choiceEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.enter } }, 1);
        try std.testing.expectEqual(@as(?usize, 1), fixture.activated);
    }
    panel.cursor.selected = 2;
    try panel.choiceEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.enter } }, 1);
    try std.testing.expectEqual(@as(?usize, 1), fixture.activated);
}

test "Panel retained standalone fields share field targets hover and clipping with full pages" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    const draw_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{ .width = 46 }, .max = .{ .width = 46, .height = 8 }, .cell_size = .{} };
    for ([_]bool{ false, true }) |standalone| for ([_]bool{ false, true }) |selectable_field| {
        var fixture: Fixture = .{};
        var panel: Self = .{ .props = .{ .title = "Settings", .fields = &.{ .{ .label = "Hidden", .value = "never" }, .{ .label = "Effort", .value = "high", .tail = " · couldn't save", .selectable = selectable_field } }, .userdata = &fixture, .on_activate = Fixture.activateRow, .style = .{ .hover = .{ .ul_style = .single } } }, .cursor = .{ .selected = 0 } };
        const row: u16 = if (standalone) 1 else 3;
        _ = if (standalone) try panel.drawChoice(draw_ctx, 1) else try panel.widget().draw(draw_ctx);
        if (standalone) try panel.choiceEvent(&events, .{ .mouse = .{ .col = 45, .row = @intCast(row), .button = .none, .type = .motion, .mods = .{} } }, 1) else try panel.widget().handleEvent(&events, .{ .mouse = .{ .col = 45, .row = @intCast(row), .button = .none, .type = .motion, .mods = .{} } });
        const hovered = if (standalone) try panel.drawChoice(draw_ctx, 1) else try panel.widget().draw(draw_ctx);
        try std.testing.expectEqual(if (selectable_field) panel.style().hover.ul_style else panel.style().ground.ul_style, hovered.readCell(45, row).style.ul_style);
        try std.testing.expectEqual(@as(?usize, null), fixture.activated);
        if (standalone) try panel.choiceEvent(&events, .{ .mouse = .{ .col = 45, .row = @intCast(row), .button = .left, .type = .release, .mods = .{} } }, 1) else try panel.widget().handleEvent(&events, .{ .mouse = .{ .col = 45, .row = @intCast(row), .button = .left, .type = .release, .mods = .{} } });
        try std.testing.expectEqual(@as(?usize, null), fixture.activated);
        if (standalone) try panel.choiceEvent(&events, .{ .mouse = .{ .col = 45, .row = @intCast(row), .button = .left, .type = .press, .mods = .{} } }, 1) else try panel.widget().handleEvent(&events, .{ .mouse = .{ .col = 45, .row = @intCast(row), .button = .left, .type = .press, .mods = .{} } });
        try std.testing.expectEqual(if (selectable_field) @as(?usize, 1) else null, fixture.activated);
    };
    for ([_]u16{ 0, 1, 2, 46, 140 }) |width| for ([_]u16{ 0, 1, 2, 8 }) |height| {
        var fixture: Fixture = .{};
        var panel: Self = .{ .props = .{ .title = "Settings", .fields = &.{ .{ .label = "Hidden", .value = "never" }, .{ .label = "Model", .value = "unavailable", .tail = " · couldn't read settings" } }, .userdata = &fixture, .on_activate = Fixture.activateRow }, .cursor = .{ .selected = 0 } };
        _ = try panel.drawChoice(draw_ctx, 1);
        const drawn = try panel.drawChoice(draw_ctx.withConstraints(.{ .width = width }, .{ .width = width, .height = height }), 1);
        const actionable = width > 0 and height > 1;
        try std.testing.expectEqual(@as(usize, @intFromBool(actionable)), panel.targets.len);
        for (drawn.buffer, 0..) |cell, at| try std.testing.expect(at % @max(width, 1) + cell.char.width <= width);
        try panel.choiceEvent(&events, .{ .mouse = .{ .col = 0, .row = 1, .button = .left, .type = .press, .mods = .{} } }, 1);
        try std.testing.expectEqual(if (actionable) @as(?usize, 1) else null, fixture.activated);
        if (!actionable) continue;
        fixture.activated = null;
        panel.openChoice(&.{ "one", "two" }, 0);
        _ = try panel.drawChoice(draw_ctx.withConstraints(.{ .width = width }, .{ .width = width, .height = height }), 1);
        try std.testing.expect(panel.cursorShown());
        try std.testing.expectEqual(0, panel.targets.len);
        panel.closeChoice();
        _ = try panel.drawChoice(draw_ctx.withConstraints(.{ .width = width }, .{ .width = width, .height = 1 }), 1);
        try std.testing.expectEqual(@as(usize, 0), panel.targets.len);
        try panel.choiceEvent(&events, .{ .mouse = .{ .col = 0, .row = 1, .button = .left, .type = .press, .mods = .{} } }, 1);
        try std.testing.expectEqual(@as(?usize, null), fixture.activated);
    };
}

test "Panel explicit choice scope never persists into normal page events or drawing" {
    var fixture: Fixture = .{};
    var panel: Self = .{ .props = .{ .title = "Settings", .fields = &.{ .{ .label = "Model", .value = "model" }, .{ .label = "Effort", .value = "high" } }, .userdata = &fixture, .on_activate = Fixture.activateRow } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 46, .height = 8 }, .cell_size = .{} };
    _ = try panel.drawChoice(ctx, 1);
    try panel.choiceEvent(&events, .{ .key_press = .{ .codepoint = vaxis.Key.enter } }, 1);
    try std.testing.expectEqual(@as(?usize, 1), fixture.activated);
    const page = try panel.widget().draw(ctx);
    try std.testing.expectEqualStrings("─", page.readCell(0, 0).char.grapheme);
    try std.testing.expectEqualStrings("M", page.readCell(3, 2).char.grapheme);
    try pressKey(&panel, &events, vaxis.Key.up);
    try pressKey(&panel, &events, vaxis.Key.enter);
    try std.testing.expectEqual(@as(?usize, 0), fixture.activated);
    try panel.choiceEvent(&events, .{ .key_press = .{ .codepoint = vaxis.Key.enter } }, 1);
    try std.testing.expectEqual(@as(?usize, 1), fixture.activated);
}

test "Panel centres a dialog's title and subtitle and keeps settings headings left" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{ .width = 40 }, .max = .{ .width = 40, .height = 10 }, .cell_size = .{} };
    for ([_]bool{ false, true }) |centered| for ([_]u16{ 0, 1, 2, 7, 8, 12, 13, 40 }) |width| {
        var panel: Self = .{ .props = .{ .title = "Welcome", .subtitle = "Sign in.", .centered_heading = centered, .top_rule = false, .actions = &.{"Close"} } };
        const surface = try panel.widget().draw(ctx.withConstraints(.{ .width = width }, .{ .width = width, .height = 10 }));
        if (width < 12) continue;
        const title_col: u16 = if (centered) @max(1, (width - 7) / 2) else 1;
        try std.testing.expectEqualStrings("W", surface.readCell(title_col, 0).char.grapheme);
        try std.testing.expect(surface.readCell(title_col, 0).style.bold);
        const subtitle = surface.children[0];
        try std.testing.expectEqual(@as(i17, if (centered) 1 else 3), subtitle.origin.col);
        var row: [64]u8 = undefined;
        var len: usize = 0;
        for (0..subtitle.surface.size.width) |col| {
            const glyph = subtitle.surface.readCell(@intCast(col), 0).char.grapheme;
            const byte: u8 = if (glyph.len == 0) ' ' else glyph[0];
            row[len] = byte;
            len += 1;
        }
        const start = std.mem.indexOf(u8, row[0..len], "Sign in.").?;
        if (centered) try std.testing.expectEqual((width - 2 - 8) / 2, start) else try std.testing.expectEqual(@as(usize, 0), start);
    };
}

test "Panel subtitle and visible field projection share actual bounded body geometry" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 46, .height = 12 }, .cell_size = .{} };
    var panel: Self = .{ .props = .{ .title = "Sign in", .subtitle = "Choose an account.", .fields = &.{ .{ .label = "Account", .value = "ChatGPT" }, .{ .label = "Code", .value = "ABCD-1234", .selectable = false } }, .actions = &.{"[ Close ]"}, .action_gap = 1 } };
    const full = try panel.widget().draw(ctx);
    try std.testing.expectEqual(@as(?u16, 4), panel.fieldRow(0));
    try std.testing.expectEqual(@as(?u16, 5), panel.fieldRow(1));
    try std.testing.expectEqualStrings("C", full.readCell(3, 5).char.grapheme);
    try std.testing.expectEqual(@as(usize, 2), panel.targets.len);
    try std.testing.expectEqual(@as(u16, 7), panel.targets[1].row);
    try std.testing.expectEqual(@as(usize, 2), panel.targets[1].index);
    try std.testing.expectEqual(@as(usize, 1), full.children.len);
    try std.testing.expectEqual(@as(i17, 2), full.children[0].origin.row);
    for ([_]u16{ 0, 1, 2, 3, 4, 19, 46 }) |width| for (0..13) |height| {
        panel.cursor.selected = 2;
        const value = try panel.widget().draw(ctx.withConstraints(.{}, .{ .width = width, .height = @intCast(height) }));
        for (value.children) |child| {
            try std.testing.expect(child.origin.row >= 0 and child.origin.col >= 0);
            try std.testing.expect(child.origin.row + child.surface.size.height <= value.size.height);
            try std.testing.expect(child.origin.col + child.surface.size.width <= value.size.width);
        }
        for (panel.targets) |target| try std.testing.expect(target.row < value.size.height and target.start < target.end and target.end <= value.size.width);
        for (0..panel.props.fields.len) |index| if (panel.fieldRow(index)) |row| {
            try std.testing.expect(width > 0 and row < value.size.height);
            if (width > 3) try std.testing.expectEqualStrings(if (index == 0) "A" else "C", value.readCell(3, row).char.grapheme);
        };
        if (width == 0 or height <= 2) try std.testing.expect(panel.fieldRow(0) == null and panel.fieldRow(1) == null);
    };
    _ = try panel.drawChoice(ctx, 0);
    try std.testing.expect(panel.fieldRow(0) == null and panel.fieldRow(1) == null);
    var untitled_props = panel.props;
    untitled_props.subtitle = null;
    panel.present(untitled_props);
    panel.cursor.selected = 0;
    panel.scroll = 0;
    _ = try panel.widget().draw(ctx);
    try std.testing.expectEqual(@as(?u16, 2), panel.fieldRow(0));
}

test "Panel optional title row moves fields and preserves top rule" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 46, .height = 12 }, .cell_size = .{} };
    var panel: Self = .{ .props = .{ .title = "Title", .fields = &.{.{ .label = "Field", .value = "Value" }} } };
    for ([_]bool{ false, true }) |rule| {
        var next = panel.props;
        next.top_rule = rule;
        next.show_title = true;
        panel.present(next);
        const titled = try panel.widget().draw(ctx);
        const titled_height = titled.size.height;
        next.show_title = false;
        panel.present(next);
        const compact = try panel.widget().draw(ctx);
        try std.testing.expectEqual(titled_height - 1, compact.size.height);
        try std.testing.expectEqual(@as(?u16, @intFromBool(rule)), panel.fieldRow(0));
        try std.testing.expectEqualStrings("F", compact.readCell(3, @intFromBool(rule)).char.grapheme);
        if (rule) try std.testing.expectEqualStrings("─", compact.readCell(0, 0).char.grapheme);
    }
}

test "Panel hosted top rule option preserves title subtitle and bounded field targets" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{ .width = 46 }, .max = .{ .width = 46, .height = 12 }, .cell_size = .{} };
    var fixture: Fixture = .{};
    var panel: Self = .{ .props = .{ .title = "Settings", .subtitle = "Choose an account.", .top_rule = false, .fields = &.{.{ .label = "Account", .value = "ChatGPT" }}, .userdata = &fixture, .on_activate = Fixture.activateRow } };
    const hosted = try panel.widget().draw(ctx);
    try std.testing.expectEqualStrings("S", hosted.readCell(1, 0).char.grapheme);
    try std.testing.expectEqualStrings(" ", hosted.readCell(0, 0).char.grapheme);
    try std.testing.expectEqual(@as(?u16, 3), panel.fieldRow(0));
    try std.testing.expectEqual(@as(i17, 1), hosted.children[0].origin.row);
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    try panel.widget().handleEvent(&events, .{ .mouse = .{ .col = 45, .row = 3, .button = .left, .type = .press, .mods = .{} } });
    try std.testing.expectEqual(@as(?usize, 0), fixture.activated);
    var standalone_props = panel.props;
    standalone_props.top_rule = true;
    panel.present(standalone_props);
    const standalone = try panel.widget().draw(ctx);
    try std.testing.expectEqualStrings("─", standalone.readCell(0, 0).char.grapheme);
    try std.testing.expectEqual(hosted.size.height + 1, standalone.size.height);
    var hosted_props = panel.props;
    hosted_props.top_rule = false;
    panel.present(hosted_props);
    for ([_]u16{ 0, 1, 2, 3, 46 }) |width| for (0..8) |height| {
        const drawn = try panel.widget().draw(ctx.withConstraints(.{ .width = width }, .{ .width = width, .height = @intCast(height) }));
        for (panel.targets) |target| try std.testing.expect(target.row < drawn.size.height and target.start < target.end and target.end <= drawn.size.width);
        for (drawn.children) |child| {
            try std.testing.expect(child.origin.row >= 0 and child.origin.col >= 0);
            try std.testing.expect(child.origin.row + child.surface.size.height <= drawn.size.height);
            try std.testing.expect(child.origin.col + child.surface.size.width <= drawn.size.width);
        }
    };
    var no_subtitle_props = panel.props;
    no_subtitle_props.subtitle = null;
    panel.present(no_subtitle_props);
    const compact = try panel.widget().draw(ctx.withConstraints(.{ .width = 46 }, .{ .width = 46, .height = 2 }));
    try std.testing.expectEqual(@as(?u16, 1), panel.fieldRow(0));
    try std.testing.expectEqualStrings("A", compact.readCell(3, 1).char.grapheme);
}

test "SUI-184 a Panel keeps its selection and open choice fitted to its inputs, selects only a selectable row and highlights only a label of an open choice" {
    const fields = [_]Field{
        .{ .label = "a", .value = "1" },
        .{ .label = "b", .value = "2", .selectable = false },
        .{ .label = "c", .value = "3", .visible = false },
        .{ .label = "d", .value = "4" },
    };
    var panel: Self = .{};

    panel.present(.{ .fields = &fields, .actions = &.{"Save"} });
    for ([_]struct { at: usize, want: usize }{
        .{ .at = 3, .want = 3 },
        .{ .at = 1, .want = 3 },
        .{ .at = 2, .want = 3 },
        .{ .at = 4, .want = 4 },
        .{ .at = 5, .want = 4 },
        .{ .at = 0, .want = 0 },
    }) |row| {
        panel.select(row.at);
        try std.testing.expectEqual(row.want, panel.selectedIndex());
    }

    panel.selectChoice(1);
    try std.testing.expect(panel.cursor.choice == null);
    panel.select(3);
    panel.openChoice(&.{ "x", "y" }, null);
    panel.selectChoice(1);
    try std.testing.expectEqual(@as(usize, 1), panel.cursor.choice.?.selected);
    panel.selectChoice(2);
    try std.testing.expectEqual(@as(usize, 1), panel.cursor.choice.?.selected);
    panel.closeChoice();

    panel.openChoice(&.{ "x", "y" }, null);
    panel.select(4);
    panel.present(.{ .fields = fields[0..4], .actions = &.{"Save"} });
    try std.testing.expect(panel.cursor.choice != null);
    try std.testing.expectEqual(@as(usize, 4), panel.selectedIndex());
    panel.present(.{ .fields = fields[0..3] });
    try std.testing.expect(panel.cursor.choice == null);
    try std.testing.expectEqual(@as(usize, 2), panel.selectedIndex());
    panel.present(.{});
    try std.testing.expectEqual(@as(usize, 0), panel.selectedIndex());
    try std.testing.expectEqual(@as(usize, 0), panel.props.fields.len);
}

test "a naturally sized panel is as wide as its widest row and as tall as its rows, and never wider than its room" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const Case = struct { fields: []const Field, actions: []const []const u8 = &.{}, stacked: bool = false, want: u16 };
    const cases = [_]Case{
        .{ .fields = &.{ .{ .label = "Model", .value = "gpt" }, .{ .label = "Folder", .value = "/home/someone" } }, .want = value_column + 13 + 1 + RowInset.right },
        .{ .fields = &.{ .{ .label = "Model", .value = "gpt", .tail = " · high" }, .{ .label = "Hidden", .value = "a very long hidden value", .visible = false } }, .want = value_column + 10 + 1 + RowInset.right },
        .{ .fields = &.{}, .actions = &.{ "Rename chat", "Archive" }, .want = 3 + 11 + 5 + 7 + RowInset.right },
        .{ .fields = &.{}, .actions = &.{ "Rename chat", "Archive" }, .stacked = true, .want = 3 + 11 + RowInset.right },
    };
    for (cases) |case| for ([_]u16{ 20, 72, 200 }) |room| {
        var panel: Self = .{ .props = .{ .title = "Rui", .top_rule = false, .bottom_gap = true, .fields = case.fields, .actions = case.actions, .stacked_actions = case.stacked, .action_gap = 1 } };
        const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = room, .height = 30 }, .cell_size = .{} };
        const surface = try panel.widget().draw(ctx);
        try std.testing.expectEqual(@min(room, case.want), surface.size.width);
        try std.testing.expect(surface.size.height < 30);
        panel.props.bottom_gap = false;
        const tight = try panel.widget().draw(ctx);
        try std.testing.expectEqual(surface.size.height - 1, tight.size.height);
    };
}

test "Panel idle actions keep their columns, take quiet ink, and never take the cursor, a click or a hover" {
    const actions: []const []const u8 = &.{ "Add", "Edit", "Remove" };
    const size: vxfw.DrawContext = .{ .arena = undefined, .cell_arena = undefined, .min = .{}, .max = .{ .width = 46, .height = 8 }, .cell_size = .{} };
    for ([_]bool{ false, true }) |stacked| for ([_]u8{ 0b000, 0b001, 0b010, 0b100, 0b110, 0b111 }) |mask| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var draw_ctx = size;
        draw_ctx.arena = arena.allocator();
        draw_ctx.cell_arena = arena.allocator();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        var fixture: Fixture = .{};
        var plain: Self = .{ .props = .{ .title = "Title", .fields = &.{.{ .label = "One", .value = "1" }}, .actions = actions, .stacked_actions = stacked } };
        var panel: Self = .{ .props = .{ .title = "Title", .fields = &.{.{ .label = "One", .value = "1" }}, .actions = actions, .stacked_actions = stacked, .idle_actions = mask, .userdata = &fixture, .on_activate = Fixture.activateRow } };
        const before = try plain.widget().draw(draw_ctx);
        const drawn = try panel.widget().draw(draw_ctx);
        for (before.buffer, drawn.buffer) |want, got| try std.testing.expectEqualStrings(want.char.grapheme, got.char.grapheme);
        for (actions, 0..) |label, at| {
            const idle = mask & (@as(u8, 1) << @intCast(at)) != 0;
            const where: struct { col: u16, row: u16 } = found: for (0..drawn.size.height) |row| {
                for (0..drawn.size.width) |col| if (std.mem.eql(u8, drawn.readCell(@intCast(col), @intCast(row)).char.grapheme, label[0..1]) and
                    std.mem.eql(u8, drawn.readCell(@intCast(col + 1), @intCast(row)).char.grapheme, label[1..2]))
                    break :found .{ .col = @intCast(col), .row = @intCast(row) };
            } else return error.TestUnexpectedResult;
            if (idle) try std.testing.expectEqual(quietOn(panel.style().quiet, panel.style().ground), drawn.readCell(where.col, where.row).style);
            fixture.activated = null;
            try panel.widget().handleEvent(&ctx, .{ .mouse = .{ .button = .none, .type = .motion, .mods = .{}, .row = @intCast(where.row), .col = @intCast(where.col) } });
            try std.testing.expect(panel.hover.pointing != idle);
            try panel.widget().handleEvent(&ctx, .{ .mouse = .{ .button = .left, .type = .press, .mods = .{}, .row = @intCast(where.row), .col = @intCast(where.col) } });
            try std.testing.expectEqual(@as(?usize, if (idle) null else 1 + at), fixture.activated);
        }
        for ([_]u21{ vaxis.Key.down, vaxis.Key.up }) |key| for (0..6) |_| {
            try pressKey(&panel, &ctx, key);
            try std.testing.expect(panel.selectable(panel.cursor.selected));
        };
    };
}

test "Panel floating list covers the rows below without moving them, keeps the panel's size, and alone takes the pointer" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const draw_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 46, .height = 20 }, .cell_size = .{} };
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    var fixture: Fixture = .{};
    const fields: []const Field = &.{ .{ .label = "Pick", .value = "B" }, .{ .label = "Later", .value = "x", .quiet = true, .selectable = false }, .{ .label = "Last", .value = "y" } };
    const labels: []const []const u8 = &.{ "A", "B", "C" };
    var panel: Self = .{ .props = .{ .show_title = false, .top_rule = false, .overlay_choices = true, .reserve_rows = 5, .status = "Status", .action_gap = 1, .fields = fields, .actions = &.{"Save"}, .userdata = &fixture, .on_activate = Fixture.activateRow, .on_pick = Fixture.pickRow } };
    const closed = try panel.widget().draw(draw_ctx);
    try std.testing.expectEqual(@as(u16, 7), closed.size.height);
    try std.testing.expectEqual(quietOn(panel.style().quiet, panel.style().ground), closed.readCell(3, 1).style);
    panel.openChoice(labels, 1);
    const open = try panel.widget().draw(draw_ctx);
    try std.testing.expectEqual(closed.size, open.size);
    try std.testing.expectEqualStrings("P", open.readCell(3, 0).char.grapheme);
    try std.testing.expectEqualStrings("L", open.readCell(3, 1).char.grapheme);
    try std.testing.expectEqualStrings("│", open.readCell(floating_left, 1).char.grapheme);
    try std.testing.expectEqualStrings("A", open.readCell(value_column, 1).char.grapheme);
    try std.testing.expectEqualStrings("✓", open.readCell(value_column - 2, 2).char.grapheme);
    try std.testing.expectEqualStrings("│", open.readCell(value_column + 2, 3).char.grapheme);
    try std.testing.expectEqualStrings("S", open.readCell(3, 4).char.grapheme);
    try std.testing.expectEqualStrings("╰", open.readCell(floating_left, 4).char.grapheme);
    try std.testing.expectEqualStrings("╯", open.readCell(value_column + 2, 4).char.grapheme);
    try std.testing.expectEqual(labels.len, panel.focusTargets().len);
    try std.testing.expectEqual(0, panel.targets.len);
    try panel.widget().handleEvent(&ctx, .{ .mouse = .{ .button = .left, .type = .press, .mods = .{}, .row = 3, .col = value_column } });
    try std.testing.expectEqual(@as(?usize, 2), fixture.picked);
    panel.openChoice(labels, 1);
    _ = try panel.widget().draw(draw_ctx);
    fixture.picked = null;
    try panel.widget().handleEvent(&ctx, .{ .mouse = .{ .button = .left, .type = .press, .mods = .{}, .row = 0, .col = 3 } });
    try std.testing.expect(!panel.choosing());
    try std.testing.expectEqual(@as(?usize, null), fixture.picked);
}

test "Panel floating list moves left so its widest label shows whole, and stays at the value column when it fits" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var fixture: Fixture = .{};
    const fields: []const Field = &.{ .{ .label = "Pick", .value = "A" }, .{ .label = "Later", .value = "x" }, .{ .label = "Last", .value = "y" } };
    const Case = struct { width: u16, labels: []const []const u8, text: u16 };
    for ([_]Case{
        .{ .width = 46, .labels = &.{ "A", "B" }, .text = value_column },
        .{ .width = 46, .labels = &.{ "A", "Twenty-four columns wide" }, .text = value_column },
        .{ .width = 40, .labels = &.{ "A", "Twenty-four columns wide" }, .text = 40 - 2 - 24 },
        .{ .width = 30, .labels = &.{ "A", "Twenty-four columns wide" }, .text = value_column - floating_left + 1 },
    }) |case| {
        const draw_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = case.width, .height = 20 }, .cell_size = .{} };
        var panel: Self = .{ .props = .{ .show_title = false, .top_rule = false, .overlay_choices = true, .reserve_rows = 5, .status = "Status", .action_gap = 1, .fields = fields, .actions = &.{"Save"}, .userdata = &fixture, .on_activate = Fixture.activateRow, .on_pick = Fixture.pickRow } };
        panel.openChoice(case.labels, 0);
        const open = try panel.widget().draw(draw_ctx);
        const wide = case.labels[1];
        const shown = @min(wide.len, open.size.width -| 1 -| case.text);
        for (wide[0..shown], 0..) |byte, at| try std.testing.expectEqual(byte, open.readCell(@intCast(case.text + at), 2).char.grapheme[0]);
        try std.testing.expectEqualStrings("✓", open.readCell(case.text - 2, 1).char.grapheme);
        try std.testing.expectEqualStrings("│", open.readCell(case.text - (value_column - floating_left), 1).char.grapheme);
        if (case.text + wide.len < open.size.width) try std.testing.expectEqual(wide.len, shown);
    }
}

test "KeyList buttons sit on their rows, apart at the right end, a click presses a live one and never an idle one, and the focused one is underlined" {
    const Presses = struct {
        last: ?usize = null,
        fn pressed(raw: *anyopaque, _: *vxfw.EventContext, id: usize) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.last = id;
        }
    };
    var presses: Presses = .{};
    var fields: [48]Field = undefined;
    var blocks: [16]Block = undefined;
    var rows = testBlockFields(&fields, &blocks, 2);
    fields[1] = .{ .label = "", .value = "" };
    fields[rows] = .{ .label = "", .value = "" };
    rows += 1;
    for ([_][3]bool{ .{ false, false, false }, .{ false, true, false }, .{ true, true, true } }) |idle| for ([_]?usize{ null, 10, 12, 20 }) |focused| {
        const controls = [_]KeyList.Control{ .{ .label = "Edit", .id = 10, .idle = idle[0] }, .{ .label = "Check", .id = 11, .idle = idle[1] }, .{ .label = "Remove", .id = 12, .idle = idle[2], .apart = true } };
        const page = [_]KeyList.Control{.{ .label = "Add", .id = 20 }};
        const button_rows = [_]KeyList.ButtonRow{ .{ .row = 1, .col = 3, .controls = &controls }, .{ .row = rows - 1, .col = 1, .controls = &page } };
        var list: KeyList = .{ .fields = fields[0..rows], .blocks = blocks[0..2], .style = .{ .quiet = .{ .fg = .{ .index = 8 } } }, .buttons = .{ .rows = &button_rows, .focused = focused, .userdata = &presses, .pressed = Presses.pressed } };
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        const surface = try list.widget().draw(testContext(&arena, 20));
        try std.testing.expectEqual(controls.len + page.len, list.button_rects.len);
        try std.testing.expectEqual(@as(i17, 3), list.button_rects[0].rect.col);
        try std.testing.expectEqual(@as(i17, surface.size.width - 6), list.button_rects[2].rect.col);
        try std.testing.expectEqual(@as(i17, 1), list.button_rects[3].rect.col);
        for (list.button_rects) |placed| {
            const label = for (controls ++ page) |control| {
                if (control.id == placed.id) break control.label;
            } else unreachable;
            const col: u16 = @intCast(placed.rect.col);
            const row: u16 = @intCast(placed.rect.row);
            try std.testing.expectEqualStrings(label[0..1], surface.readCell(col, row).char.grapheme);
            const cell = surface.readCell(col, row).style;
            if (placed.idle) try std.testing.expectEqual(list.style.quiet.fg, cell.fg);
            try std.testing.expectEqual(!placed.idle and focused == placed.id, cell.ul_style == .single);
            presses.last = null;
            try list.widget().handleEvent(&events, .{ .mouse = .{ .button = .left, .type = .press, .mods = .{}, .row = @intCast(row), .col = @intCast(col) } });
            try std.testing.expectEqual(if (placed.idle) null else @as(?usize, placed.id), presses.last);
            try std.testing.expectEqual(@as(usize, 0), list.picked.selected);
        }
    };
}

test "a list taller than its box keeps the focused button and the rows it reports into on screen, and a pinned notice on the bottom line" {
    const Ignore = struct {
        fn pressed(_: *anyopaque, _: *vxfw.EventContext, _: usize) !void {}
    };
    var ignore: u8 = 0;
    var fields: [64]Field = undefined;
    var blocks: [16]Block = undefined;
    for ([_]usize{ 0, 3, 7 }) |selected| for ([_]?usize{ null, 10, 20, 30 }) |focused| for ([_]bool{ false, true }) |pin| {
        var rows = testBlockFields(&fields, &blocks, 8);
        fields[blocks[selected].end - 1] = .{ .label = "", .value = "" };
        const tail = [_]Field{ .{ .label = "", .value = "" }, .{ .label = "", .value = "" }, .{ .label = "", .value = "" }, .{ .label = "Host", .value = "" }, .{ .label = "", .value = "" }, .{ .label = "", .value = "  restarted" }, .{ .label = "", .value = "" }, .{ .label = "", .value = "notice" } };
        @memcpy(fields[rows .. rows + tail.len], &tail);
        const add_row = rows + 1;
        const restart_row = rows + 4;
        rows += tail.len;
        const edit = [_]KeyList.Control{.{ .label = "Edit", .id = 10 }};
        const add = [_]KeyList.Control{.{ .label = "Add", .id = 20 }};
        const restart = [_]KeyList.Control{.{ .label = "Restart", .id = 30 }};
        const button_rows = [_]KeyList.ButtonRow{ .{ .row = blocks[selected].end - 1, .col = 3, .controls = &edit }, .{ .row = add_row, .col = 1, .controls = &add }, .{ .row = restart_row, .col = 3, .controls = &restart, .through = restart_row + 1 } };
        var list: KeyList = .{ .fields = fields[0..rows], .blocks = blocks[0..8], .pin_last = pin, .picked = .{ .selected = selected }, .buttons = .{ .rows = &button_rows, .focused = focused, .userdata = &ignore, .pressed = Ignore.pressed } };
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const height = 8;
        const surface = try list.widget().draw(testContext(&arena, height));
        var text: std.array_list.Managed(u8) = .init(arena.allocator());
        for (0..height) |row| {
            for (0..surface.size.width) |col| try text.appendSlice(surface.readCell(@intCast(col), @intCast(row)).char.grapheme);
            try text.append('\n');
        }
        try std.testing.expectEqual(selected, list.picked.selected);
        if (focused) |id| {
            const placed = for (list.button_rects) |placed| {
                if (placed.id == id) break placed;
            } else return error.FocusedButtonOffScreen;
            if (pin) try std.testing.expect(placed.rect.row < height - 1);
            if (id == 30) try std.testing.expect(std.mem.indexOf(u8, text.items, "restarted") != null);
        } else try std.testing.expect(list.hover.targets[selected].height > 0);
        const last_line = text.items[(height - 1) * (surface.size.width + 1) ..];
        if (pin) try std.testing.expect(std.mem.indexOf(u8, last_line, "notice") != null);
    };
}
