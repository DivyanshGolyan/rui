const std = @import("std");
const Caps = @import("terminal.zig").Caps;
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const viewport = @import("ConversationViewport.zig");
const selecting = @import("transcript_selection.zig");
const interruption = @import("interruption.zig");
const TerminalText = @import("TerminalText.zig");
const text_drag = @import("text_drag.zig");
const Spot = text_drag.Spot;
const Self = @This();
const Hover = @import("widgets/Hover.zig");
const more_lines = @import("more_lines.zig");
const style = @import("widget_style.zig");

pub const Props = struct {
    caps: Caps = .{},
    document: *const viewport.Document,
    colour: bool = true,
};

const Look = struct {
    style: vaxis.Style = .{},
    hover_style: vaxis.Style = .{ .ul_style = .single },
    colours: viewport.Colours = .{},
    method: vaxis.gwidth.Method = .unicode,

    fn of(caps: Caps) Look {
        return .{
            .style = style.of(caps, .{}),
            .hover_style = style.of(caps, .{ .background = .hover }),
            .colours = style.colours(caps),
            .method = caps.width,
        };
    }
};

const empty_document: viewport.Document = .{};

props: Props = .{ .document = &empty_document },
look: Look = .{},
first: viewport.Position = .{},
next: viewport.Position = .end,
size: vxfw.Size = .{},
hover: Hover = .{},
more: bool = false,
clipboard: *const @import("Clipboard.zig") = &.{},
handler: ?Handler = null,
selection: ?Selection = null,
drawn: Drawn = .{},

pub const Handler = struct {
    userdata: *anyopaque,
    on_open: ?*const fn (*anyopaque, *vxfw.EventContext, []const u8) anyerror!void = null,
    on_notice: *const fn (*anyopaque, *vxfw.EventContext, []const u8) anyerror!void,
    on_scroll: *const fn (*anyopaque, *vxfw.EventContext, up: bool) anyerror!void,
    on_continue: ?*const fn (*anyopaque, *vxfw.EventContext, viewport.Position) anyerror!void = null,
};

const Selection = struct {
    drag: text_drag.Drag(viewport.Position),
    continuation: ?Continuation,
};

const Point = text_drag.Cell;

const Continuation = struct {
    rect: Hover.Rect,
    position: viewport.Position,
};

const Drawn = struct {
    grid: []const ?viewport.Grid.Row = &.{},
    document: ?*const viewport.Document = null,
    replacements: u32 = 0,
    width: u16 = 0,
    height: u16 = 0,
    line: u64 = 0,
    row: u32 = 0,
    continuation: ?Continuation = null,
};

pub fn widget(self: *Self) vxfw.Widget {
    return .{ .userdata = self, .eventHandler = event, .drawFn = draw };
}

pub fn present(self: *Self, props: Props) void {
    self.props = props;
    self.look = .of(props.caps);
    self.size = .{};
}

pub fn continuation(self: *const Self) ?viewport.Position {
    if (!self.sameDrawnDocument(self.props.document)) return null;
    return if (self.drawn.continuation) |control| control.position else null;
}

pub fn drawnNow(self: *const Self) bool {
    return self.sameDrawnDocument(self.props.document) and self.drawn.width != 0 and self.drawn.height != 0;
}

pub fn dragging(self: *const Self) bool {
    return self.selection != null;
}

pub fn edgeScrollDeadline(self: *const Self) ?u64 {
    const selection = self.selection orelse return null;
    return selection.drag.edge_scroll.scroll_at;
}

pub fn cancelSelection(self: *Self) bool {
    if (self.selection == null) return false;
    self.selection = null;
    return true;
}

fn event(raw: *anyopaque, ctx: *vxfw.EventContext, input: vxfw.Event) anyerror!void {
    const self: *Self = @ptrCast(@alignCast(raw));
    try self.handleEvent(ctx, input, @intCast(@max(std.Io.Clock.awake.now(ctx.io).toMilliseconds(), 0)));
}

fn handleEvent(self: *Self, ctx: *vxfw.EventContext, input: vxfw.Event, now_ms: u64) !void {
    try self.hover.handleEvent(ctx, input);
    switch (input) {
        .mouse => |value| try self.mouse(ctx, value, now_ms),
        // vxfw: sends no release once the pointer has left.
        .mouse_leave, .focus_out => {
            const happened: interruption.Interruption = if (input == .focus_out) .focus_lost else .pointer_left;
            if (interruption.cancels(happened, .document_copy) and self.cancelSelection()) ctx.redraw = true;
        },
        else => {},
    }
}

fn sameDrawnDocument(self: *const Self, document: *const viewport.Document) bool {
    return self.drawn.document == document and self.drawn.replacements == document.replacements;
}

pub fn advance(self: *Self, ctx: *vxfw.EventContext, now_ms: u64, document: *const viewport.Document) !void {
    const selection = if (self.selection) |*value| value else return;
    if (!self.sameDrawnDocument(document)) {
        _ = self.cancelSelection();
        ctx.redraw = true;
        return;
    }
    const handler = self.handler orelse return;
    const edge = selection.drag.edge_scroll.due(now_ms) orelse return;
    try handler.on_scroll(handler.userdata, ctx, edge == .up);
    ctx.redraw = true;
}

fn drawHover(self: *Self, arena: std.mem.Allocator, surface: vxfw.Surface) !void {
    self.hover.targets = &.{};
    const handler = self.handler orelse return;
    var targets: std.ArrayList(Hover.Rect) = .empty;
    if (handler.on_open != null) {
        var peer_hover: selecting.PeerHover = .{};
        for (0..self.drawn.height) |row| {
            const cells = surface.buffer[row * surface.size.width ..][0..surface.size.width];
            try peer_hover.row(self.props.document, cells, row, &self.hover, &targets, arena);
        }
        peer_hover.paint(surface);
    }
    if (handler.on_continue != null) if (self.drawn.continuation) |target| {
        try targets.append(arena, target.rect);
        if (self.hover.contains(target.rect)) self.hovering(surface.buffer[@as(usize, @intCast(target.rect.row)) * surface.size.width ..][0..target.rect.width]);
    };
    self.hover.targets = targets.items;
}

fn continuationAt(self: *const Self, at: Point) ?Continuation {
    const target = self.drawn.continuation orelse return null;
    return if (target.rect.contains(@intCast(at.col), @intCast(at.row))) target else null;
}

fn hovering(self: *const Self, cells: []vaxis.Cell) void {
    for (cells) |*cell| cell.style = Hover.look(cell.style, self.look.hover_style);
}

