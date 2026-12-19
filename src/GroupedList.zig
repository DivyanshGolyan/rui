const std = @import("std");
const Caps = @import("terminal.zig").Caps;
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const Self = @This();
const overview_view = @import("overview_view.zig");
const widget_style = @import("widget_style.zig");
const List = @import("widgets/List.zig").List(overview_view.Target);
const RowInset = @import("widgets/RowInset.zig");
const lit = @import("widgets/lit.zig");
const Background = @import("overview_style.zig").Background;

pub const Segment = overview_view.Segment;
pub const Target = overview_view.Target;
pub const Region = overview_view.Region;
pub const Row = struct {
    marked: bool = false,
    segments: []const Segment,
    excerpt: ?[]const Segment = null,
    heading: bool = false,
    date: bool = false,
    target: ?Target = null,
    alternate_target: ?Target = null,
    regions: []const Region = &.{},
};

pub const Rows = struct {
    userdata: *const anyopaque,
    count: u32,
    countFromFn: ?*const fn (*const anyopaque, u32) u32 = null,
    findFn: ?*const fn (*const anyopaque, Target) ?u32 = null,
    rowFn: *const fn (userdata: *const anyopaque, index: usize, arena: std.mem.Allocator) std.mem.Allocator.Error!Row,

    pub const none: Rows = .{ .userdata = undefined, .count = 0, .rowFn = undefined };

    pub fn of(rows: *const []const Row) Rows {
        return .{ .userdata = @ptrCast(rows), .count = @intCast(rows.len), .rowFn = struct {
            fn at(userdata: *const anyopaque, index: usize, _: std.mem.Allocator) std.mem.Allocator.Error!Row {
                const all: *const []const Row = @ptrCast(@alignCast(userdata));
                return all.*[index];
            }
        }.at };
    }
};

pub const Press = List.Press;
pub const Pointer = List.Pointer;
pub const Held = List.Held;

pub const Props = struct {
    restore_state: ?*overview_view.State = null,
    rows: Rows = .none,
    selected: ?u32 = null,
    kept: bool = false,
    sidebar: bool = false,
    markable: bool = false,
    edges: ?List.Edges = null,
    caps: Caps = .{},
    tail: ?Tail = null,
    on_press: ?Press = null,
    on_pointer: ?Pointer = null,
};
props: Props = .{},
on_presence: ?List.Presence = null,
inner: List = .{},
aboveFn: ?*const fn (u32, std.mem.Allocator) std.mem.Allocator.Error!List.Line = null,
belowFn: ?*const fn (u32, std.mem.Allocator) std.mem.Allocator.Error!List.Line = null,
list: *vxfw.ListView = undefined,
shown: List.Range = .{},
shown_at: []const List.Span = &.{},
anchor: ?struct { target: Target, index: u32, row: i17 } = null,
anchor_after_scroll: ?i16 = null,
pointer_row: ?i16 = null,
wheel_report: ?List.Scroll = null,

pub const Tail = struct { widget: vxfw.Widget, rows: u16 };

pub fn present(self: *Self, props: Props) void {
    self.props = props;
    if (self.props.selected) |index| {
        if (index >= self.props.rows.count) self.props.selected = null;
    }
}

pub fn forgetPosition(self: *Self) void {
    self.anchor = null;
    self.anchor_after_scroll = null;
    self.pointer_row = null;
}

pub fn endFrame(self: *Self) void {
    self.props.rows = .none;
    self.props.edges = null;
    self.props.tail = null;
}

const Frame = struct {
    fn count(raw: *const anyopaque, first: u32) u32 {
        const owner: *const Self = @ptrCast(@alignCast(raw));
        return owner.props.rows.countFromFn.?(owner.props.rows.userdata, first);
    }

    fn row(raw: *const anyopaque, index: usize, arena: std.mem.Allocator) std.mem.Allocator.Error!List.Row {
        const owner: *const Self = @ptrCast(@alignCast(raw));
        const built = try owner.props.rows.rowFn(owner.props.rows.userdata, index, arena);
        const selected = owner.props.selected != null and owner.props.selected.? == index;
        std.debug.assert(!(selected and built.heading));
        const cursor: lit.Cursor = if (!selected) .none else if (owner.props.kept) .kept else .enter;
        const shown = tint(lit.row(.{ .live = .{ .cursor = cursor } }));
        const segments = try widget_style.segments(arena, owner.props.caps, built.segments, shown);
        if (shown != null) for (built.segments, segments) |segment, *dest| {
            if (owner.props.sidebar and segment.style.session_title and cursor == .enter) {
                dest.style.fg = widget_style.of(owner.props.caps, .{ .colour = .strong }).fg;
                dest.style.bold = true;
            }
            if (segment.style.background == .hover) dest.style.bold = true;
        };
        const regions = try arena.alloc(List.Region, built.regions.len);
        for (built.regions, regions) |region, *dest| {
            dest.* = .{ .start = region.start +| RowInset.left, .end = region.end +| RowInset.left, .target = region.target };
        }
        const lines = try arena.alloc(List.Line, if (built.excerpt == null) 1 else 2);
        lines[0] = segments;
        if (built.excerpt) |excerpt| lines[1] = try widget_style.segments(arena, owner.props.caps, excerpt, shown);
        return .{ .marked = built.marked, .lines = lines, .group_start = built.date, .target = built.target, .alternate_target = built.alternate_target, .regions = regions };
    }
};

fn tint(look: lit.Look) ?Background {
    return switch (look) {
        .plain => null,
        .cursor => .selection,
        .hover => .hover,
        .kept => .bar,
    };
}

pub fn widget(self: *Self) vxfw.Widget {
    self.list = &self.inner.list;
    return .{ .userdata = self, .eventHandler = event, .drawFn = draw };
}

fn event(raw: *anyopaque, ctx: *vxfw.EventContext, input: vxfw.Event) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    switch (input) {
        .mouse_leave => self.forgetPosition(),
        .mouse => |mouse| if (mouse.type == .motion or mouse.type == .press) {
            self.pointer_row = mouse.row;
            self.anchor = null;
            self.anchor_after_scroll = null;
            if (@import("widgets/pointer.zig").isWheel(mouse.button)) {
                if (self.props.restore_state) |state| overview_view.cancelRestore(state);
                try self.inner.widget().handleEvent(ctx, input);
                return;
            }
            for (self.shown_at, 0..) |span, offset| {
                if (mouse.row >= span.row and mouse.row < span.row + span.height) {
                    if (span.target) |target| {
                        self.anchor = .{ .target = target, .index = self.shown.first + @as(u32, @intCast(offset)), .row = span.row };
                    }
                    break;
                }
            }
        },
        else => {},
    }
    try self.inner.widget().handleEvent(ctx, input);
}

fn markTarget(target: Target, mouse: vaxis.Mouse) ?Target {
    if (target != .open or !(mouse.mods.ctrl or mouse.mods.shift)) return null;
    return .{ .mark = .{ .reference = target.open, .range = mouse.mods.shift } };
}

pub fn scrollReport(self: *Self) ?List.Scroll {
    const report = self.wheel_report;
    self.wheel_report = null;
    return report;
}

fn recaptureAt(self: *Self, row: i32) void {
    self.anchor = null;
    var best: ?struct { offset: usize, distance: i32 } = null;
    for (self.shown_at, 0..) |span, offset| {
        if (span.target == null) continue;
        const bottom = span.row + span.height - 1;
        const distance: i32 = if (row < span.row) span.row - row else if (row > bottom) row - bottom else 0;
        if (best == null or distance < best.?.distance) best = .{ .offset = offset, .distance = distance };
        if (distance == 0) break;
    }
    const pick = best orelse return;
    const span = self.shown_at[pick.offset];
    self.anchor = .{ .target = span.target.?, .index = self.shown.first + @as(u32, @intCast(pick.offset)), .row = span.row };
}