fn mouse(self: *Self, ctx: *vxfw.EventContext, value: vaxis.Mouse, now_ms: u64) anyerror!void {
    const handler = self.handler orelse return;
    if (!self.drawnNow()) {
        self.selection = null;
        return;
    }
    const at: Point = .{ .row = value.row, .col = value.col };
    switch (value.type) {
        .press => {
            if (value.button != .left) return;
            self.selection = .{
                .drag = .begin(at, try self.spotAt(ctx.alloc, at)),
                .continuation = if (handler.on_continue != null) self.continuationAt(at) else null,
            };
            ctx.consumeEvent();
        },
        .drag => {
            const selection = if (self.selection) |*held| held else return;
            if (!selection.drag.moved(at, try self.spotAt(ctx.alloc, at), self.first, self.drawn.height, now_ms)) return;
            ctx.consumeAndRedraw();
        },
        .release => {
            if (!value.releases(.left)) return;
            const selection = self.selection orelse return;
            self.selection = null;
            ctx.consumeAndRedraw();
            const anchor = switch (selection.drag.release(at)) {
                .copy => |sample| {
                    if (!selecting.valid(self.props.document, selection.drag.head)) return;
                    const head = if (sample) |cell| try self.spotAt(ctx.alloc, cell) else selection.drag.head;
                    const selected = selecting.selection(self.props.document, selection.drag.anchor, head) orelse return;
                    return self.copy(ctx, handler, try selecting.extract(ctx.alloc, self.props.document, selected, .clipboard, &.{}));
                },
                .none => return,
                .click => |spot| spot,
            };
            if (selection.continuation) |target| {
                const current = self.continuationAt(at) orelse return;
                if (!std.meta.eql(target, current)) return;
                if (handler.on_continue) |continued| try continued(handler.userdata, ctx, current.position);
                return;
            }
            if (at.row < 0 or at.row >= self.drawn.height or at.col < 0 or at.col >= self.drawn.width) return;
            if (selecting.opens(self.props.document, anchor)) |id| return if (handler.on_open) |open| open(handler.userdata, ctx, id);
        },
        .motion => {},
    }
}

fn copy(self: *Self, ctx: *vxfw.EventContext, handler: Handler, result: selecting.Copy) !void {
    if (result == .text) {
        defer ctx.alloc.free(result.text.bytes);
        try self.clipboard.text(ctx, result.text.bytes);
    }
    var buffer: [64]u8 = undefined;
    if (selecting.notice(result, &buffer)) |text| try handler.on_notice(handler.userdata, ctx, text);
}

fn layout(self: *const Self) viewport.Layout {
    return .{ .width = self.drawn.width, .method = self.look.method };
}

fn laidFirst(self: *const Self) viewport.Position {
    const offset = selecting.relative(self.props.document, self.drawn.line) orelse return .{};
    return self.props.document.clamp(self.layout(), .{ .offset = offset, .row = self.drawn.row });
}

fn rowPosition(self: *const Self, first: viewport.Position, row: u16) ?viewport.Position {
    if (self.props.document.text().len == 0) return null;
    if (self.props.document.measure(self.layout(), first, row +| 1).rows <= row) return null;
    return self.props.document.down(self.layout(), first, row);
}

fn rowAt(self: *const Self, cells: []const vaxis.Cell, first: viewport.Position, index: u16) selecting.Row {
    return .{ .document = self.props.document, .cells = cells, .line = if (self.rowPosition(first, index)) |position| self.props.document.selectionLine(self.layout(), position) else null };
}

fn spotAt(self: *const Self, gpa: std.mem.Allocator, at: Point) !Spot {
    const last_row: i32 = self.drawn.height - 1;
    const index: u16 = @intCast(std.math.clamp(at.row, 0, last_row));
    const col: i32 = if (at.row < 0) 0 else if (at.row > last_row) self.drawn.width else at.col;
    if (selecting.gridRow(self.drawn.grid, index)) |grid| return selecting.gridSpot(grid, at.col);
    const first = self.laidFirst();
    const cells = try gpa.alloc(vaxis.Cell, self.drawn.width);
    defer gpa.free(cells);
    @memset(cells, .{});
    if (self.rowPosition(first, index)) |position| {
        var screen: vaxis.Screen = .{ .width = self.drawn.width, .height = 1, .width_method = self.look.method, .buf = cells };
        const window: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = screen.width, .height = 1, .screen = &screen };
        _ = self.props.document.draw(window, position, true, false, .{}, .{});
    }
    return self.rowAt(cells, first, index).spot(col);
}

fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *Self = @ptrCast(@alignCast(raw));
    self.hover.targets = &.{};
    const surface = try vxfw.Surface.init(ctx.cell_arena, self.widget(), ctx.max.size());
    defer self.props.document.fitDisplayCells(surface.buffer, surface.size.width);
    self.size = surface.size;
    const shape: viewport.Layout = .{ .width = @max(1, self.size.width), .method = self.look.method };
    self.first = self.props.document.first(shape, self.size.height);
    @memset(surface.buffer, .{ .style = self.look.style });
    var screen: vaxis.Screen = undefined;
    const window = surface.window(ctx.withWidthMethod(self.look.method), &screen);
    const below = if (!self.more or self.size.height < 2) 0 else self.props.document.measure(shape, self.first, std.math.maxInt(usize)).rows;
    var text = window;
    if (below > self.size.height) text.height -= 1;
    var projection: viewport.Grid.Projection = .{ .arena = ctx.arena };
    const drawn = self.props.document.project(text, self.first, true, self.props.colour, self.look.style, self.look.colours, &projection);
    self.next = drawn.next;
    if (below > self.size.height) {
        var quiet = self.look.style;
        quiet.fg = self.look.colours.quiet;
        var line: [more_lines.max_marker_bytes]u8 = undefined;
        const remaining = try ctx.arena.dupe(u8, more_lines.marker(&line, below - drawn.rows));
        _ = window.child(.{ .y_off = text.height, .height = 1 }).print(&.{.{ .text = remaining, .style = quiet }}, .{ .wrap = .none });
    }
    if (!self.sameDrawnDocument(self.props.document)) self.selection = null;
    self.drawn = .{
        .grid = try projection.finish(),
        .document = self.props.document,
        .replacements = self.props.document.replacements,
        .width = surface.size.width,
        .height = text.height,
        .line = self.props.document.origin + @min(self.first.offset, self.props.document.text().len),
        .row = self.first.row,
        .continuation = if (below > self.size.height and surface.size.width != 0) .{
            .rect = .{ .row = text.height, .width = surface.size.width },
            .position = drawn.next,
        } else null,
    };
    try self.drawHover(ctx.arena, surface);
    if (self.selection) |*selection| if (selection.drag.dragging and surface.buffer.len != 0) {
        const width = surface.size.width;
        const height = text.height;
        selection.drag.drawn(self.first, switch (selection.drag.behind(self.first)) {
            .none => null,
            .up => if (selecting.gridRow(self.drawn.grid, 0)) |grid| selecting.gridSpot(grid, selection.drag.pointer.col) else self.rowAt(surface.buffer[0..width], self.first, 0).spot(0),
            .down => if (selecting.gridRow(self.drawn.grid, height - 1)) |grid| selecting.gridSpot(grid, selection.drag.pointer.col) else self.rowAt(surface.buffer[(height - 1) * width ..][0..width], self.first, height - 1).spot(width),
        });
        const selected = selecting.selection(self.props.document, selection.drag.anchor, selection.drag.head) orelse {
            self.selection = null;
            return surface;
        };
        const columns = try ctx.arena.alloc(bool, width);
        var rows = self.props.document.rowsFrom(self.layout(), self.first);
        for (0..height) |index| {
            const cells = surface.buffer[index * width ..][0..width];
            const line = if (rows.next()) |position| self.props.document.selectionLine(self.layout(), position) else null;
            selected.covered(selecting.Row{ .document = self.props.document, .cells = cells, .line = line }, selecting.gridRow(self.drawn.grid, index), columns);
            selecting.highlight(cells, columns);
        }
    };
    return surface;
}

test "DocumentView user text keeps theme contrast without terminal dim" {
    const widget_style = @import("widget_style.zig");
    const view = @import("overview_view.zig");
    const Check = struct {
        fn rgb(c: vaxis.Color) [3]u8 {
            return switch (c) {
                .rgb => |value| value,
                .index => |i| @import("theme.zig").xtermRgb(i),
                else => unreachable,
            };
        }
        const luminance = @import("theme.zig").relativeLuminance;
    };
    const document = try std.testing.allocator.create(viewport.Document);
    defer std.testing.allocator.destroy(document);
    document.* = .{};
    try document.append("\x1b[2muser text\x1b[0m");
    for ([_]?view.Rgb{ .{ 255, 255, 255 }, null }) |background| for ([_]Caps.Depth{ .direct, .indexed }) |depth| {
        const caps: Caps = .{ .width = .unicode, .background = background, .depth = depth };
        const quiet = widget_style.of(caps, .{ .colour = .quiet });
        var transcript: Self = .{};
        transcript.present(.{ .caps = caps, .document = document });
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const surface = try transcript.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 20, .height = 2 }, .cell_size = .{} });
        const cell_style = surface.readCell(0, 0).style;
        try std.testing.expect(!cell_style.dim);
        try std.testing.expectEqual(quiet.fg, cell_style.fg);
        const fg = Check.luminance(Check.rgb(cell_style.fg));
        const bg = Check.luminance(Check.rgb(cell_style.bg));
        try std.testing.expect((@max(fg, bg) + 0.05) / (@min(fg, bg) + 0.05) >= 4.5);
    };
}

test "DocumentView forwards foreground roles and keeps its overflow state quiet" {
    const widget_style = @import("widget_style.zig");
    const document = try std.testing.allocator.create(viewport.Document);
    defer std.testing.allocator.destroy(document);
    document.* = .{};
    try document.append("\x1b[94mu\x1b[90mq\x1b[33ma\x1b[91mf\x1b[0m\n\x1b[2muser text\x1b[0m\nthird\nfourth");
    document.top = .{};
    const caps: Caps = .{ .width = .unicode };
    const colours = widget_style.colours(caps);
    const plain = widget_style.of(caps, .{});
    var transcript: Self = .{ .more = true };
    for ([_]bool{ true, false }) |colour| {
        transcript.present(.{ .caps = caps, .document = document, .colour = colour });
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const surface = try transcript.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 32, .height = 3 }, .cell_size = .{} });
        for ([_]vaxis.Color{ colours.user, colours.quiet, colours.attention, colours.failure }, 0..) |foreground, column| {
            try std.testing.expectEqual(if (colour) foreground else plain.fg, surface.readCell(@intCast(column), 0).style.fg);
        }
        try std.testing.expectEqual(if (colour) colours.quiet else plain.fg, surface.readCell(0, 1).style.fg);
        try std.testing.expectEqualStrings(more_lines.mark, surface.readCell(0, 2).char.grapheme);
        try std.testing.expectEqual(colours.quiet, surface.readCell(0, 2).style.fg);
        for (surface.buffer) |cell| try std.testing.expectEqual(plain.bg, cell.style.bg);
    }
}

test "DocumentView draws only the requested rows and retains the first unread row" {
    const widget_style = @import("widget_style.zig");
    const document = try std.testing.allocator.create(viewport.Document);
    defer std.testing.allocator.destroy(document);
    document.* = .{};
    try document.append("first\nsecond\nthird\nfourth");
    document.top = .{ .offset = 6 };
    const caps: Caps = .{ .width = .unicode };
    var transcript: Self = .{};
    transcript.present(.{ .caps = caps, .document = document });
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const surface = try transcript.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 8, .height = 2 }, .cell_size = .{} });
    try std.testing.expectEqual(@as(usize, 16), surface.buffer.len);
    try std.testing.expectEqualStrings("s", surface.readCell(0, 0).char.grapheme);
    try std.testing.expectEqualStrings("t", surface.readCell(0, 1).char.grapheme);
    try std.testing.expectEqual(viewport.Position{ .offset = 19 }, transcript.next);
    try std.testing.expectEqualStrings("first\nsecond\nthird\nfourth", document.text());
    const plain = widget_style.of(caps, .{});
    for (surface.buffer) |cell| try std.testing.expectEqual(plain.bg, cell.style.bg);
    for ([_]vxfw.Size{ .{ .width = 1, .height = 1 }, .{ .width = 0, .height = 1 }, .{ .width = 1, .height = 0 } }) |size| {
        const resized = try transcript.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = size.width, .height = size.height }, .cell_size = .{} });
        try std.testing.expect(resized.size.width <= size.width and resized.size.height <= size.height);
        try std.testing.expectEqual(viewport.Position{ .offset = 6 }, document.top.?);
    }
    const restored = try transcript.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 8, .height = 2 }, .cell_size = .{} });
    try std.testing.expectEqualDeep(surface.buffer, restored.buffer);
    try std.testing.expectEqual(viewport.Position{ .offset = 19 }, transcript.next);
}