pub fn followSelection(self: *Self) void {
    if (self.pointer_row) |row| {
        self.anchor = null;
        self.anchor_after_scroll = row;
    }
}

fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *Self = @ptrCast(@alignCast(raw));
    self.inner.anchor = null;
    if (self.anchor) |*anchor| if (self.props.rows.findFn) |find| {
        if (find(self.props.rows.userdata, anchor.target)) |index| {
            const top: i64 = @as(i64, self.inner.list.scroll.top) + @as(i64, index) - @as(i64, anchor.index);
            self.inner.list.scroll.top = @intCast(@max(0, top));
            anchor.index = index;
            self.inner.anchor = .{ .index = index, .row = @intCast(@max(0, anchor.row)) };
        } else self.anchor = null;
    };
    self.inner.on_presence = self.on_presence;
    self.inner.edges = self.props.edges;
    self.inner.padding = if (self.props.sidebar) .sidebar else .inset;
    self.inner.rows = .{ .userdata = self, .count = self.props.rows.count, .rowFn = Frame.row, .countFromFn = if (self.props.rows.countFromFn != null) Frame.count else null };
    self.inner.aboveFn = self.aboveFn;
    self.inner.belowFn = self.belowFn;
    self.inner.indicator_align = .center;
    self.inner.indicator_style = widget_style.of(self.props.caps, .{ .colour = .quiet });
    self.inner.selected = self.props.selected;
    self.inner.kept = self.props.kept;
    self.inner.on_press = self.props.on_press;
    self.inner.modifiedTargetFn = if (self.props.markable) markTarget else null;
    self.inner.on_pointer = self.props.on_pointer;
    self.inner.base_style = widget_style.of(self.props.caps, .{});
    const marked = widget_style.marked(self.props.caps, false);
    const focused = widget_style.marked(self.props.caps, true);
    self.inner.marked_looks = .{ .plain = marked, .kept = marked, .cursor = focused, .hover = focused };
    self.inner.looks = .{
        .cursor = widget_style.of(self.props.caps, .{ .background = tint(.cursor).? }),
        .hover = widget_style.of(self.props.caps, .{ .background = tint(.hover).? }),
        .kept = widget_style.of(self.props.caps, .{ .background = tint(.kept).? }),
    };
    const size = ctx.max.size();
    if (self.props.sidebar and self.props.caps.depth == .direct) {
        const colors = @import("theme.zig").sidebar(if (self.props.caps.skin() == .day) .light else .dark);
        self.inner.looks.cursor.bg = .{ .rgb = colors.cursor };
        self.inner.looks.kept.bg = .{ .rgb = colors.kept };
    }
    const tail_rows = if (self.props.tail) |tail| @min(tail.rows, size.height) else 0;
    const room = size.height - tail_rows;
    self.inner.group_spacing = if (room > 6) 1 else 0;
    if (room != 0 and size.width != 0) if (self.props.restore_state) |state| if (overview_view.takeRestoredTop(state)) |top| {
        self.inner.list.scroll = .{ .top = top };
        self.inner.anchor = .{ .index = top, .row = 0 };
    };
    const tail = if (self.props.tail) |pinned| try pinned.widget.draw(ctx.withConstraints(.{}, .{ .width = size.width, .height = tail_rows })) else null;
    const frame = try self.inner.drawWithScroll(ctx.withConstraints(.{}, .{ .width = size.width, .height = room }));
    var surface = frame.surface;
    if (tail) |drawn| {
        const children = try ctx.arena.alloc(vxfw.SubSurface, 2);
        children[0] = .{ .origin = .{ .row = 0, .col = 0 }, .surface = surface };
        children[1] = .{ .origin = .{ .row = room, .col = 0 }, .surface = drawn };
        surface = .{ .widget = self.widget(), .size = size, .buffer = &.{}, .children = children };
    }
    surface.widget = self.widget();
    self.shown = self.inner.shown;
    self.shown_at = self.inner.shown_at;
    if (self.shown.first < self.shown.end) if (self.props.restore_state) |state| overview_view.rememberTop(state, self.shown.first);
    if (self.anchor_after_scroll) |pointer_row| {
        self.anchor_after_scroll = null;
        for (self.shown_at, 0..) |span, offset| {
            if (pointer_row >= span.row and pointer_row < span.row + span.height) {
                if (span.target) |target| self.anchor = .{ .target = target, .index = self.shown.first + @as(u32, @intCast(offset)), .row = span.row };
                break;
            }
        }
    }
    if (frame.scroll) |report| {
        self.recaptureAt(report.pointer_row);
        self.wheel_report = report;
    }

    return surface;
}

test "GroupedList sidebar keeps its gutters clear and emphasizes only the focused title" {
    const rows: []const Row = &.{.{ .segments = &.{
        .{ .text = "Chat", .style = .{ .session_title = true } },
        .{ .text = " 3m", .style = .{ .colour = .quiet } },
    } }};
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 16, .height = 1 }, .cell_size = .{} };
    for ([_]Caps{ .{}, .{ .background = .{ 255, 255, 255 } }, .{ .depth = .indexed }, .{ .depth = .none } }) |caps| for ([_]bool{ false, true }) |kept| {
        var list: Self = .{ .props = .{ .rows = .of(&rows), .selected = 0, .sidebar = true, .caps = caps, .kept = kept } };
        const line = (try list.widget().draw(ctx)).children[0].surface;
        for ([_]u16{ 0, 15 }) |x| try std.testing.expectEqual(widget_style.of(caps, .{}), line.readCell(x, 0).style);
        try std.testing.expectEqual(!kept, line.readCell(2, 0).style.bold);
        try std.testing.expect(!line.readCell(7, 0).style.bold);
        for ([_]u16{ 1, 14 }) |x| try std.testing.expectEqual(line.readCell(2, 0).style.bg, line.readCell(x, 0).style.bg);
        if (caps.depth == .none) try std.testing.expectEqual(!kept, line.readCell(2, 0).style.reverse);
    };
}

test "GroupedList selection preserves each segment foreground" {
    var rows = [_]Row{.{ .segments = &.{
        .{ .text = "!", .style = .{ .colour = .failure, .bold = true } },
        .{ .text = " task", .style = .{ .colour = .strong } },
    } }};
    const all: []const Row = &rows;
    var list: Self = .{ .props = .{ .rows = .of(&all), .selected = 0 } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 12, .height = 2 }, .cell_size = .{} };
    const surface = try list.widget().draw(ctx);
    const cells = surface.children[0].surface;
    try std.testing.expectEqual(vaxis.Color{ .rgb = .{ 0xeb, 0x9c, 0x84 } }, cells.readCell(2, 0).style.fg);
    try std.testing.expect(cells.readCell(2, 0).style.bold);
    try std.testing.expect(!cells.readCell(4, 0).style.bold);
    try std.testing.expect(!std.meta.eql(cells.readCell(2, 0).style.fg, cells.readCell(4, 0).style.fg));
    for ([_]u16{ 0, 2, 11 }) |column| {
        try std.testing.expectEqual(widget_style.of(list.props.caps, .{ .background = .selection }).bg, cells.readCell(column, 0).style.bg);
    }
    list.props.caps.depth = .none;
    const plain = try list.widget().draw(ctx);
    for ([_]u16{ 0, 2, 11 }) |column| {
        const cell = plain.children[0].surface.readCell(column, 0);
        try std.testing.expectEqual(vaxis.Color.default, cell.style.fg);
        try std.testing.expectEqual(vaxis.Color.default, cell.style.bg);
        try std.testing.expect(cell.style.reverse);
    }
}