const Harness = struct {
    document: *viewport.Document,
    caps: Caps = .{ .width = .unicode },
    transcript: Self = undefined,
    arena: std.heap.ArenaAllocator,
    ctx: vxfw.EventContext,
    opened: std.ArrayList(u8) = .empty,
    notices: std.ArrayList([]const u8) = .empty,
    clicks: std.ArrayList(viewport.Position) = .empty,
    scrolls: i32 = 0,
    now_ms: u64 = 0,
    size: vxfw.Size,

    fn init(text: []const u8, size: vxfw.Size) !*Harness {
        const gpa = std.testing.allocator;
        const self = try gpa.create(Harness);
        self.* = .{ .document = try gpa.create(viewport.Document), .arena = .init(gpa), .ctx = .{ .io = std.testing.io, .alloc = gpa, .cmds = .empty }, .size = size };
        self.document.* = .{};
        try self.document.append(text);
        try self.document.prepare();
        self.transcript = .{ .handler = .{ .userdata = self, .on_open = open, .on_notice = notice, .on_scroll = scroll, .on_continue = click } };
        self.transcript.present(.{ .caps = self.caps, .document = self.document });
        _ = try self.frame();
        return self;
    }

    fn deinit(self: *Harness) void {
        const gpa = std.testing.allocator;
        self.clearCommands();
        self.ctx.cmds.deinit(gpa);
        for (self.notices.items) |text| gpa.free(text);
        self.notices.deinit(gpa);
        self.opened.deinit(gpa);
        self.clicks.deinit(gpa);
        self.arena.deinit();
        gpa.destroy(self.document);
        gpa.destroy(self);
    }

    fn frame(self: *Harness) !vxfw.Surface {
        self.transcript.present(.{ .caps = self.caps, .document = self.transcript.props.document });
        return self.transcript.widget().draw(.{ .arena = self.arena.allocator(), .cell_arena = self.arena.allocator(), .min = .{}, .max = .{ .width = self.size.width, .height = self.size.height }, .cell_size = .{} });
    }

    fn send(self: *Harness, kind: vaxis.Mouse.Type, col: i16, row: i16) !void {
        try self.transcript.handleEvent(&self.ctx, .{ .mouse = .{ .col = col, .row = row, .button = if (kind == .motion) .none else .left, .mods = .{}, .type = kind } }, self.now_ms);
    }

    fn elapsed(self: *Harness, ms: u64) !void {
        self.now_ms += ms;
        try self.transcript.advance(&self.ctx, self.now_ms, self.document);
    }

    fn drag(self: *Harness, from: [2]i16, to: [2]i16) !void {
        try self.send(.press, from[0], from[1]);
        try self.send(.drag, to[0], to[1]);
        _ = try self.frame();
    }

    fn copies(self: *Harness, buffer: []u8) []const u8 {
        var length: usize = 0;
        for (self.ctx.cmds.items) |command| switch (command) {
            .copy_to_clipboard => |text| {
                if (length != 0) {
                    buffer[length] = '|';
                    length += 1;
                }
                @memcpy(buffer[length..][0..text.len], text);
                length += text.len;
            },
            else => {},
        };
        self.clearCommands();
        return buffer[0..length];
    }

    fn clearCommands(self: *Harness) void {
        for (self.ctx.cmds.items) |command| if (command == .copy_to_clipboard) std.testing.allocator.free(command.copy_to_clipboard);
        self.ctx.cmds.clearRetainingCapacity();
    }

    fn reversed(surface: vxfw.Surface, row: u16, buffer: []u8) []const u8 {
        var length: usize = 0;
        for (0..surface.size.width) |column| {
            const cell = surface.readCell(@intCast(column), row);
            buffer[length] = if (cell.style.reverse) '#' else '.';
            length += 1;
        }
        return buffer[0..length];
    }

    fn open(raw: *anyopaque, _: *vxfw.EventContext, id: []const u8) anyerror!void {
        const self: *Harness = @ptrCast(@alignCast(raw));
        try self.opened.appendSlice(std.testing.allocator, id);
    }

    fn notice(raw: *anyopaque, _: *vxfw.EventContext, text: []const u8) anyerror!void {
        const self: *Harness = @ptrCast(@alignCast(raw));
        try self.notices.append(std.testing.allocator, try std.testing.allocator.dupe(u8, text));
    }

    fn click(raw: *anyopaque, _: *vxfw.EventContext, position: viewport.Position) anyerror!void {
        const self: *Harness = @ptrCast(@alignCast(raw));
        try self.clicks.append(std.testing.allocator, position);
    }

    fn scroll(raw: *anyopaque, _: *vxfw.EventContext, up: bool) anyerror!void {
        const self: *Harness = @ptrCast(@alignCast(raw));
        self.scrolls += if (up) -1 else 1;
        const shape: viewport.Layout = .{ .width = self.size.width, .method = self.transcript.look.method };
        self.document.top = if (up) self.document.up(shape, self.transcript.first, 1) else self.document.down(shape, self.transcript.first, 1).min(self.document.bottom(shape, self.size.height));
    }
};

test "DocumentView sends only the selected lines across a large document" {
    const gpa = std.testing.allocator;
    const row = "0" ++ @as([79]u8, @splat('x')) ++ "\n";
    var text: std.Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    try text.writer.writeAll("prefix\n");
    for (0..1000) |_| try text.writer.writeAll(row);
    try text.writer.writeAll("end suffix\n");
    const h = try Harness.init(text.written(), .{ .width = 90, .height = 3 });
    defer h.deinit();
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    h.transcript.clipboard = &.{ .out = &output.writer };
    h.document.top = .{};
    _ = try h.frame();
    try h.send(.press, 0, 1);
    h.document.top = .{ .offset = "prefix\n".len + row.len * 998 };
    _ = try h.frame();
    try h.send(.drag, 2, 2);
    try h.send(.release, 2, 2);
    const selected = text.written()["prefix\n".len .. text.written().len - " suffix\n".len];
    const encoder = std.base64.standard.Encoder;
    const expected = try gpa.alloc(u8, encoder.calcSize(selected.len));
    defer gpa.free(expected);
    const frame = output.written();
    try std.testing.expectEqual(expected.len + 9, frame.len);
    try std.testing.expectEqualStrings(encoder.encode(expected, selected), frame[7 .. frame.len - 2]);
    try std.testing.expectEqualStrings("Sent 1001 lines to clipboard", h.notices.items[0]);
}

test "a drag highlights the text it crosses, copies it once on release and clears" {
    const h = try Harness.init(TerminalText.leader_on ++ "›" ++ TerminalText.leader_off ++ " \x1b[2mfix the flaky store test\x1b[8m14:20\x1b[0m\n\nnext line\n", .{ .width = 16, .height = 4 });
    defer h.deinit();
    var copied: [256]u8 = undefined;
    var row: [16]u8 = undefined;
    try h.drag(.{ 6, 0 }, .{ 3, 1 });
    const held = try h.frame();
    try std.testing.expectEqualStrings("......##########", Harness.reversed(held, 0, &row));
    try std.testing.expectEqualStrings("..##............", Harness.reversed(held, 1, &row));
    try std.testing.expectEqualStrings("", h.copies(&copied));
    try h.send(.release, 3, 1);
    try std.testing.expectEqualStrings("the flaky st", h.copies(&copied));
    try std.testing.expectEqualStrings("Sent 1 line to clipboard", h.notices.items[0]);
    const after = try h.frame();
    for (0..4) |index| try std.testing.expectEqualStrings("................", Harness.reversed(after, @intCast(index), &row));
    try h.drag(.{ 12, 3 }, .{ 0, 0 });
    try h.send(.release, 0, 0);
    try std.testing.expectEqualStrings("› fix the flaky store test\n\nnext line", h.copies(&copied));
    try std.testing.expectEqualStrings("Sent 3 lines to clipboard", h.notices.items[1]);
    try std.testing.expectEqual(@as(usize, 0), h.opened.items.len);
}