test "GroupedList quiet rows normalize whole lines before selection and hover in every colour depth" {
    const view = overview_view;
    for ([_]Caps.Depth{ .direct, .indexed, .none }) |depth| for ([_]bool{ false, true }) |wrote| for ([_]bool{ false, true }) |selected| for ([_]?i16{ null, 0, 1 }) |hover_row| for ([_]u16{ 46, 140 }) |width| {
        const caps: Caps = .{ .depth = depth };
        const token: view.Token = .{ .instance = @splat(0xab), .generation = 1 };
        var state: view.State = undefined;
        const storage: *view.Storage = try .create(std.testing.allocator);
        defer storage.destroy(std.testing.allocator);
        state.init(storage, .{ .home = "/work" });
        try view.testPolling(&state, 100_000, .{ .instance = token.instance, .started_at = 100, .slots = 2, .slots_in_use = 0 });
        const listed: view.Listed = .{
            .reference = "quiet1".*,
            .read_version = token,
            .provider = @import("connection.zig").Name.parse("codex").?,
            .label = "Quiet row",
            .state = .{ .finished = .{ .since = 100 } },
            .state_change_at = 100,
            .subtree_state_change_at = 100,
            .descendant_count = 0,
            .descendant_needs_you_count = 0,
            .first = .{ .position = 1, .admission = 1, .sender = null, .content = .{ .text = .{ .length = 5, .digest = @splat(0xaa) } } },
            .from_person_at = if (wrote) 100 else null,
        };
        _ = try view.step(&state, .{ .list = .{ .page = .{ .rows = &.{listed}, .answer = .{ .delta = .full, .since = token } } } });
        state.cursor.selected = if (selected) .{ .session = listed.reference } else .new_session;
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const first = (try view.Lines.at(arena.allocator(), &state, 0, width, caps, 0)).?;
        const rows: []const Row = &.{.{
            .segments = first.segments,
            .target = .{ .open = listed.reference },
        }};
        var presses: Pressed = .{};
        var list: Self = .{ .props = .{ .rows = .of(&rows), .selected = if (selected) 0 else null, .caps = caps, .on_press = presses.press() } };
        const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 2 }, .cell_size = .{} };
        _ = try list.widget().draw(ctx);
        if (hover_row) |row| {
            var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
            try list.widget().handleEvent(&events, .{ .mouse = .{ .col = 1, .row = row, .button = .none, .type = .motion, .mods = .{} } });
        }
        const surface = try list.widget().draw(ctx);
        const hovered = hover_row == 0;
        const background: view.Background = if (selected) .selection else if (hovered) .hover else .ground;
        const highlight = widget_style.of(caps, .{ .background = background });
        for (surface.children[0].surface.buffer) |cell| {
            try std.testing.expectEqual(!wrote and !selected and !hovered, cell.style.dim);
            try std.testing.expectEqual(highlight.bg, cell.style.bg);
            try std.testing.expectEqual(highlight.reverse, cell.style.reverse);
            try std.testing.expectEqual(highlight.ul_style, cell.style.ul_style);
            if (depth == .none) try std.testing.expectEqual(vaxis.Color.default, cell.style.fg);
        }
        try std.testing.expect(!surface.children[0].surface.readCell(5, 0).style.bold);
        list.props.sidebar = true;
        const sidebar = (try list.widget().draw(ctx)).children[0].surface;
        try std.testing.expectEqual(selected, sidebar.readCell(5, 0).style.bold);
        try std.testing.expectEqual(widget_style.of(caps, .{}), sidebar.readCell(0, 0).style);
    };
}

const Pressed = struct {
    targets: [8]Target = undefined,
    count: usize = 0,

    fn press(self: *Pressed) Press {
        return .{ .userdata = self, .pressed = pressed };
    }

    fn pressed(raw: *anyopaque, _: *vxfw.EventContext, target: Target) anyerror!void {
        const self: *Pressed = @ptrCast(@alignCast(raw));
        self.targets[self.count] = target;
        self.count += 1;
    }
};

fn leftPress(column: i16, row: i16) vxfw.Event {
    return .{ .mouse = .{ .col = column, .row = row, .button = .left, .type = .press, .mods = .{} } };
}

fn numbered(index: usize) overview_view.Reference {
    var reference: overview_view.Reference = undefined;
    _ = std.fmt.bufPrint(&reference, "r{d:0>5}", .{index}) catch unreachable;
    return reference;
}

test "GroupedList reports a left press as what the row under it drew with, after scrolling; a row with nothing takes none" {
    const Numbered = struct {
        fn row(_: *const anyopaque, index: usize, arena: std.mem.Allocator) std.mem.Allocator.Error!Row {
            const heading = index % 3 == 0;
            return .{ .segments = try arena.dupe(Segment, &.{.{ .text = try std.fmt.allocPrint(arena, "row {d}", .{index}), .style = .{} }}), .heading = heading, .target = if (heading) null else .{ .open = numbered(index) } };
        }
    };
    var presses: Pressed = .{};
    var list: Self = .{ .props = .{ .rows = .{ .userdata = undefined, .count = 40, .rowFn = Numbered.row }, .selected = 25, .on_press = presses.press() } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const surface = try list.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 30, .height = 5 }, .cell_size = .{} });
    try std.testing.expect(list.shown.first > 0);
    var drawn_at: [40]?i17 = @splat(null);
    for (surface.children, list.list.scroll.top..) |child, index| {
        if (index < drawn_at.len) drawn_at[index] = child.origin.row;
    }
    const heading = (list.shown.first + 2) / 3 * 3;
    try std.testing.expect(heading < list.shown.end and heading != 25);
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    var expected: usize = 0;
    for ([_]u32{ list.shown.first, 25, list.shown.end - 1 }) |index| {
        if (index % 3 == 0) continue;
        try list.widget().handleEvent(&events, leftPress(3, @intCast(drawn_at[index].?)));
        expected += 1;
        try std.testing.expectEqual(expected, presses.count);
        try std.testing.expectEqualStrings(&numbered(index), &presses.targets[presses.count - 1].open);
        try std.testing.expect(events.consume_event);
        events.consume_event = false;
    }
    try std.testing.expect(expected >= 1);
    try list.widget().handleEvent(&events, leftPress(3, @intCast(drawn_at[heading].?)));
    try std.testing.expectEqual(expected, presses.count);
    try std.testing.expect(!events.consume_event);
    try list.widget().handleEvent(&events, .{ .mouse = .{ .col = 3, .row = @intCast(drawn_at[25].?), .button = .right, .type = .press, .mods = .{} } });
    try list.widget().handleEvent(&events, .{ .mouse = .{ .col = 3, .row = @intCast(drawn_at[25].?), .button = .left, .type = .release, .mods = .{} } });
    try std.testing.expectEqual(expected, presses.count);
}

test "GroupedList ignores a press below its last row" {
    var rows = [_]Row{
        .{ .segments = &.{.{ .text = "Active", .style = .{ .bold = true } }}, .heading = true },
        .{ .segments = &.{.{ .text = "Only task", .style = .{} }}, .target = .{ .open = numbered(1) } },
    };
    const all: []const Row = &rows;
    var presses: Pressed = .{};
    var list: Self = .{ .props = .{ .rows = .of(&all), .on_press = presses.press() } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    _ = try list.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 30, .height = 6 }, .cell_size = .{} });
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    for ([_]i16{ 2, 5 }) |row| try list.widget().handleEvent(&events, leftPress(0, row));
    try std.testing.expectEqual(@as(usize, 0), presses.count);
    try std.testing.expect(!events.consume_event);
    try list.widget().handleEvent(&events, leftPress(0, 1));
    try std.testing.expectEqual(@as(usize, 1), presses.count);
    try std.testing.expectEqualStrings(&numbered(1), &presses.targets[0].open);
}

test "GroupedList reports what a row drew with, not what its index holds by the time of the press" {
    var rows = [_]Row{
        .{ .segments = &.{.{ .text = "First task", .style = .{} }}, .target = .{ .open = numbered(1) } },
        .{ .segments = &.{.{ .text = "Second task", .style = .{} }}, .target = .{ .open = numbered(2) } },
    };
    var all: []const Row = &rows;
    var presses: Pressed = .{};
    var list: Self = .{ .props = .{ .rows = .of(&all), .on_press = presses.press() } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    _ = try list.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 30, .height = 6 }, .cell_size = .{} });
    all = rows[1..];
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    try list.widget().handleEvent(&events, leftPress(0, 0));
    try std.testing.expectEqualStrings(&numbered(1), &presses.targets[0].open);
}

test "GroupedList without on_press only scrolls on the wheel" {
    const Plain = struct {
        fn row(_: *const anyopaque, _: usize, arena: std.mem.Allocator) std.mem.Allocator.Error!Row {
            return .{ .segments = try arena.dupe(Segment, &.{.{ .text = "task", .style = .{} }}) };
        }
    };
    var list: Self = .{ .props = .{ .rows = .{ .userdata = undefined, .count = 40, .rowFn = Plain.row } } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 30, .height = 5 }, .cell_size = .{} };
    _ = try list.widget().draw(ctx);
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    try list.widget().handleEvent(&events, leftPress(0, 1));
    try std.testing.expect(!events.consume_event);
    try std.testing.expectEqual(@as(?u32, null), list.props.selected);
    try list.widget().handleEvent(&events, .{ .mouse = .{ .col = 0, .row = 1, .button = .wheel_down, .type = .press, .mods = .{} } });
    _ = try list.widget().draw(ctx);
    try std.testing.expect(list.shown.first > 0);
}

test "GroupedList selects and presses a row with a pinned tail" {
    const rows: []const Row = &.{.{ .segments = &.{.{ .text = "first", .style = .{ .colour = .strong, .bold = true } }}, .target = .{ .open = numbered(1) } }};
    var presses: Pressed = .{};
    const tail: vxfw.Text = .{ .text = "rule\nSettings" };
    var list: Self = .{ .props = .{ .rows = .of(&rows), .selected = 0, .on_press = presses.press(), .tail = .{ .widget = tail.widget(), .rows = 2 } } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 40, .height = 8 }, .cell_size = .{} };
    const surface = try list.widget().draw(ctx);
    try std.testing.expectEqual(@as(i17, 6), surface.children[1].origin.row);
    const row = surface.children[0].surface.children[0].surface;
    try std.testing.expectEqual(@as(u16, 1), row.size.height);
    for ([_]u16{ 0, 10, 39 }) |x| try std.testing.expectEqual(widget_style.of(.{}, .{ .background = .selection }).bg, row.readCell(x, 0).style.bg);
    try std.testing.expect(row.readCell(2, 0).style.bold);
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    try list.widget().handleEvent(&events, leftPress(3, 0));
    try std.testing.expectEqual(@as(usize, 1), presses.count);
    try std.testing.expectEqualStrings(&numbered(1), &presses.targets[0].open);
}

test "GroupedList markers count Sessions not the New Session entry and stay quiet centered" {
    const Source = struct {
        fn row(_: *const anyopaque, index: usize, _: std.mem.Allocator) std.mem.Allocator.Error!Row {
            return .{ .segments = &.{.{ .text = "row", .style = .{} }}, .target = if (index == 0) .new_session else .{ .open = numbered(index) } };
        }
        fn count(_: *const anyopaque, first: u32) u32 {
            return 6 -| (first -| 1);
        }
        fn above(count_: u32, arena: std.mem.Allocator) std.mem.Allocator.Error!List.Line {
            return try arena.dupe(vaxis.Segment, &.{.{ .text = try std.fmt.allocPrint(arena, "↑ {d} more", .{count_}) }});
        }
        fn below(count_: u32, arena: std.mem.Allocator) std.mem.Allocator.Error!List.Line {
            return try arena.dupe(vaxis.Segment, &.{.{ .text = try std.fmt.allocPrint(arena, "↓ {d} more", .{count_}) }});
        }
    };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]Caps.Depth{ .direct, .none }) |depth| for ([_]u32{ 0, 6 }) |selected| {
        var list: Self = .{ .props = .{ .rows = .{ .userdata = undefined, .count = 7, .rowFn = Source.row, .countFromFn = Source.count }, .selected = selected, .caps = .{ .depth = depth } }, .aboveFn = Source.above, .belowFn = Source.below };
        const surface = try list.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 30, .height = 4 }, .cell_size = .{} });
        const indicator = surface.children[if (selected == 0) surface.children.len - 1 else 1];
        try std.testing.expectEqual(@as(i17, if (selected == 0) 3 else 0), indicator.origin.row);
        var text: std.ArrayList(u8) = .empty;
        for (0..30) |x| try text.appendSlice(arena.allocator(), indicator.surface.readCell(@intCast(x), 0).char.grapheme);
        try std.testing.expectEqualStrings(if (selected == 0) "           ↓ 4 more           " else "           ↑ 3 more           ", text.items);
        try std.testing.expectEqual(widget_style.of(list.props.caps, .{ .colour = .quiet }).fg, indicator.surface.readCell(11, 0).style.fg);
    };
}

test "SUI-246 GroupedList lights the row Enter acts on with the selection tint and a kept cursor with the bar tint" {
    const row = [_]Row{.{ .segments = &.{.{ .text = "Open chat", .style = .{ .colour = .strong } }} }};
    const rows: []const Row = &row;
    var list: Self = .{ .props = .{ .rows = .of(&rows), .selected = 0, .caps = .{ .depth = .direct } } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 40, .height = 5 }, .cell_size = .{} };
    for ([_]bool{ false, true }) |kept| {
        list.props.kept = kept;
        const surface = try list.widget().draw(ctx);
        const background: Background = if (kept) .bar else .selection;
        const cell = surface.children[0].surface.readCell(RowInset.left, 0);
        try std.testing.expectEqual(widget_style.of(list.props.caps, .{ .background = background }).bg, cell.style.bg);
        try std.testing.expect(!cell.style.bold and !cell.style.reverse);
    }
}