test "a press and release on one cell is a click, and only a peer's name opens" {
    const name = TerminalText.link_open ++ TerminalText.session_link ++ "k7m2qx" ++ TerminalText.link_end ++ "\x1b[4mPlan" ++ TerminalText.link_close ++ "\x1b[0m\x1b[2;8m";
    const h = try Harness.init("\x1b[2;8m← Received message from " ++ name ++ "\x1b[0m\nSee " ++ TerminalText.link_open ++ "https://r.dev" ++ TerminalText.link_end ++ "docs" ++ TerminalText.link_close ++ "\n", .{ .width = 40, .height = 3 });
    defer h.deinit();
    var copied: [64]u8 = undefined;
    for ([_]i16{ 23, 28, 5 }) |column| {
        try h.send(.press, column, 0);
        try h.send(.release, column, 0);
    }
    try h.send(.press, 4, 1);
    try h.send(.release, 4, 1);
    try std.testing.expectEqualStrings("", h.opened.items);
    try std.testing.expectEqual(@as(usize, 0), h.clicks.items.len);
    try h.send(.press, 27, 0);
    try h.transcript.widget().handleEvent(&h.ctx, .{ .mouse = .{ .col = 27, .row = 0, .button = .right, .type = .release, .mods = .{} } });
    try std.testing.expectEqualStrings("", h.opened.items);
    try h.send(.release, 27, 0);
    try std.testing.expectEqualStrings("k7m2qx", h.opened.items);
    try std.testing.expectEqual(@as(usize, 0), h.clicks.items.len);
    try h.send(.press, 24, 0);
    try h.send(.drag, 30, 0);
    try h.send(.release, 30, 0);
    try std.testing.expectEqualStrings("k7m2qx", h.opened.items);
    try std.testing.expectEqualStrings("Plan", h.copies(&copied));
    try h.send(.press, 25, 0);
    try h.send(.drag, 26, 0);
    try h.send(.drag, 25, 0);
    try h.send(.release, 25, 0);
    try std.testing.expectEqualStrings("k7m2qx", h.opened.items);
    try std.testing.expectEqualStrings("l", h.copies(&copied));
    try std.testing.expectEqual(@as(usize, 0), h.clicks.items.len);
    try h.transcript.widget().handleEvent(&h.ctx, .{ .mouse = .{ .col = 27, .row = 0, .button = .right, .mods = .{}, .type = .press } });
    try h.send(.motion, 27, 0);
    try std.testing.expect(!h.transcript.dragging());
    try std.testing.expectEqualStrings("", h.copies(&copied));
}

test "SUI-156 DocumentView focus loss cancels a held Session link gesture" {
    const peer = TerminalText.link_open ++ TerminalText.session_link ++ "k7m2qx" ++ TerminalText.link_end ++ "Plan" ++ TerminalText.link_close;
    for ([_][]const u8{ peer, TerminalText.body_on ++ peer ++ TerminalText.body_off }) |content| {
        const h = try Harness.init(content, .{ .width = 40, .height = 3 });
        defer h.deinit();
        _ = try h.frame();
        try h.send(.press, 2, 0);
        try std.testing.expect(h.transcript.dragging());
        try h.transcript.widget().handleEvent(&h.ctx, .focus_out);
        try std.testing.expect(!h.transcript.dragging());
        try h.send(.release, 2, 0);
        try std.testing.expectEqualStrings("", h.opened.items);
        try h.send(.press, 2, 0);
        try h.send(.release, 2, 0);
        try std.testing.expectEqualStrings("k7m2qx", h.opened.items);
    }
}

test "DocumentView continuation click never follows the link in the last text row" {
    const peer = TerminalText.link_open ++ TerminalText.session_link ++ "k7m2qx" ++ TerminalText.link_end ++ "Plan" ++ TerminalText.link_close;
    const h = try Harness.init("first\n" ++ peer ++ "\nthird\nfourth", .{ .width = 24, .height = 3 });
    defer h.deinit();
    h.document.top = .{};
    h.transcript.more = true;
    _ = try h.frame();
    const next = h.transcript.continuation().?;
    try h.send(.press, 0, 2);
    try h.send(.release, 0, 2);
    try std.testing.expectEqualStrings("", h.opened.items);
    try std.testing.expectEqualSlices(viewport.Position, &.{next}, h.clicks.items);
    h.document.clear();
    try h.document.append("replacement");
    try std.testing.expectEqual(null, h.transcript.continuation());
}

test "DocumentView drag release follows a moved pointer without opening a click target" {
    const sender = TerminalText.link_open ++ TerminalText.session_link ++ "k7m2qx" ++ TerminalText.link_end ++ "abcde" ++ TerminalText.link_close;
    const h = try Harness.init("top\n" ++ sender ++ "漢字\nbottom\n", .{ .width = 10, .height = 3 });
    defer h.deinit();
    var copied: [32]u8 = undefined;
    for ([_]struct { start: i16, via: i16, end: i16, text: []const u8 }{
        .{ .start = 0, .via = 1, .end = 3, .text = "abcd" },
        .{ .start = 4, .via = 3, .end = 1, .text = "bcde" },
        .{ .start = 2, .via = 4, .end = 2, .text = "c" },
        .{ .start = 3, .via = 4, .end = 6, .text = "de漢" },
    }) |case| {
        try h.drag(.{ case.start, 1 }, .{ case.via, 1 });
        try h.send(.release, case.end, 1);
        try std.testing.expectEqualStrings(case.text, h.copies(&copied));
    }
    try std.testing.expectEqual(@as(usize, 0), h.opened.items.len);
}

test "DocumentView drag release retires the edge deadline before a new drag" {
    const h = try Harness.init("one\ntwo\nthree\nfour\nfive\nsix\n", .{ .width = 10, .height = 3 });
    defer h.deinit();
    h.document.top = .{ .offset = 4 };
    _ = try h.frame();
    try h.drag(.{ 0, 1 }, .{ 0, 0 });
    try h.elapsed(10);
    try h.send(.release, 0, 0);
    h.clearCommands();
    try h.elapsed(10);
    try h.drag(.{ 0, 1 }, .{ 0, 2 });
    for ([_]u64{ 30, 19, 1, 0, 50 }, [_]i32{ 0, 0, 1, 1, 2 }) |delta, count| {
        try h.elapsed(delta);
        try std.testing.expectEqual(count, h.scrolls);
        try std.testing.expectEqual(@as(usize, 0), h.ctx.cmds.items.len);
        _ = try h.frame();
    }
}