test "Session pin gestures retain the drawn target and desired value without normal activation" {
    const first: Target = .{ .pin = .{ .reference = "k7m2qx".*, .pinned = true } };
    const second: Target = .{ .pin = .{ .reference = "rhvzwc".*, .pinned = false } };
    var rows = [_]Row{
        .{ .segments = &.{.{ .text = "header", .style = .{} }}, .heading = true },
        .{ .segments = &.{.{ .text = "Session", .style = .{} }}, .target = .{ .open = "k7m2qx".* }, .alternate_target = first },
        .{ .segments = &.{.{ .text = "New Session", .style = .{} }}, .target = .new_session },
        .{ .segments = &.{.{ .text = "Settings", .style = .{} }}, .target = .settings },
    };
    const source: []const Row = &rows;
    var pressed: Pressed = .{};
    var list: Self = .{ .props = .{ .rows = .of(&source), .on_press = pressed.press() } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    _ = try list.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 30, .height = 8 }, .cell_size = .{} });
    rows[1].target = .{ .open = "rhvzwc".* };
    rows[1].alternate_target = second;
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    defer events.cmds.deinit(events.alloc);
    for ([_]vaxis.Mouse{
        .{ .col = 3, .row = 1, .button = .right, .type = .press, .mods = .{} },
        .{ .col = 3, .row = 1, .button = .left, .type = .press, .mods = .{ .alt = true } },
    }) |mouse| {
        events.consume_event = false;
        try list.widget().handleEvent(&events, .{ .mouse = mouse });
        try std.testing.expect(events.consume_event);
        try std.testing.expectEqualDeep(first, pressed.targets[pressed.count - 1]);
        var release = mouse;
        release.type = .release;
        try list.widget().handleEvent(&events, .{ .mouse = release });
    }
    try std.testing.expectEqual(@as(usize, 2), pressed.count);
    for ([_]i16{ 0, 2, 3 }) |row| for ([_]bool{ false, true }) |alt| {
        events.consume_event = false;
        try list.widget().handleEvent(&events, .{ .mouse = .{ .col = 3, .row = row, .button = if (alt) .left else .right, .type = .press, .mods = .{ .alt = alt } } });
        try std.testing.expectEqual(@as(usize, 2), pressed.count);
    };
    try list.widget().handleEvent(&events, leftPress(3, 1));
    try std.testing.expectEqualDeep(Target{ .open = "k7m2qx".* }, pressed.targets[2]);
    for (events.cmds.items) |cmd| switch (cmd) {
        .set_mouse_shape => {},
        else => return error.TestUnexpectedCommand,
    };
}

test "GroupedList row inset is stable for selection hover and plain rows" {
    const segments: []const Segment = &.{.{ .text = "abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ", .style = .{} }};
    const row: Row = .{ .segments = segments, .target = .new_session };
    const rows: []const Row = &.{ row, row, row };
    for ([_]Caps.Depth{ .direct, .indexed, .none }) |depth| for ([_]u16{ 0, 1, 2, 3, 4, 5, 8, 9, 20, 40, 46, 140 }) |width| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var presses: Pressed = .{};
        var list: Self = .{ .props = .{ .rows = .of(&rows), .selected = 0, .caps = .{ .depth = depth }, .on_press = presses.press() } };
        const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 3 }, .cell_size = .{} };
        _ = try list.widget().draw(ctx);
        var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        if (width > 0) try list.widget().handleEvent(&events, .{ .mouse = .{ .col = 0, .row = 1, .button = .none, .type = .motion, .mods = .{} } });
        const surface = try list.widget().draw(ctx);
        if (width == 0) {
            try std.testing.expectEqual(@as(usize, 0), surface.children.len);
            continue;
        }
        const reference = surface.children[0].surface;
        if (width >= 5) try std.testing.expect(!std.mem.eql(u8, " ", reference.readCell(2, 0).char.grapheme));
        for (0..3) |y| {
            const line = surface.children[y].surface;
            for (0..width) |x| {
                const actual = line.readCell(@intCast(x), 0).char.grapheme;
                try std.testing.expectEqualStrings(reference.readCell(@intCast(x), 0).char.grapheme, actual);
                if (x < 2 or x >= width -| 2) try std.testing.expectEqualStrings(" ", actual);
                const ground: overview_view.Background = if (y == 0) .selection else if (y == 1) .hover else .ground;
                const style = widget_style.of(list.props.caps, .{ .background = ground });
                try std.testing.expectEqual(style.bg, line.readCell(@intCast(x), 0).style.bg);
                try std.testing.expectEqual(style.reverse, line.readCell(@intCast(x), 0).style.reverse);
            }
        }
    };
}
fn anchorStationaryCase() !void {
    const Fixture = struct {
        rows: []const Row,
        fn at(raw: *const anyopaque, index: usize, _: std.mem.Allocator) std.mem.Allocator.Error!Row {
            const self: *@This() = @ptrCast(@alignCast(@constCast(raw)));
            return self.rows[index];
        }
        fn find(raw: *const anyopaque, target: Target) ?u32 {
            const self: *const @This() = @ptrCast(@alignCast(raw));
            for (self.rows, 0..) |row, index| {
                if (row.target) |item| if (std.meta.eql(item, target)) return @intCast(index);
            }
            return null;
        }
        fn edge(_: *const anyopaque, side: List.Edge, _: List.Range, counts: List.Counts, _: std.mem.Allocator) std.mem.Allocator.Error!?List.Marker {
            if (side == .above and counts.above > 0) return .{ .line = &.{.{ .text = "above" }} };
            if (side == .below and counts.below > 0) return .{ .line = &.{.{ .text = "below" }} };
            return null;
        }
    };
    const hovered: Target = .{ .open = "a1b2c3".* };
    const other: Target = .{ .open = "b4n8wd".* };
    const extra: Target = .{ .open = "c2d3f4".* };
    const before = [_]Row{
        .{ .segments = &.{.{ .text = "first", .style = .{} }}, .target = other },
        .{ .segments = &.{.{ .text = "hovered", .style = .{} }}, .target = hovered },
        .{ .segments = &.{.{ .text = "last", .style = .{} }}, .target = extra },
    };
    const after = [_]Row{
        before[0],
        .{ .segments = &.{.{ .text = "new child", .style = .{} }} },
        before[1],
        before[2],
    };
    var fixture: Fixture = .{ .rows = &before };
    var presses: Pressed = .{};
    var list: Self = .{ .props = .{
        .on_press = presses.press(),
        .sidebar = true,
        .rows = .{ .userdata = &fixture, .count = before.len, .rowFn = Fixture.at, .findFn = Fixture.find },
        .edges = .{ .userdata = &fixture, .lineFn = Fixture.edge },
    } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 20, .height = 3 }, .cell_size = .{} };
    _ = try list.widget().draw(ctx);
    const original = list.shown_at[1].row;
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    defer events.cmds.deinit(events.alloc);
    try list.widget().handleEvent(&events, .{ .mouse = .{ .col = 1, .row = @intCast(original), .button = .none, .type = .motion, .mods = .{} } });
    fixture.rows = &after;
    list.props.rows.count = after.len;
    _ = try list.widget().draw(ctx);
    const physical = for (list.shown_at) |span| {
        if (span.target) |target| if (std.meta.eql(target, hovered)) break span.row;
    } else return error.TestExpectedEqual;
    try std.testing.expectEqual(original, physical);
    const taller = ctx.withConstraints(.{}, .{ .width = 20, .height = after.len });
    for (0..2) |_| {
        const surface = try list.widget().draw(taller);
        try std.testing.expectEqual(after.len, surface.children.len);
        for (after, list.shown_at) |row, span| try std.testing.expectEqualDeep(row.target, span.target);
    }
    for (0..after.len) |y| try list.widget().handleEvent(&events, leftPress(3, @intCast(y)));
    try std.testing.expectEqualDeep(@as([]const Target, &.{ other, hovered, extra }), @as([]const Target, presses.targets[0..presses.count]));
    try list.widget().handleEvent(&events, .mouse_leave);
    try std.testing.expect(list.anchor == null);
}

fn flashStyleCase() !void {
    for ([_]Caps.Depth{ .direct, .indexed, .none }) |depth| for ([_]bool{ false, true }) |selected| {
        var segments = [_]Segment{.{ .text = "task", .style = .{ .background = .hover } }};
        const rows: []const Row = &.{.{ .segments = &segments }};
        var list: Self = .{ .props = .{ .rows = .of(&rows), .selected = if (selected) 0 else null, .caps = .{ .depth = depth } } };
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 12, .height = 1 }, .cell_size = .{} };
        const flashed = (try list.widget().draw(ctx)).children[0].surface.readCell(0, 0).style;
        segments[0].style.background = .ground;
        const settled = (try list.widget().draw(ctx)).children[0].surface.readCell(0, 0).style;
        try std.testing.expect(!std.meta.eql(flashed, settled));
        if (selected) {
            try std.testing.expect(flashed.bold);
            try std.testing.expectEqual(settled.bg, flashed.bg);
            try std.testing.expectEqual(settled.reverse, flashed.reverse);
        }
    };
}