test "a drag held at an edge scrolls one row a tick and selects the rows it brings in" {
    var text: [10 * 7]u8 = undefined;
    for (0..10) |index| _ = std.fmt.bufPrint(text[index * 7 ..][0..7], "line {d}\n", .{index}) catch unreachable;
    const h = try Harness.init(&text, .{ .width = 10, .height = 3 });
    defer h.deinit();
    h.document.top = .{ .offset = 4 * 7 };
    _ = try h.frame();
    var copied: [128]u8 = undefined;
    try h.drag(.{ 9, 1 }, .{ 2, 0 });
    try std.testing.expectEqual(@as(usize, 0), h.ctx.cmds.items.len);
    try h.elapsed(49);
    try std.testing.expectEqual(@as(i32, 0), h.scrolls);
    try h.elapsed(1);
    try h.elapsed(0);
    try std.testing.expectEqual(@as(i32, -1), h.scrolls);
    _ = try h.frame();
    try h.elapsed(50);
    _ = try h.frame();
    try std.testing.expectEqual(@as(i32, -2), h.scrolls);
    try h.send(.release, 2, 0);
    try std.testing.expectEqualStrings("line 2\nline 3\nline 4\nline 5", h.copies(&copied));
    try h.elapsed(50);
    try std.testing.expectEqual(@as(i32, -2), h.scrolls);
    try std.testing.expectEqual(@as(usize, 0), h.ctx.cmds.items.len);
    try h.drag(.{ 0, 1 }, .{ 3, 5 });
    try h.elapsed(50);
    _ = try h.frame();
    try h.send(.release, 3, 5);
    try std.testing.expectEqual(@as(i32, -1), h.scrolls);
    try std.testing.expectEqualStrings("line 3\nline 4\nline 5", h.copies(&copied));
}

test "DocumentView active edge drag survives zero one and two row resizes as deadlines advance" {
    var text: [32 * 7]u8 = undefined;
    for (0..32) |index| _ = try std.fmt.bufPrint(text[index * 7 ..][0..7], "line{d:0>2}\n", .{index});
    for ([_]u16{ 10, 46 }) |width| for ([_]bool{ false, true }) |up| {
        const h = try Harness.init(&text, .{ .width = width, .height = 3 });
        defer h.deinit();
        h.document.top = .{ .offset = 8 * 7 };
        h.transcript.more = true;
        _ = try h.frame();
        try h.drag(.{ 0, 0 }, .{ 0, if (up) -1 else 4 });
        try std.testing.expect(h.transcript.selection.?.drag.dragging);
        const anchor = h.transcript.selection.?.drag.anchor;

        for ([_]u16{ 0, 1, 2, 0, 2, 1 }) |height| {
            h.size.height = height;
            _ = try h.frame();
            h.clearCommands();
            const before = h.scrolls;
            try h.elapsed(50);
            const surface = try h.frame();
            try std.testing.expectEqual(before + @as(i32, if (up) -1 else 1), h.scrolls);
            try std.testing.expectEqual(height, surface.size.height);
            try std.testing.expectEqual(@as(u16, if (height == 2) 1 else height), h.transcript.drawn.height);
            try std.testing.expect(h.transcript.selection.?.drag.dragging);
            try std.testing.expectEqualDeep(anchor, h.transcript.selection.?.drag.anchor);
            if (height < 2) {
                try std.testing.expectEqual(null, h.transcript.continuation());
                if (height == 1) try std.testing.expect(!std.mem.eql(u8, more_lines.mark, surface.readCell(0, 0).char.grapheme));
            } else {
                try std.testing.expect(h.transcript.continuation() != null);
                try std.testing.expectEqualStrings(more_lines.mark, surface.readCell(0, 1).char.grapheme);
            }
            try std.testing.expectEqual(@as(usize, 0), h.ctx.cmds.items.len);
        }
        try h.send(.release, 0, 0);
        try std.testing.expect(!h.transcript.dragging());
        const after_release = h.scrolls;
        h.clearCommands();
        try h.elapsed(50);
        try std.testing.expectEqual(after_release, h.scrolls);
        try std.testing.expectEqual(@as(usize, 0), h.ctx.cmds.items.len);
    };
}

test "a drag on an edge row keeps the pointer's column until the view scrolls" {
    const h = try Harness.init("alpha beta\ngamma delta\nepsilon\n", .{ .width = 16, .height = 3 });
    defer h.deinit();
    var copied: [64]u8 = undefined;
    try h.drag(.{ 6, 0 }, .{ 9, 0 });
    try h.elapsed(50);
    _ = try h.frame();
    try h.send(.release, 9, 0);
    try std.testing.expectEqualStrings("beta", h.copies(&copied));
    h.clearCommands();
    try h.drag(.{ 1, 2 }, .{ 3, 2 });
    try h.elapsed(50);
    _ = try h.frame();
    try h.send(.release, 3, 2);
    try std.testing.expectEqualStrings("psi", h.copies(&copied));
    try std.testing.expectEqual(@as(i32, 0), h.scrolls);
}

test "a press or drag ends without copying when the pointer leaves or the content is replaced" {
    const h = try Harness.init("first line\nsecond line\n", .{ .width = 16, .height = 3 });
    defer h.deinit();
    var copied: [64]u8 = undefined;
    var row: [16]u8 = undefined;
    try h.drag(.{ 0, 0 }, .{ 4, 1 });
    try std.testing.expectEqualStrings("##########......", Harness.reversed(try h.frame(), 0, &row));
    try h.transcript.widget().handleEvent(&h.ctx, .mouse_leave);
    try std.testing.expect(!h.transcript.dragging());
    try std.testing.expectEqualStrings("................", Harness.reversed(try h.frame(), 0, &row));
    try h.send(.release, 4, 1);
    try std.testing.expectEqualStrings("", h.copies(&copied));
    try h.send(.press, 0, 0);
    try h.transcript.widget().handleEvent(&h.ctx, .mouse_leave);
    try h.send(.release, 0, 0);
    try std.testing.expectEqual(@as(usize, 0), h.clicks.items.len);
    try h.drag(.{ 0, 0 }, .{ 4, 1 });
    h.document.clear();
    try h.document.append("other text\nmore\n");
    try std.testing.expectEqualStrings("................", Harness.reversed(try h.frame(), 0, &row));
    try std.testing.expect(!h.transcript.dragging());
    try h.send(.release, 4, 1);
    try std.testing.expectEqualStrings("", h.copies(&copied));
    const page = try std.testing.allocator.create(viewport.Document);
    defer std.testing.allocator.destroy(page);
    page.* = .{};
    try page.append("page text\n");
    try h.drag(.{ 0, 0 }, .{ 4, 1 });
    h.transcript.present(.{ .caps = h.caps, .document = page });
    try std.testing.expectEqualStrings("................", Harness.reversed(try h.frame(), 0, &row));
    try h.send(.release, 4, 1);
    try std.testing.expectEqualStrings("", h.copies(&copied));
    try std.testing.expectEqual(@as(usize, 0), h.notices.items.len);
}