fn anchorRecaptureCase() !void {
    const Fixture = struct {
        rows: []const Row,
        fn at(raw: *const anyopaque, index: usize, _: std.mem.Allocator) std.mem.Allocator.Error!Row {
            const self: *const @This() = @ptrCast(@alignCast(raw));
            return self.rows[index];
        }
        fn find(raw: *const anyopaque, target: Target) ?u32 {
            const self: *const @This() = @ptrCast(@alignCast(raw));
            for (self.rows, 0..) |row, index| {
                if (row.target) |item| if (std.meta.eql(item, target)) return @intCast(index);
            }
            return null;
        }
    };
    for ([_]?u32{ null, 0, 8 }) |selection| for ([_]bool{ false, true }) |keyboard| {
        var before: [8]Row = undefined;
        for (&before, 0..) |*row, index| row.* = .{ .segments = &.{.{ .text = "row", .style = .{} }}, .target = .{ .open = numbered(index) } };
        var after: [9]Row = undefined;
        after[0] = .{ .segments = &.{.{ .text = "new child", .style = .{} }}, .target = .{ .open = numbered(99) } };
        @memcpy(after[1..], &before);
        var fixture: Fixture = .{ .rows = &before };
        var list: Self = .{ .props = .{ .rows = .{ .userdata = &fixture, .count = before.len, .rowFn = Fixture.at, .findFn = Fixture.find } } };
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 20, .height = 3 }, .cell_size = .{} };
        const first = try list.widget().draw(ctx);
        var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        try list.widget().handleEvent(&events, .{ .mouse = .{ .col = 1, .row = 1, .button = .none, .type = .motion, .mods = .{} } });
        if (keyboard) {
            list.props.selected = 7;
            list.followSelection();
            _ = try list.widget().draw(ctx);
        } else {
            try deliverWheel(arena.allocator(), first, &events, 1, 1);
            _ = try list.widget().draw(ctx);
            _ = list.scrollReport() orelse return error.TestExpectedEqual;
        }
        _ = try list.widget().draw(ctx);
        try std.testing.expect(list.shown.first > 0);
        const anchor = list.anchor orelse return error.TestExpectedEqual;
        try std.testing.expectEqual(@as(i17, 1), anchor.row);
        fixture.rows = &after;
        list.props.rows.count = after.len;
        list.props.selected = selection;
        _ = try list.widget().draw(ctx);
        const physical = for (list.shown_at) |span| {
            if (span.target) |target| if (std.meta.eql(target, anchor.target)) break span.row;
        } else return error.TestExpectedEqual;
        try std.testing.expectEqual(anchor.row, physical);
    };
}

fn deliverWheel(allocator: std.mem.Allocator, surface: vxfw.Surface, events: *vxfw.EventContext, row: u16, col: u16) !void {
    var hits: std.ArrayList(vxfw.HitResult) = .empty;
    defer hits.deinit(allocator);
    try surface.hitTest(allocator, &hits, .{ .row = row, .col = col });
    while (hits.pop()) |hit| {
        try hit.widget.handleEvent(events, .{ .mouse = .{ .row = @intCast(hit.local.row), .col = @intCast(hit.local.col), .button = .wheel_down, .type = .press, .mods = .{} } });
        if (events.consume_event) return;
    }
}

fn anchorHeadingCase() !void {
    const Fixture = struct {
        rows: []const Row,
        fn at(raw: *const anyopaque, index: usize, _: std.mem.Allocator) std.mem.Allocator.Error!Row {
            const self: *const @This() = @ptrCast(@alignCast(raw));
            return self.rows[index];
        }
        fn find(raw: *const anyopaque, target: Target) ?u32 {
            const self: *const @This() = @ptrCast(@alignCast(raw));
            for (self.rows, 0..) |row, index| {
                if (row.target) |item| if (std.meta.eql(item, target)) return @intCast(index);
            }
            return null;
        }
    };
    var rows: [9]Row = undefined;
    rows[0] = .{ .segments = &.{.{ .text = "heading", .style = .{} }} };
    for (rows[1..], 1..) |*row, index| row.* = .{ .segments = &.{.{ .text = "row", .style = .{} }}, .target = .{ .open = numbered(index) } };
    var fixture: Fixture = .{ .rows = &rows };
    var list: Self = .{ .props = .{ .rows = .{ .userdata = &fixture, .count = rows.len, .rowFn = Fixture.at, .findFn = Fixture.find } } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 20, .height = 3 }, .cell_size = .{} };
    const first = try list.widget().draw(ctx);
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    try list.widget().handleEvent(&events, .{ .mouse = .{ .col = 1, .row = 0, .button = .none, .type = .motion, .mods = .{} } });
    try std.testing.expect(list.anchor == null);
    try deliverWheel(arena.allocator(), first, &events, 0, 1);
    _ = try list.widget().draw(ctx);
    _ = list.scrollReport() orelse return error.TestExpectedEqual;
    const anchor = list.anchor orelse return error.TestExpectedEqual;
    _ = try list.widget().draw(ctx);
    const physical = for (list.shown_at) |span| {
        if (span.target) |target| if (std.meta.eql(target, anchor.target)) break span.row;
    } else return error.TestExpectedEqual;
    try std.testing.expectEqual(anchor.row, physical);
}

test "SUI-105 GroupedList preserves the pointer anchor across changes" {
    try anchorStationaryCase();
    try anchorRecaptureCase();
    try anchorHeadingCase();
}

test "SUI-106 GroupedList shows release flash with selection" {
    try flashStyleCase();
}

test "GroupedList presses use the drawn handler, target and markability until redraw" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 12, .height = 4 }, .cell_size = .{} };
    const first: []const Row = &.{
        .{ .segments = &.{.{ .text = "first", .style = .{} }}, .target = .{ .open = numbered(1) } },
        .{ .segments = &.{.{ .text = "second", .style = .{} }}, .target = .{ .open = numbered(3) } },
    };
    const next: []const Row = &.{.{ .segments = &.{.{ .text = "next", .style = .{} }}, .target = .{ .open = numbered(2) } }};
    const FramePress = struct { handler: ?usize, markable: bool };
    const policies = [_]FramePress{
        .{ .handler = 0, .markable = false },
        .{ .handler = 0, .markable = true },
        .{ .handler = 1, .markable = false },
        .{ .handler = 1, .markable = true },
        .{ .handler = null, .markable = false },
        .{ .handler = null, .markable = true },
    };
    for (policies) |before| for (policies) |after| {
        var list: Self = .{};
        var handlers = [_]Pressed{ .{}, .{} };
        list.present(.{ .rows = .of(&first), .markable = before.markable, .on_press = if (before.handler) |h| handlers[h].press() else null });
        _ = try list.widget().draw(ctx);
        list.present(.{ .rows = .of(&next), .markable = after.markable, .on_press = if (after.handler) |h| handlers[h].press() else null });
        for ([_]FramePress{ before, after }, 0..) |visible, index| {
            if (index == 1) try std.testing.expectEqual(@as(usize, 1), (try list.widget().draw(ctx)).children.len);
            for ([_]bool{ false, true }) |ctrl| for ([_]bool{ false, true }) |shift| {
                var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
                var input = leftPress(1, 0);
                input.mouse.mods.ctrl = ctrl;
                input.mouse.mods.shift = shift;
                try list.widget().handleEvent(&events, input);
                try std.testing.expectEqual(visible.handler != null, events.consume_event);
                const reference = numbered(index + 1);
                const expected: Target = if (visible.markable and (ctrl or shift)) .{ .mark = .{ .reference = reference, .range = shift } } else .{ .open = reference };
                for (&handlers, 0..) |*handler, i| {
                    try std.testing.expectEqual(@as(usize, @intFromBool(visible.handler == i)), handler.count);
                    if (handler.count != 0) try std.testing.expectEqualDeep(expected, handler.targets[0]);
                    handler.count = 0;
                }
            };
        }
    };
}