test "a drag over cells drawn before the text changed copies the text they showed" {
    const h = try Harness.init("first\nsecond line\nthird\n", .{ .width = 16, .height = 2 });
    defer h.deinit();
    h.document.top = .{ .offset = "first\n".len };
    _ = try h.frame();
    var copied: [64]u8 = undefined;
    h.document.discardFront(h.document.origin + "first\n".len);
    try h.document.append("fourth\n");
    try h.send(.press, 0, 1);
    try h.send(.drag, 4, 1);
    try h.send(.release, 4, 1);
    try std.testing.expectEqualStrings("third", h.copies(&copied));
}

test "SUI-189 peer hover underlines one complete visible Session link" {
    const link = TerminalText.link_open ++ TerminalText.session_link ++ "k7m2qx" ++ TerminalText.link_end;
    const separated = "See " ++ link ++ "One two" ++ TerminalText.link_close ++ " / " ++ link ++ "Again" ++ TerminalText.link_close ++ "\n";
    const adjacent = "See " ++ link ++ "One two" ++ TerminalText.link_close ++ link ++ "Again" ++ TerminalText.link_close ++ "\n";
    for ([_]struct { width: u16, text: []const u8, other: Hover.Rect }{
        .{ .width = 24, .text = separated, .other = .{ .row = 0, .col = 14, .width = 5 } },
        .{ .width = 24, .text = adjacent, .other = .{ .row = 0, .col = 11, .width = 5 } },
        .{ .width = 7, .text = separated, .other = .{ .row = 2, .width = 5 } },
    }) |case| {
        const h = try Harness.init(case.text, .{ .width = case.width, .height = 4 });
        defer h.deinit();
        const wrapped = case.width == 7;
        const first: Hover.Rect = .{ .row = 0, .col = 4, .width = if (wrapped) 3 else 7 };
        const last: Hover.Rect = .{ .row = 1, .width = 3 };
        const PointCase = struct { col: i16, row: i16, active: enum { first, other, none } };
        for ([_]PointCase{
            .{ .col = 4, .row = 0, .active = .first },
            .{ .col = if (wrapped) 0 else 8, .row = if (wrapped) 1 else 0, .active = .first },
            .{ .col = @intCast(case.other.col), .row = @intCast(case.other.row), .active = .other },
            .{ .col = if (wrapped) 3 else 7, .row = if (wrapped) 1 else 0, .active = .none },
        }) |target| {
            try h.send(.motion, target.col, target.row);
            const frame = try h.frame();
            for (0..frame.size.height) |row| for (0..case.width) |col| {
                const x: i17 = @intCast(col);
                const y: i17 = @intCast(row);
                const expected = switch (target.active) {
                    .first => first.contains(x, y) or (wrapped and last.contains(x, y)),
                    .other => case.other.contains(x, y),
                    .none => false,
                };
                errdefer std.debug.print("width={d}, row={d}, col={d}\n", .{ case.width, row, col });
                try std.testing.expectEqual(expected, frame.readCell(col, row).style.ul_style == .single);
            };
            try h.send(.press, target.col, target.row);
            try h.send(.release, target.col, target.row);
            try std.testing.expectEqualStrings(if (target.active == .none) "" else "k7m2qx", h.opened.items);
            h.opened.clearRetainingCapacity();
        }
    }
    try widePeerHoverWitness();
}

test "SUI-191 DocumentView continuation hovers and activates its painted row" {
    const widget_style = @import("widget_style.zig");
    const h = try Harness.init("first\nsecond\nthird\nfourth\n", .{ .width = 24, .height = 3 });
    defer h.deinit();
    h.document.top = .{};
    h.transcript.more = true;
    _ = try h.frame();
    try std.testing.expectEqualSlices(Hover.Rect, &.{.{ .row = 2, .width = 24 }}, h.transcript.hover.targets);
    try h.send(.motion, 3, 1);
    const outside = try h.frame();
    const plain = widget_style.of(h.caps, .{});
    const hover = widget_style.of(h.caps, .{ .background = .hover });
    try std.testing.expectEqual(plain.bg, outside.readCell(3, 2).style.bg);
    try h.send(.motion, 3, 2);
    const continuation_hover = try h.frame();
    for (0..24) |col| try std.testing.expectEqual(hover.bg, continuation_hover.readCell(col, 2).style.bg);
    try std.testing.expect(h.transcript.selection == null and h.clicks.items.len == 0);
    const next = h.transcript.continuation().?;
    try h.send(.press, 3, 2);
    try h.send(.release, 3, 2);
    try std.testing.expectEqualSlices(viewport.Position, &.{next}, h.clicks.items);
    try h.transcript.widget().handleEvent(&h.ctx, .mouse_leave);
    const left = try h.frame();
    try std.testing.expectEqual(plain.bg, left.readCell(0, 2).style.bg);
    h.transcript.handler.?.on_open = null;
    h.transcript.handler.?.on_continue = null;
    _ = try h.frame();
    try std.testing.expectEqual(@as(usize, 0), h.transcript.hover.targets.len);
}

test "DocumentView continuation rejects outside and stale presses" {
    const h = try Harness.init("first\nsecond\nthird\nfourth\nfifth\n", .{ .width = 24, .height = 3 });
    defer h.deinit();
    h.document.top = .{};
    h.transcript.more = true;
    _ = try h.frame();
    for ([_]i16{ -1, 24 }) |column| {
        try h.send(.press, column, 2);
        try h.send(.release, column, 2);
    }
    try std.testing.expectEqual(@as(usize, 0), h.clicks.items.len);
    h.size.height = 4;
    _ = try h.frame();
    try h.send(.press, 23, 2);
    h.size.height = 3;
    h.document.top = .{ .offset = 6 };
    _ = try h.frame();
    try h.send(.release, 23, 2);
    try std.testing.expectEqual(@as(usize, 0), h.clicks.items.len);
    h.document.top = .{};
    _ = try h.frame();
    try h.send(.press, 23, 2);
    h.document.top = .{ .offset = 6 };
    _ = try h.frame();
    try h.send(.release, 23, 2);
    try std.testing.expectEqual(@as(usize, 0), h.clicks.items.len);
    try h.send(.press, 23, 2);
    try h.send(.release, 23, 2);
    try std.testing.expectEqual(@as(usize, 1), h.clicks.items.len);
}

fn widePeerHoverWitness() !void {
    const peer = TerminalText.link_open ++ TerminalText.session_link ++ "k7m2qx" ++ TerminalText.link_end ++ "設計" ++ TerminalText.link_close;
    const h = try Harness.init("See " ++ peer ++ " end\n", .{ .width = 16, .height = 1 });
    defer h.deinit();
    try std.testing.expectEqualSlices(Hover.Rect, &.{.{ .row = 0, .col = 4, .width = 4 }}, h.transcript.hover.targets);
    try h.transcript.widget().handleEvent(&h.ctx, .mouse_enter);
    try h.send(.motion, 5, 0);
    try std.testing.expectEqual(vaxis.Mouse.Shape.pointer, h.ctx.cmds.items[h.ctx.cmds.items.len - 1].set_mouse_shape);
    const hovered = try h.frame();
    for (4..8) |col| try std.testing.expectEqual(.single, hovered.readCell(col, 0).style.ul_style);
    try std.testing.expect(h.transcript.selection == null and h.opened.items.len == 0);
    try h.send(.press, 5, 0);
    try h.send(.release, 5, 0);
    try std.testing.expectEqualStrings("k7m2qx", h.opened.items);
    try h.transcript.widget().handleEvent(&h.ctx, .mouse_leave);
    try std.testing.expectEqual(vaxis.Mouse.Shape.default, h.ctx.cmds.items[h.ctx.cmds.items.len - 1].set_mouse_shape);
}

test "DocumentView hover and drag highlight measure each visible line a bounded number of times" {
    var measured: [2]usize = undefined;
    const heights = [_]u16{ 64, 2048 };
    for (heights, &measured) |height, *count| {
        const text = try std.testing.allocator.alloc(u8, 2 * @as(usize, height));
        defer std.testing.allocator.free(text);
        for (0..height) |line| @memcpy(text[2 * line ..][0..2], "x\n");
        const h = try Harness.init(text, .{ .width = 8, .height = height });
        defer h.deinit();
        try h.send(.press, 0, 0);
        try h.send(.drag, 1, 0);
        viewport.measured_lines = 0;
        const frame = try h.frame();
        try std.testing.expect(frame.buffer[0].style.reverse);
        count.* = viewport.measured_lines;
    }
    try std.testing.expect(measured[1] <= 32 * measured[0]);
}

test "DocumentView semantic selection keeps authored indentation and marks while excluding tool and quote gutters" {
    const T = TerminalText;
    const bytes = "before\n\n" ++ T.quoted_leader_on ++ "│" ++ T.leader_off ++ "   │ data\n" ++ T.gutter ++ "  output\n\nafter\n";
    const h = try Harness.init(bytes, .{ .width = 16, .height = 6 });
    defer h.deinit();
    for ([_]bool{ false, true }) |reverse| {
        const from: [2]i16 = .{ 3, 1 };
        const to: [2]i16 = .{ 2, 4 };
        const end = if (reverse) from else to;
        try h.drag(if (reverse) to else from, end);
        const held = try h.frame();
        var mask: [16]u8 = undefined;
        try std.testing.expectEqualStrings("................", Harness.reversed(held, 1, &mask));
        try std.testing.expectEqualStrings("..########......", Harness.reversed(held, 2, &mask));
        try std.testing.expectEqualStrings("..########......", Harness.reversed(held, 3, &mask));
        try std.testing.expectEqualStrings("................", Harness.reversed(held, 4, &mask));
        try h.send(.release, end[0], end[1]);
        var copied: [64]u8 = undefined;
        try std.testing.expectEqualStrings("  │ data\n  output", h.copies(&copied));
    }
}

test "DocumentView semantic selection uses logical columns even across narrow layout bands and resizes" {
    const T = TerminalText;
    const col = comptime T.TableMark.left.code();
    const row = comptime T.TableMark.row.code();
    const grid = col ++ "A" ++ col ++ "B" ++ row ++ "a" ++ col ++ "b" ++ row ++ "c" ++ col ++ "d\n";
    for ([_]bool{ false, true }) |reverse| {
        const h = try Harness.init(grid, .{ .width = 4, .height = 15 });
        defer h.deinit();
        const first: [2]i16 = .{ 1, 3 };
        const last: [2]i16 = .{ 1, 13 };
        const end = if (reverse) first else last;
        try h.drag(if (reverse) last else first, end);
        var mask: [13]u8 = undefined;
        const banded = try h.frame();
        for (0..15) |i| {
            const selected = i == 3 or i == 5 or i == 11 or i == 13;
            try std.testing.expectEqualStrings(if (selected) ".##." else "....", Harness.reversed(banded, @intCast(i), mask[0..4]));
        }
        h.size = .{ .width = 13, .height = 7 };
        const wide = try h.frame();
        for (0..7) |i| try std.testing.expectEqualStrings(if (i == 3 or i == 5) ".#####.#####." else ".............", Harness.reversed(wide, @intCast(i), &mask));
        try h.send(.release, end[0], end[1]);
        var copied: [32]u8 = undefined;
        try std.testing.expectEqualStrings("a\tb\nc\td", h.copies(&copied));
        try h.drag(.{ 1, 3 }, .{ 1, 5 });
        try h.send(.release, 8, 5);
        try std.testing.expectEqualStrings("a\tb\nc\td", h.copies(&copied));
    }
}

test "DocumentView continues, selects and scrolls through a line taller than a terminal window" {
    const max = std.math.maxInt(u16);
    const text = try std.testing.allocator.alloc(u8, 2 * max + 9);
    defer std.testing.allocator.free(text);
    @memset(text, 'x');
    @memcpy(text[max - 3 ..][0..8], "aébcdef");
    @memcpy(text[text.len - 5 ..], "tail\n");
    const h = try Harness.init(text, .{ .width = 1, .height = 4 });
    defer h.deinit();
    h.transcript.more = true;
    const shape: viewport.Layout = .{ .width = 1, .method = .unicode };
    const start = h.document.down(shape, .{}, max - 3);
    h.document.top = start;
    const first = try h.frame();
    try std.testing.expectEqualStrings("a", first.readCell(0, 0).char.grapheme);
    try std.testing.expectEqualStrings("é", first.readCell(0, 1).char.grapheme);
    try std.testing.expectEqualStrings("b", first.readCell(0, 2).char.grapheme);
    h.document.top = h.transcript.continuation().?;
    const next = try h.frame();
    try std.testing.expectEqualStrings("c", next.readCell(0, 0).char.grapheme);
    try std.testing.expectEqual(start, h.document.up(shape, h.transcript.first, 3));
    h.document.top = null;
    const last = try h.frame();
    try std.testing.expectEqual(null, h.transcript.continuation());
    try std.testing.expectEqual(viewport.Position.end, h.transcript.next);
    for ("tail", 0..) |_, i| try std.testing.expectEqualStrings("tail"[i..][0..1], last.readCell(0, @intCast(i)).char.grapheme);
    try h.drag(.{ 0, 0 }, .{ 0, 3 });
    try h.send(.release, 0, 3);
    var copied: [16]u8 = undefined;
    try std.testing.expectEqualStrings("tail", h.copies(&copied));
}