test "SUI-194 a grouped list uses the inputs it was last given and drops a selection past its rows" {
    const Fixture = struct {
        rows: []const Row,
        fn at(raw: *const anyopaque, index: usize, _: std.mem.Allocator) std.mem.Allocator.Error!Row {
            const self: *@This() = @ptrCast(@alignCast(@constCast(raw)));
            return self.rows[index];
        }
        fn find(raw: *const anyopaque, target: Target) ?u32 {
            const self: *const @This() = @ptrCast(@alignCast(raw));
            for (self.rows, 0..) |row, index| {
                if (row.target) |item| if (std.meta.eql(item, target)) return @intCast(index);
            }
            return null;
        }
    };
    const plain_rows = [_]Row{
        .{ .segments = &.{.{ .text = "first", .style = .{} }}, .target = .{ .open = "b4n8wd".* } },
        .{ .segments = &.{.{ .text = "second", .style = .{} }}, .target = .{ .open = "c2d3f4".* } },
    };
    const rows: []const Row = &plain_rows;
    var list: Self = .{};
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 12, .height = 4 }, .cell_size = .{} };
    const selected_bg = widget_style.of(.{ .depth = .direct }, .{ .background = .selection }).bg;
    const bar_bg = widget_style.of(.{ .depth = .direct }, .{ .background = .bar }).bg;
    try std.testing.expect(!std.meta.eql(selected_bg, bar_bg));

    list.present(.{ .rows = .of(&rows), .selected = 2, .caps = .{ .depth = .direct } });
    const past = try list.widget().draw(ctx);
    for ([_]u16{ 0, 1 }) |row| try std.testing.expect(!std.meta.eql(selected_bg, past.children[row].surface.readCell(0, 0).style.bg));

    list.present(.{ .rows = .of(&rows), .selected = 1, .caps = .{ .depth = .direct } });
    const valid = try list.widget().draw(ctx);
    try std.testing.expectEqual(selected_bg, valid.children[1].surface.readCell(0, 0).style.bg);
    try std.testing.expect(!std.meta.eql(selected_bg, valid.children[0].surface.readCell(0, 0).style.bg));

    list.present(.{ .rows = .of(&rows), .selected = 1, .kept = true, .caps = .{ .depth = .direct } });
    const barred = try list.widget().draw(ctx);
    try std.testing.expectEqual(bar_bg, barred.children[1].surface.readCell(0, 0).style.bg);
    list.present(.{ .rows = .of(&rows), .selected = 1, .caps = .{ .depth = .none } });
    const unstyled = try list.widget().draw(ctx);
    const cell = unstyled.children[1].surface.readCell(0, 0);
    try std.testing.expectEqual(vaxis.Color.default, cell.style.bg);
    try std.testing.expect(cell.style.reverse);

    const hovered: Target = .{ .open = "a1b2c3".* };
    const before = [_]Row{
        .{ .segments = &.{.{ .text = "first", .style = .{} }}, .target = .{ .open = "b4n8wd".* } },
        .{ .segments = &.{.{ .text = "hovered", .style = .{} }}, .target = hovered },
        .{ .segments = &.{.{ .text = "last", .style = .{} }}, .target = .{ .open = "c2d3f4".* } },
    };
    const after = [_]Row{
        before[0],
        .{ .segments = &.{.{ .text = "new child", .style = .{} }} },
        before[1],
        before[2],
    };
    const anchor_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 20, .height = 3 }, .cell_size = .{} };
    for ([_]bool{ false, true }) |forget| {
        var fixture: Fixture = .{ .rows = &before };
        var anchored: Self = .{};
        anchored.present(.{ .rows = .{ .userdata = &fixture, .count = before.len, .rowFn = Fixture.at, .findFn = Fixture.find } });
        _ = try anchored.widget().draw(anchor_ctx);
        const original = anchored.shown_at[1].row;
        var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        try anchored.widget().handleEvent(&events, .{ .mouse = .{ .col = 1, .row = @intCast(original), .button = .none, .type = .motion, .mods = .{} } });
        if (forget) anchored.forgetPosition();
        fixture.rows = &after;
        anchored.present(.{ .rows = .{ .userdata = &fixture, .count = after.len, .rowFn = Fixture.at, .findFn = Fixture.find } });
        _ = try anchored.widget().draw(anchor_ctx);
        const physical = for (anchored.shown_at) |span| {
            if (span.target) |target| if (std.meta.eql(target, hovered)) break span.row;
        } else return error.TestExpectedEqual;
        if (forget) try std.testing.expect(physical != original) else try std.testing.expectEqual(original, physical);
    }
}

test "GroupedList dates stay with chats and leave inert gaps only between groups at regular heights" {
    const date: Row = .{ .segments = &.{.{ .text = "Today", .style = .{} }}, .heading = true, .date = true };
    const rows: []const Row = &.{
        .{ .segments = &.{.{ .text = "Pinned", .style = .{} }}, .target = .{ .open = numbered(0) } },
        date,
        .{ .segments = &.{.{ .text = "First", .style = .{} }}, .target = .{ .open = numbered(1) } },
        date,
        .{ .segments = &.{.{ .text = "Second", .style = .{} }}, .target = .{ .open = numbered(2) } },
        date,
        .{ .segments = &.{.{ .text = "Last", .style = .{} }}, .target = .{ .open = numbered(3) } },
    };
    var presses: Pressed = .{};
    var list: Self = .{ .props = .{ .rows = .of(&rows), .on_press = presses.press(), .sidebar = true } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx: vxfw.DrawContext = .{ .arena = a, .cell_arena = a, .min = .{}, .max = .{ .width = 30, .height = 9 }, .cell_size = .{} };
    _ = try list.widget().draw(ctx);
    try std.testing.expectEqual(5, list.shown.end);
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = a, .cmds = .empty };
    for ([_]i16{ 1, 2, 4, 5, 7, 8 }) |row| try list.widget().handleEvent(&events, leftPress(0, row));
    try std.testing.expectEqual(0, presses.count);
    try list.widget().handleEvent(&events, leftPress(0, 6));
    try std.testing.expectEqualStrings(&numbered(2), &presses.targets[0].open);
    list.forgetPosition();
    for ([_]u16{ 6, 1, 2, 7, 8, 10 }) |height| {
        ctx.max.height = height;
        for ([_]u32{ 6, 4, 2, 0 }) |selected| {
            list.props.selected = selected;
            _ = try list.widget().draw(ctx);
            try std.testing.expect(list.shown.first <= selected and selected < list.shown.end);
            try std.testing.expect(list.shown_at[list.shown_at.len - 1].target != null);
            var y: i17 = 0;
            for (list.shown_at, 0..) |span, i| {
                if (i > 0 and height > 6 and span.target == null) y += 1;
                try std.testing.expectEqual(y, span.row);
                y += 1;
            }
        }
    }
}

test "multi-select preserves ink and distinguishes a marked row with and without focus" {
    const rows: []const Row = &.{.{ .marked = true, .segments = &.{.{ .text = "Chat", .style = .{ .colour = .strong } }} }};
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 16, .height = 1 }, .cell_size = .{} };
    for (std.enums.values(Caps.Depth)) |depth| for ([_]bool{ false, true }) |day| {
        const caps: Caps = .{ .depth = depth, .background = if (day) .{ 255, 255, 255 } else null };
        var list: Self = .{ .props = .{ .rows = .of(&rows), .caps = caps } };
        const plain = (try list.widget().draw(ctx)).children[0].surface.readCell(2, 0).style;
        list.props.selected = 0;
        const focused = (try list.widget().draw(ctx)).children[0].surface.readCell(2, 0).style;
        try std.testing.expectEqual(widget_style.of(caps, .{ .colour = .strong }).fg, plain.fg);
        try std.testing.expectEqual(plain.fg, focused.fg);
        if (depth == .none) {
            try std.testing.expect(plain.ul_style == .single and !plain.reverse and focused.reverse);
        } else {
            if (!day and depth == .direct) {
                for ([_][3]u8{ plain.bg.rgb, focused.bg.rgb }) |rgb| {
                    try std.testing.expect(rgb[0] < rgb[1] and rgb[1] < rgb[2]);
                }
                try std.testing.expect(focused.bg.rgb[2] > plain.bg.rgb[2]);
            } else if (!day) {
                try std.testing.expectEqual(@as(u8, 17), plain.bg.index);
                try std.testing.expectEqual(@as(u8, 18), focused.bg.index);
            }
            try std.testing.expect(!std.meta.eql(plain.bg, focused.bg));
            try std.testing.expect(!std.meta.eql(plain.bg, widget_style.of(caps, .{}).bg));
            try std.testing.expect(!std.meta.eql(focused.bg, widget_style.of(caps, .{ .background = .selection }).bg));
        }
    };
}

test "upgrade list draws the saved origin while the highlight stays offscreen" {
    const view = overview_view;
    const token: view.Token = .{ .instance = @splat(0xab), .generation = 1 };
    var state: view.State = undefined;
    const storage: *view.Storage = try .create(std.testing.allocator);
    defer storage.destroy(std.testing.allocator);
    state.init(storage, .{ .home = "/work" });
    try view.restore(&state, .{ .selected = .{ .session = numbered(0) }, .top = .{ .reference = numbered(6), .heading = false } });
    try view.testPolling(&state, 100_000, .{ .instance = token.instance, .started_at = 100, .slots = 2, .slots_in_use = 0 });
    var listed: [12]view.Listed = undefined;
    for (&listed, 0..) |*item, at| item.* = .{
        .reference = numbered(at),
        .read_version = token,
        .provider = @import("connection.zig").Name.parse("codex").?,
        .label = "Test row",
        .state = .{ .finished = .{ .since = 100 - at } },
        .state_change_at = 100 - at,
        .subtree_state_change_at = 100 - at,
        .descendant_count = 0,
        .descendant_needs_you_count = 0,
        .first = .{ .position = 1, .admission = 1, .sender = null, .content = .{ .text = .{ .length = 5, .digest = @splat(0xaa) } } },
    };
    _ = try view.step(&state, .{ .list = .{ .page = .{ .rows = listed[0..6], .answer = null } } });
    try std.testing.expect(view.takeRestoredTop(&state) == null);
    _ = try view.step(&state, .{ .list = .{ .page = .{ .rows = listed[6..], .answer = .{ .delta = .full, .since = token } } } });
    const RowsForFrame = @import("overview_rows.zig");
    const rows: RowsForFrame = .{ .state = &state, .width = 28, .caps = .{}, .frame = 0 };
    var list: Self = .{};
    list.present(.{
        .restore_state = &state,
        .selected = @intCast(view.selectedLine(&state).?),
        .rows = .{ .userdata = &rows, .count = @intCast(view.listLength(&state)), .rowFn = RowsForFrame.row },
    });
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 30, .height = 3 }, .cell_size = .{} };
    for (0..2) |_| {
        _ = try list.widget().draw(ctx);
        try std.testing.expectEqual(numbered(6), list.shown_at[0].target.?.open);
        try std.testing.expectEqual(numbered(0), state.selection().session);
        try std.testing.expectEqual(numbered(6), view.saveView(&state, 0).top.?.reference);
    }
}

test "GroupedList rendered presses preserve row gestures across markers and pinned tails" {
    const Gesture = enum { ctrl, shift, plain, alt, right };
    const Source = struct {
        fn count(_: *const anyopaque, first: u32) u32 {
            return 20 -| first;
        }
        fn marker(_: u32, _: std.mem.Allocator) std.mem.Allocator.Error!List.Line {
            return &.{.{ .text = "more" }};
        }
    };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = alloc, .cmds = .empty };
    const tail: vxfw.Text = .{ .text = "Settings" };
    const fold: Target = .{ .fold = .{ .reference = numbered(0), .folded = true } };
    var data: [20]Row = undefined;
    for (&data, 0..) |*row, i| row.* = .{ .segments = &.{.{ .text = "row", .style = .{} }}, .date = i % 2 == 0, .target = .{ .open = numbered(i) }, .alternate_target = .settings, .regions = &.{.{ .start = 0, .end = 2, .target = fold }} };
    const rows: []const Row = &data;
    var source: Rows = .of(&rows);
    source.countFromFn = Source.count;
    const layouts = [_]struct { selected: u32, above: bool, below: bool }{
        .{ .selected = 0, .above = false, .below = false },
        .{ .selected = 10, .above = true, .below = true },
        .{ .selected = 19, .above = true, .below = false },
        .{ .selected = 0, .above = false, .below = true },
    };
    for ([_]bool{ false, true }) |pinned| for (layouts) |layout| {
        var presses: Pressed = .{};
        var list: Self = .{ .props = .{ .rows = source, .selected = layout.selected, .markable = true, .on_press = presses.press(), .tail = if (pinned) .{ .widget = tail.widget(), .rows = 1 } else null }, .aboveFn = Source.marker, .belowFn = Source.marker };
        const height: u16 = if (layout.above or layout.below) 8 else 32;
        const frame = try list.widget().draw(.{ .arena = alloc, .cell_arena = alloc, .min = .{}, .max = .{ .width = 12, .height = height + @as(u16, @intFromBool(pinned)) }, .cell_size = .{} });
        try std.testing.expectEqual(layout.above, list.shown.first > 0);
        try std.testing.expectEqual(layout.below, list.shown.end < rows.len);
        for (0..height) |y| for ([_]i16{ 5, 2, 12 }) |x| for (std.enums.values(Gesture)) |gesture| {
            var mouse = leftPress(x, @intCast(y)).mouse;
            mouse.mods.ctrl = gesture == .ctrl;
            mouse.mods.shift = gesture == .shift;
            mouse.mods.alt = gesture == .alt;
            if (gesture == .right) mouse.button = .right;
            const expected: ?Target = for (list.shown_at) |span| {
                if (span.row != y or x >= 12) continue;
                const target = span.target.?;
                break switch (gesture) {
                    .ctrl, .shift => .{ .mark = .{ .reference = target.open, .range = gesture == .shift } },
                    .plain => if (x == 2) fold else target,
                    .alt, .right => .settings,
                };
            } else null;
            presses.count = 0;
            events.consume_event = false;
            try @import("testing/app_events.zig").mouse(&events, frame, mouse);
            try std.testing.expectEqual(expected != null, events.consume_event);
            mouse.type = .release;
            try @import("testing/app_events.zig").mouse(&events, frame, mouse);
            try std.testing.expectEqual(@as(usize, @intFromBool(expected != null)), presses.count);
            if (expected) |target| try std.testing.expectEqualDeep(target, presses.targets[0]);
        };
    };
}
