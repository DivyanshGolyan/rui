const std = @import("std");
const glyphs = @import("widgets/glyphs.zig");
const interruption = @import("interruption.zig");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const viewport = @import("ConversationViewport.zig");
const diagram_feed = @import("diagram_feed.zig");
const resident = @import("feed_window.zig");
const Window = resident.Window;
const Feed = resident.Feed;
const View = @import("session_view.zig");
const selecting = @import("transcript_selection.zig");
const text_drag = @import("text_drag.zig");
const copy_gesture = @import("copy_gesture.zig");
const feed_drag = @import("feed_drag.zig");
const Row = selecting.RowFor(@FieldType(Window, "document"));
const Self = @This();
const SessionInput = @import("SessionInput.zig");
const Hover = @import("widgets/Hover.zig");
const PendingText = @import("TerminalText.zig");
const part_text = @import("part_text.zig");
const Caps = @import("terminal.zig").Caps;
const style = @import("widget_style.zig");
const display_text = @import("display_text.zig");
const Reveal = @import("message_reveal.zig").Reveal(resident.Key, @import("tool_fold.zig").Side);

pub const Props = struct {
    caps: Caps = .{},
    welcome: bool = false,
    message_note: ?resident.MessageNote = null,
    tail: ?vxfw.Widget = null,
    retry: ?resident.RetryOffer = null,
    thumbnails: ?Thumbnails = null,
    diagrams: ?*diagram_feed.Diagrams = null,
    colour: bool = true,
    keys: bool = false,
    draft_revision: u64 = 0,
};

const Look = struct {
    style: vaxis.Style = .{},
    hover_style: vaxis.Style = .{ .ul_style = .single },
    selected_style: vaxis.Style = .{ .reverse = true },
    colours: viewport.Colours = .{},
    method: vaxis.gwidth.Method = .unicode,
    quiet: vaxis.Style = .{},
    unicode: bool = true,

    fn of(caps: Caps) Look {
        return .{
            .style = style.of(caps, .{}),
            .hover_style = style.of(caps, .{ .background = .hover }),
            .selected_style = style.of(caps, .{ .background = .selection }),
            .colours = style.colours(caps),
            .method = caps.width,
            .quiet = style.of(caps, .{ .colour = .quiet }),
            .unicode = caps.unicode,
        };
    }
};

window: *Window,
anchor: *Feed,
props: Props = .{},
look: Look = .{},
hover: Hover = .{},
error_hover: ?struct { rect: Hover.Rect, revision: u64 } = null,
size: vxfw.Size = .{},
cell_size: vxfw.Size = .{},
diagram_space: [diagram_feed.capacity]resident.DiagramSpace = undefined,
spaces: usize = 0,
selection_revision: u64 = 0,
clipboard: *const @import("Clipboard.zig") = &.{},
handler: ?Handler = null,
selection: ?Selection = null,
pressed_click: ClickTarget = .elsewhere,
retry_press: ?struct { cell: Cell, offer: u64 } = null,
screen_origin: Origin = .{},
tile_press: ?struct { cell: Cell, opened: Opened } = null,
reveal: Reveal.State = .{},
copied_code: ?struct { target: resident.CodeTarget, until_ms: u64 } = null,
landing: ?struct { key: resident.Key, draft_revision: u64 } = null,
drawn: Drawn = .{},
tile_images: TileImages = .{},

pub const max_tile_images = 32;
const TileImages = struct {
    items: [max_tile_images]resident.Image = undefined,
    tiles: [max_tile_images]?Tile = undefined,
    len: usize = 0,
};
const Tile = struct { row: i32, col: i32, size: vxfw.Size, at: usize, count: usize };

pub const Handler = struct {
    userdata: *anyopaque,
    on_open: ?*const fn (*anyopaque, *vxfw.EventContext, []const u8) anyerror!void = null,
    on_external: ?*const fn (*anyopaque, *vxfw.EventContext, []const u8) anyerror!void = null,
    on_error_copy: ?*const fn (*anyopaque, *vxfw.EventContext, View.ErrorCopy) anyerror!void = null,
    on_copy: ?*const fn (*anyopaque, *vxfw.EventContext, resident.MessageCopy) anyerror!void = null,
    on_notice: *const fn (*anyopaque, *vxfw.EventContext, []const u8) anyerror!void,
    on_scroll: *const fn (*anyopaque, *vxfw.EventContext, up: bool) anyerror!void,
    on_action: ?*const fn (*anyopaque, *vxfw.EventContext, Action) anyerror!void = null,
    on_focus: ?*const fn (*anyopaque, *vxfw.EventContext) anyerror!void = null,
    on_retry: ?*const fn (*anyopaque, *vxfw.EventContext, u64) anyerror!void = null,
    on_image: ?*const fn (*anyopaque, *vxfw.EventContext, Opened) anyerror!void = null,
    quote: ?struct {
        begin: *const fn (*anyopaque) ?SessionInput.Insertion,
        insert: *const fn (*anyopaque, *vxfw.EventContext, SessionInput.Insertion, []const u8) anyerror!void,
    } = null,
};
pub const Opened = struct { digest: [32]u8, at: usize, count: usize };
const Cell = text_drag.Cell;
const Spot = struct {
    pinned: ?Window.PinnedText = null,
    start: resident.Point,
    end: resident.Point,
    field: ?text_drag.Field = null,
};
const QuoteFrame = struct {
    revision: u64 = 0,
    size: vxfw.Size = .{},
    method: vaxis.gwidth.Method = .unicode,
    presentation: resident.Presentation = .{},
};
const Quote = struct { target: SessionInput.Insertion, frame: QuoteFrame };
const LinkFrame = struct { quote: QuoteFrame, visible: Feed.Visible };
const LinkClick = @import("answer_link_click.zig").Click(resident.Point, Cell, LinkFrame);
const Selection = feed_drag.Selection(Spot, Quote, LinkClick, resident.Point, vxfw.Size);
const Purpose = Selection.Purpose;
const Drawn = struct {
    pinned: Window.PinnedText = .{},
    grid: []const ?viewport.Grid.Row = &.{},
    quote: QuoteFrame = .{},
    first: ?resident.Point = null,
    row: u32 = 0,
    pad: u32 = 0,
    width: u16 = 0,
    height: u16 = 0,
    visible: Feed.Visible = .{ .first = 0 },
    peers: []const Hover.Rect = &.{},
    messages: []const Hover.Rect = &.{},
    links: []const LinkRegion = &.{},
    errors: []const ErrorRegion = &.{},
    code: []const CodeRegion = &.{},
    retry_regions: []const RetryRegion = &.{},
    message_note: ?struct { text: []const u8, cells: []const vaxis.Cell } = null,
    reveal: ?Revealed = null,
    actions: []const ActionRegion = &.{},
    anchor: Feed.Anchor = .end,
};
pub const Action = union(enum) { fold: resident.FoldHit, tool: resident.Key, collapsed: View.Collapsed };
const ActionRegion = struct {
    rect: Hover.Rect,
    action: Action,
    offset: usize,
    heading: bool = false,
    lit: bool = true,
};
const ActionClick = struct { action: Action, rect: Hover.Rect, frame: QuoteFrame, anchor: Feed.Anchor };
const Revealed = struct { key: resident.Key, row: u16, mark: ?Hover.Rect };
const ErrorRegion = struct { rect: Hover.Rect, key: resident.Key, copy: View.ErrorCopy, focused: bool };
const CodeRegion = struct { rect: Hover.Rect, target: resident.CodeTarget };

fn RegionClick(comptime Region: type) type {
    return struct { region: Region, frame: QuoteFrame, anchor: Feed.Anchor };
}
const RetryRegion = struct { rect: Hover.Rect, padding: bool = false };
const LinkRegion = struct { rect: Hover.Rect, point: resident.Point };

pub const Origin = struct { row: i32 = 0, col: i32 = 0 };

pub fn originIn(surface: vxfw.Surface, target: vxfw.Widget, row: i32, col: i32) ?Origin {
    if (surface.widget.eql(target)) return .{ .row = row, .col = col };
    for (surface.children) |child| if (originIn(child.surface, target, row + child.origin.row, col + child.origin.col)) |found| return found;
    return null;
}

pub fn findOnScreen(self: *Self, frame: vxfw.Surface) void {
    self.screen_origin = originIn(frame, self.widget(), 0, 0) orelse .{};
}

pub fn screenMouse(self: *Self, ctx: *vxfw.EventContext, at: vaxis.Mouse) !void {
    var local = at;
    local.col -= @intCast(self.screen_origin.col);
    local.row -= @intCast(self.screen_origin.row);
    try self.widget().handleEvent(ctx, .{ .mouse = local });
}

pub fn widget(self: *Self) vxfw.Widget {
    return .{ .userdata = self, .drawFn = draw, .eventHandler = event };
}

pub fn present(self: *Self, props: Props) void {
    if (self.landing) |at| {
        if (at.draft_revision != props.draft_revision) self.landing = null;
    }
    self.props = props;
    self.look = .of(props.caps);
    self.size = .{};
    self.retireFrame();
}

pub fn retireFrame(self: *Self) void {
    self.drawn = .{};
}

pub fn presentation(self: *const Self) resident.Presentation {
    return .{ .space = self.diagram_space[0..self.spaces], .cell = self.cell_size, .thumbnails = self.props.thumbnails, .retry = self.props.retry, .message_note = self.props.message_note, .unicode = self.props.caps.unicode };
}

fn layout(self: *const Self) viewport.Layout {
    return .{ .width = @max(1, self.size.width), .method = self.look.method };
}

fn laidEntries(self: *const Self) []const Feed.Entry {
    return self.window.anchored(self.anchor, self.layout(), self.presentation());
}

pub fn need(self: *Self) Feed.Need {
    return self.anchor.need(self.laidEntries(), self.size.height, self.window.edges());
}

pub fn scroll(self: *Self, rows: i32) void {
    self.reveal.interrupt();
    self.anchor.scroll(self.laidEntries(), self.size.height, rows, self.window.edges());
}

pub fn dragging(self: *const Self) bool {
    return if (self.selection) |held| held.dragging() else false;
}

pub fn selectionHeld(self: *const Self) bool {
    return if (self.selection) |held| held.holding() else false;
}

pub fn capturesSelection(self: *const Self) bool {
    return self.selection != null;
}

pub fn cancelInteraction(self: *Self) bool {
    self.reveal.interrupt();
    return self.cancelSelection();
}

pub fn cancelSelection(self: *Self) bool {
    const held = if (self.selection) |*value| value else {
        self.retry_press = null;
        return false;
    };
    self.reveal.interrupt();
    self.retry_press = null;
    switch (held.cancel()) {
        .dropped => {
            self.selection = null;
            return true;
        },
        .cancelled => return true,
        .kept => return false,
    }
}

fn consumeCancelledPointer(self: *Self, ctx: *vxfw.EventContext, kind: vaxis.Mouse.Type) bool {
    const held = if (self.selection) |*value| value else return false;
    const input: copy_gesture.Input = switch (kind) {
        .press => .press,
        .motion => .motion,
        .drag => .{ .drag = false },
        .release => .{ .release = false },
    };
    switch (held.stale(input)) {
        .pass => return false,
        .consume => {
            ctx.consumeEvent();
            return true;
        },
        .consume_and_end => {
            self.selection = null;
            self.retry_press = null;
            ctx.consumeAndRedraw();
            return true;
        },
        .end => {
            self.selection = null;
            self.retry_press = null;
            ctx.redraw = true;
            return false;
        },
    }
}

fn finishSelection(self: *Self, release: Selection.Release) void {
    self.selection = null;
    if (release != .click) self.reveal.interrupt();
}

fn retireCopyOnMotion(self: *Self) bool {
    const held = self.selection orelse return false;
    if (!held.retiredByMotion()) return false;
    self.finishSelection(.none);
    self.retry_press = null;
    return true;
}

fn retireForPress(self: *Self, button: vaxis.Mouse.Button) bool {
    self.tile_press = null;
    self.retry_press = null;
    const held = self.selection orelse return false;
    const wheel = @import("widgets/pointer.zig").isWheel(button);
    if (!held.replacedByPress(if (wheel) .scroll else .button)) return false;
    self.finishSelection(.none);
    return true;
}

pub fn capturePointerLifecycle(self: *Self, ctx: *vxfw.EventContext, value: vaxis.Mouse) bool {
    switch (value.type) {
        .press => {
            if (value.button != .left or buttonOf(value).modified) self.reveal.interrupt();
            if (self.retireForPress(value.button)) ctx.redraw = true;
            return false;
        },
        .motion => {
            if (self.retireCopyOnMotion()) ctx.redraw = true;
            return false;
        },
        .drag, .release => {
            if (value.type == .release and !buttonOf(value).plain()) self.reveal.interrupt();
            return self.consumeCancelledPointer(ctx, value.type);
        },
    }
}

pub fn cancelQuote(self: *Self) bool {
    const held = self.selection orelse return false;
    return if (held.isQuote()) self.cancelSelection() else false;
}

fn quoteFrame(self: *const Self) QuoteFrame {
    return .{ .revision = self.window.revision, .size = self.size, .method = self.look.method, .presentation = self.presentation() };
}

fn drawnNow(self: *const Self) bool {
    return self.drawn.width != 0 and self.drawn.height != 0 and
        std.meta.eql(self.drawn.quote, self.quoteFrame()) and std.meta.eql(self.drawn.anchor, self.anchor.anchor);
}

fn current(self: *const Self, held: *const Selection) bool {
    const quote = held.quoted() orelse return true;
    return std.meta.eql(quote.frame, self.quoteFrame());
}

pub fn messageAt(self: *const Self, point: resident.Point) ?View.Collapsed {
    return self.window.messageAt(point);
}

fn resolved(self: *const Self, spot: Spot) ?text_drag.Spot {
    const start = self.window.offsetOf(spot.start) orelse return null;
    const end = self.window.offsetOf(spot.end) orelse return null;
    var result: text_drag.Spot = .{ .start = start, .end = end, .field = spot.field };
    if (result.field) |*field| {
        field.table = self.window.offsetOf(.{ .key = spot.start.key, .offset = @intCast(field.table) }) orelse return null;
    }
    return result;
}

fn keyed(self: *const Self, spot: text_drag.Spot) ?Spot {
    const start = self.window.pointAt(@intCast(spot.start)) orelse return null;
    const end = self.window.pointAt(@intCast(spot.end)) orelse return null;
    var result: Spot = .{ .start = start, .end = end, .field = spot.field };
    if (result.field) |*field| {
        const table = self.window.pointAt(@intCast(field.table)) orelse return null;
        if (!std.meta.eql(table.key, start.key)) return null;
        field.table = table.offset;
    }
    return result;
}

fn laidVisible(self: *const Self) Feed.Visible {
    return self.window.visibleFrom(self.drawn.first, self.drawn.row, self.drawn.pad, self.layout(), self.presentation());
}

fn rowPosition(self: *const Self, row: u16) ?viewport.Position {
    return self.window.positionAtWith(self.laidVisible(), row, self.layout(), self.presentation());
}

fn foldHit(self: *const Self, position: viewport.Position) ?resident.FoldHit {
    return self.window.foldAt(position, self.presentation(), self.layout());
}

fn laidRows(self: *const Self) resident.Window.Rows {
    return self.window.rowsWith(self.laidVisible(), self.layout(), self.presentation());
}

fn spotAt(self: *const Self, gpa: std.mem.Allocator, at: Cell) !?Spot {
    if (!self.drawnNow()) return null;
    const last: i32 = self.drawn.height - 1;
    var row: u16 = @intCast(std.math.clamp(at.row, 0, last));
    var col: i32 = if (at.row < 0) 0 else if (at.row > last) self.drawn.width else at.col;
    if (selecting.gridRow(self.drawn.grid, row)) |grid| return self.keyed(selecting.gridSpot(grid, at.col));
    var position = self.rowPosition(row);
    if (position == null) {
        var next = row;
        while (next < self.drawn.height) : (next += 1) if (self.rowPosition(next)) |found| {
            position = found;
            col = 0;
            break;
        };
        if (position == null) while (row > 0) {
            row -= 1;
            if (self.rowPosition(row)) |found| {
                position = found;
                col = self.drawn.width;
                break;
            }
        };
    }
    const line = position orelse return null;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const cells = try scratch.allocator().alloc(vaxis.Cell, self.drawn.width);
    try self.window.paintRow(cells, line, self.presentation(), scratch.allocator());
    const text: Row = .{ .document = &self.window.document, .cells = cells, .line = self.window.selectionLine(self.layout(), line, self.presentation()) };
    var result = self.keyed(text.spot(col)) orelse return null;
    result.pinned = self.drawn.pinned.at(row);
    return result;
}

const Hit = union(enum) {
    tile: Opened,
    retry: u64,
    web: resident.Point,
    error_copy: RegionClick(ErrorRegion),
    code_copy: RegionClick(CodeRegion),
    copy: resident.Key,
    peer,
    action: ActionClick,
    message,
};

fn regionAt(regions: anytype, at: Cell) ?std.meta.Child(@TypeOf(regions)) {
    var lo: usize = 0;
    var hi = regions.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const region = regions[mid];
        const rect = if (@TypeOf(region) == Hover.Rect) region else region.rect;
        if (rect.row < at.row) lo = mid + 1 else hi = mid;
    }
    for (regions[lo..]) |region| {
        const rect = if (@TypeOf(region) == Hover.Rect) region else region.rect;
        if (rect.row != at.row) break;
        if (rect.contains(@intCast(at.col), @intCast(at.row))) return region;
    }
    return null;
}

fn hitAt(self: *const Self, value: vaxis.Mouse) ?Hit {
    const handler = self.handler orelse return null;
    const at: Cell = .{ .row = value.row, .col = value.col };
    if (at.row < 0 or at.col < 0 or at.row >= self.drawn.height or at.col >= self.drawn.width) return null;
    if (handler.on_image != null) if (self.tileAt(at)) |opened| return .{ .tile = opened };
    const retry = if (handler.on_retry != null) regionAt(self.drawn.retry_regions, at) else null;
    if (retry) |region| if (!region.padding) return .{ .retry = self.drawn.quote.presentation.retry.?.offer };
    if (!self.drawnNow()) return null;
    if (handler.on_error_copy != null) if (regionAt(self.drawn.errors, at)) |region| {
        return .{ .error_copy = .{ .region = region, .frame = self.drawn.quote, .anchor = self.drawn.anchor } };
    };
    if (retry != null) return null;
    if (handler.on_copy != null) if (regionAt(self.drawn.code, at)) |region| {
        return .{ .code_copy = .{ .region = region, .frame = self.drawn.quote, .anchor = self.drawn.anchor } };
    };
    if (handler.on_external != null) if (regionAt(self.drawn.links, at)) |link| return .{ .web = link.point };
    if (self.drawn.reveal) |shown| if (shown.mark) |mark| if (mark.contains(value.col, value.row)) return .{ .copy = shown.key };
    if (handler.on_open != null and regionAt(self.drawn.peers, at) != null) return .peer;
    if (handler.on_action != null) if (regionAt(self.drawn.actions, at)) |region| {
        return .{ .action = .{ .action = region.action, .rect = region.rect, .frame = self.drawn.quote, .anchor = self.drawn.anchor } };
    };
    if (handler.on_focus != null and regionAt(self.drawn.messages, at) != null) return .message;
    return null;
}

fn linkHit(self: *const Self, hit: ?Hit) ?LinkClick.Hit {
    const target = hit orelse return null;
    if (target != .web) return null;
    const visible = self.anchor.visible(self.laidEntries(), self.size.height, self.window.edges());
    if (!std.meta.eql(self.drawn.visible, visible)) return null;
    return .{ .target = target.web, .freshness = .{ .quote = self.drawn.quote, .visible = self.drawn.visible } };
}

pub const Thumbnails = resident.Thumbnails;

pub fn beginTileLayout(self: *Self) void {
    self.tile_images.len = 0;
}

pub fn tileImages(self: *const Self) []const resident.Image {
    return self.tile_images.items[0..self.tile_images.len];
}

fn keepTileImage(self: *Self, image: resident.Image, tile: ?Tile) void {
    if (self.tile_images.len == max_tile_images) return;
    self.tile_images.items[self.tile_images.len] = image;
    self.tile_images.tiles[self.tile_images.len] = tile;
    self.tile_images.len += 1;
}

fn tileAt(self: *const Self, at: Cell) ?Opened {
    for (self.tile_images.tiles[0..self.tile_images.len], self.tile_images.items[0..self.tile_images.len]) |target, image| {
        const tile = target orelse continue;
        const inside = at.row >= tile.row and at.row < tile.row + tile.size.height and at.col >= tile.col and at.col < tile.col + tile.size.width;
        if (inside) return .{ .digest = image.digest, .at = tile.at, .count = tile.count };
    }
    return null;
}

fn bandOnScreen(band: []const ?viewport.Position, offset: usize, top: u16, height: u16) bool {
    if (band.len < height) return false;
    for (band[0..height], 0..) |slot, index| {
        const at = slot orelse return false;
        if (at.offset != offset or at.row != top + @as(u16, @intCast(index))) return false;
    }
    return true;
}

fn drawnTiles(self: *Self, measured: []const Diagram, ctx: vxfw.DrawContext, surface: *vxfw.Surface) std.mem.Allocator.Error!void {
    self.beginTileLayout();
    if (self.size.width == 0 or self.size.height == 0) {
        if (self.props.diagrams) |diagrams| if (diagrams.frame == null) diagrams.reconcile(&.{});
        return;
    }
    const tile_presentation = self.presentation();
    const rows = try ctx.arena.alloc(?viewport.Position, self.size.height);
    @memset(rows, null);
    var iterator = self.laidRows();
    for (rows) |*slot| slot.* = iterator.next() orelse break;
    var tiles: std.ArrayList(vxfw.SubSurface) = .empty;
    for (rows, 0..) |first, r| {
        const at = first orelse continue;
        const inset = self.window.lineInset(at.offset, self.layout(), tile_presentation);
        const band = self.window.document.tileBand(at.offset, self.layout().width -| inset) orelse continue;
        if (at.row < band.top) continue;
        if (at.row != band.top and r != 0) {
            if (rows[r - 1]) |previous| if (previous.offset == at.offset) continue;
        }
        const images = self.window.imagesAt(at.offset) orelse continue;
        const arranged = images.arrange(band.text.width, tile_presentation);
        const strip = arranged.strip;
        if (at.row - band.top >= strip.height) continue;
        const retained = images.slice()[0..arranged.keep];
        if (!bandOnScreen(rows[r..], at.offset, band.top, arranged.rows())) {
            for (retained) |image| self.keepTileImage(image, null);
            continue;
        }
        var column: usize = @as(usize, band.text.x) + inset;
        const end = column + band.text.width;
        for (0..strip.shown) |index| {
            const size = arranged.sizes[index];
            const row = r + strip.top(size.height);
            if (index < retained.len) self.keepTileImage(retained[index], if (arranged.placements[index] != null)
                .{ .row = @intCast(row), .col = @intCast(column), .size = size, .at = index, .count = arranged.total }
            else
                null);
            const slot_column: u16 = @intCast(column);
            column += size.width + strip.gap;
            if (arranged.placements[index]) |known| {
                try self.appendTile(ctx, &tiles, row, slot_column, size, known, self.look.style);
            } else {
                const label = try ctx.arena.alloc(u8, part_text.max_compact_label_bytes);
                self.writeText(surface, row, slot_column, end, part_text.compactLabel(@intCast(index + 1), label));
            }
        }
        if (strip.shown < retained.len) for (retained[strip.shown..]) |image| self.keepTileImage(image, null);
        if (strip.shown < arranged.total) {
            const more = try std.fmt.allocPrint(ctx.arena, "+{d}", .{arranged.total - strip.shown});
            self.writeText(surface, r + strip.top(1), column, end, more);
        }
    }
    if (self.props.diagrams) |diagrams| try self.drawnDiagrams(diagrams, measured, ctx, surface, rows, &tiles);
    if (tiles.items.len == 0) return;
    const merged = try ctx.arena.alloc(vxfw.SubSurface, surface.children.len + tiles.items.len);
    @memcpy(merged[0..surface.children.len], surface.children);
    @memcpy(merged[surface.children.len..], tiles.items);
    surface.children = merged;
}

fn writeText(self: *const Self, surface: *vxfw.Surface, row: usize, column: usize, end: usize, text: []const u8) void {
    for (text, 0..) |_, index| {
        const x = column + index;
        if (x >= end or x >= @as(usize, surface.size.width)) break;
        const cell_at = &surface.buffer[row * surface.size.width + x];
        cell_at.char = .{ .grapheme = text[index .. index + 1], .width = 1 };
        cell_at.style.fg = self.look.quiet.fg;
    }
}

fn appendTile(self: *Self, ctx: vxfw.DrawContext, tiles: *std.ArrayList(vxfw.SubSurface), row: usize, slot_column: u16, size: vxfw.Size, known: vaxis.Image.Placement, paper: vaxis.Style) !void {
    const placement = try ctx.cell_arena.create(vaxis.Image.Placement);
    placement.* = known;
    const tile = try vxfw.Surface.init(ctx.cell_arena, tileWidget(self), size);
    @memset(tile.buffer, .{ .style = paper });
    tile.writeCell(0, 0, .{ .image = placement, .style = paper });
    try tiles.append(ctx.arena, .{ .origin = .{ .row = @intCast(row), .col = slot_column }, .surface = tile, .z_index = 1 });
}

const Diagram = struct {
    first_line: usize,
    index: usize,
    start: usize,
    end: usize,
    head: viewport.ContentBand,
    bottom: u16,
    request: diagram_feed.Request,
    digest: [32]u8,
    preview: ?struct { image: vaxis.Image, size: vxfw.Size } = null,
};

fn measureDiagrams(self: *Self, storage: *[diagram_feed.capacity]Diagram) []const Diagram {
    self.spaces = 0;
    const diagrams = self.props.diagrams orelse return &.{};
    const lookup = self.props.thumbnails orelse return &.{};
    const cell = self.cell_size;
    if (!self.props.caps.placesImages() or cell.width == 0 or cell.height == 0) return &.{};
    const source = self.presentation();
    const layout_now = self.layout();
    self.window.bindWidth(layout_now.method);
    var count: usize = 0;
    for (diagrams.retainedBlocks()) |*block| {
        const entry = self.window.retained(block.source.key) orelse continue;
        if (entry.inserted != block.inserted or entry.length < block.end) continue;
        const start = entry.offset + block.start;
        const end = entry.offset + block.end;
        const last = self.window.document.previousLine(end) orelse continue;
        const head = self.window.contentBand(entry.index, start, layout_now, source) orelse continue;
        const tail = if (last == start) head else self.window.contentBand(entry.index, last, layout_now, source) orelse continue;
        if (!std.meta.eql(head.box.text, tail.box.text) or head.sent != tail.sent or head.box.text.width == 0) continue;
        const request = block.request(cell, head.box.text.width, .{ .caps = self.props.caps, .sent = head.sent }, diagrams.day_ms);
        const diagram = &storage[count];
        diagram.* = .{ .first_line = block.source.first, .index = entry.index, .start = start, .end = end, .head = head, .bottom = tail.bottom, .request = request, .digest = request.digest(diagrams.profile) };
        const live = lookup.at(lookup.userdata, diagram.digest);
        if (live) |image| if (!request.fits(image.width, image.height)) continue;
        const first_measurement = block.measured == null;
        if (block.dimensions(diagram.digest, live)) |pixels| {
            const size: vxfw.Size = .{
                .width = @intCast(std.math.divCeil(u32, pixels.width, cell.width) catch unreachable),
                .height = @intCast(std.math.divCeil(u32, pixels.height, cell.height) catch unreachable),
            };
            if (live) |image| diagram.preview = .{ .image = image, .size = size };
            const height = @as(usize, size.height) + head.top + tail.bottom;
            if (self.window.diagramSpace(entry.index, start, last, height, layout_now, source)) |space| {
                if (first_measurement) self.keepDiagramBottom(block.source.key, last - entry.offset, space.rows);
                self.diagram_space[self.spaces] = space;
                self.spaces += 1;
            }
        }
        count += 1;
    }
    return storage[0..count];
}

fn keepDiagramBottom(self: *Self, key: resident.Key, last: usize, growth: u16) void {
    const first = self.drawn.first orelse return;
    if (first.offset != last or first.key.order(key) != .eq) return;
    if (self.anchor.anchor != .at or !std.meta.eql(self.anchor.anchor, self.drawn.anchor)) return;
    const pin = &self.anchor.anchor.at;
    if (pin.key.order(key) == .eq and pin.line == self.drawn.visible.line and pin.row == self.drawn.row) pin.row += growth;
}

fn nearbyDiagram(entries: []const Feed.Entry, visible: Feed.Visible, height: u32, diagram: Diagram, end: usize, gap: u1) bool {
    const index = diagram.index;
    const begin = diagram.first_line;
    const above = index < visible.first or (index == visible.first and end <= visible.line);
    const first = if (above) index else visible.first;
    const last = if (above) visible.first else index;
    var distance: i64 = if (above) @as(i64, visible.row) - visible.pad else @as(i64, visible.pad) - visible.row - height;
    distance += if (above) @as(u32, diagram.bottom) + gap else diagram.head.top;
    for (entries[first..@min(last + 1, entries.len)], first..) |entry, i| {
        const from = if (i != first) 0 else if (above) end else visible.line;
        const to = if (i != last) entry.lines.len else if (above) visible.line else begin;
        if (to < from) return true;
        for (entry.lines[from..to]) |used| {
            distance += used;
            if (distance >= height) return false;
        }
    }
    return distance < height;
}

fn drawnDiagrams(self: *Self, diagrams: *diagram_feed.Diagrams, measured: []const Diagram, ctx: vxfw.DrawContext, surface: *vxfw.Surface, rows: []const ?viewport.Position, tiles: *std.ArrayList(vxfw.SubSurface)) !void {
    var requests: [diagram_feed.capacity]diagram_feed.Request = undefined;
    var count: usize = 0;
    defer if (diagrams.frame == null) diagrams.reconcile(requests[0..count]);
    const demand = diagrams.beginFrame(null);
    const cell = self.cell_size;
    const entries = self.window.heightsWith(self.layout(), self.presentation());
    for (measured) |diagram| {
        if (self.tile_images.len == max_tile_images) break;
        var first: ?usize = null;
        var height: u16 = 0;
        for (rows, 0..) |slot, r| {
            if (slot) |at| if (at.offset >= diagram.start and at.offset < diagram.end) {
                if (first == null) first = r;
                height += 1;
                continue;
            };
            if (first != null) break;
        }
        const lines = entries[diagram.index].lines;
        const text = self.window.document.text()[diagram.start..diagram.end];
        const begin = diagram.first_line;
        const end = begin + std.mem.count(u8, text, "\n");
        if (end > lines.len) continue;
        const gap: u1 = if (end == lines.len) self.window.gapAfter(diagram.index) else 0;
        const first_row = first orelse {
            if (nearbyDiagram(entries, self.drawn.visible, self.size.height, diagram, end, gap)) demand.nearby(diagram.request);
            continue;
        };
        const at = rows[first_row].?;
        const before = std.mem.count(u8, text[0 .. at.offset - diagram.start], "\n");
        var hidden: usize = at.row;
        var total: usize = 0;
        for (lines[begin..end], 0..) |used, line| {
            total += used;
            if (line < before) hidden += used;
        }
        total -|= gap;
        const head = diagram.head;
        const from = @max(hidden, head.top);
        const to = @min(hidden + height, total -| diagram.bottom);
        if (to <= from) {
            demand.nearby(diagram.request);
            continue;
        }
        const request = diagram.request;
        demand.add(request);
        const digest = diagram.digest;
        if (diagram.preview == null) {
            requests[count] = request;
            count += 1;
            if (demand.showSource(digest)) continue;
        }
        const column = head.box.text;
        const top = first_row + from - hidden;
        const paper = if (head.sent) style.of(self.props.caps, .{ .background = .user_message }) else self.look.style;
        for (top..top + (to - from)) |r| {
            const cells = surface.buffer[r * self.size.width + column.x ..][0..column.width];
            @memset(cells, .{ .style = paper });
        }
        const ready = diagram.preview orelse continue;
        const image = ready.image;
        const slot = ready.size;
        const inset = head.top + ((total - diagram.bottom - head.top) -| slot.height) / 2;
        const start = @max(from, inset);
        const stop = @min(to, inset + slot.height);
        if (start >= stop) continue;
        const clip = @import("tile_layout.zig").visiblePreview(image, cell, slot, @intCast(start - inset), @intCast(stop - start)) orelse continue;
        const preview = clip.preview;
        const row = first_row + start - hidden + clip.row;
        const col = column.x + (column.width - preview.size.width) / 2;
        self.keepTileImage(.{ .diagram = true, .digest = digest, .media = .{ .format = .png, .width = image.width, .height = image.height } }, .{ .row = @intCast(row), .col = col, .size = preview.size, .at = 0, .count = 1 });
        try self.appendTile(ctx, tiles, row, col, preview.size, .{ .img_id = image.id, .options = preview.options }, paper);
    }
}

fn tileWidget(self: *Self) vxfw.Widget {
    return .{ .userdata = self, .drawFn = drawTile };
}

fn drawTile(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *Self = @ptrCast(@alignCast(raw));
    const size: vxfw.Size = .{ .width = ctx.max.width orelse 0, .height = ctx.max.height orelse 0 };
    return vxfw.Surface.init(ctx.cell_arena, tileWidget(self), size);
}

fn drawnLinks(self: *Self, arena: std.mem.Allocator, surface: vxfw.Surface) !void {
    const handler = self.handler orelse return;
    if (handler.on_external == null or surface.size.width == 0) return;
    var links: std.ArrayList(LinkRegion) = .empty;
    const width = surface.size.width;
    for (0..surface.size.height) |row| {
        const cells = surface.buffer[row * width ..][0..width];
        var col: usize = 0;
        var previous_uri: []const u8 = "";
        while (col < width) {
            const cell = cells[col];
            const end = @min(@as(usize, width), col + @max(1, cell.char.width));
            defer col = end;
            if (cell.link.uri.len == 0) continue;
            const offset = selecting.linkOffset(&self.window.document, cell) orelse continue;
            if (previous_uri.ptr == cell.link.uri.ptr and previous_uri.len == cell.link.uri.len) {
                const last = &links.items[links.items.len - 1];
                if (@as(usize, @intCast(last.rect.col)) + last.rect.width == col) {
                    last.rect.width += @intCast(end - col);
                    continue;
                }
            }
            const uri = self.window.document.messageWebLinkAt(offset) orelse continue;
            if (!std.mem.eql(u8, uri, cell.link.uri)) continue;
            const point = self.window.pointAt(offset) orelse continue;
            try links.append(arena, .{ .rect = .{ .row = @intCast(row), .col = @intCast(col), .width = @intCast(end - col) }, .point = point });
            previous_uri = cell.link.uri;
        }
    }
    self.drawn.links = links.items;
}

fn drawnRetry(self: *Self, arena: std.mem.Allocator, surface: vxfw.Surface) !void {
    if (self.drawn.quote.presentation.retry == null) return;
    var regions: std.ArrayList(RetryRegion) = .empty;
    const width = surface.size.width;
    for (0..surface.size.height) |row| {
        const cells = surface.buffer[row * width ..][0..width];
        var decorated = false;
        var col: usize = 0;
        while (col < width) {
            const start = col;
            col += 1;
            const part = resident.endingCell(cells[start]) orelse continue;
            if (part == .copy) continue;
            decorated = true;
            if (part == .separator) continue;
            while (col < width and resident.endingCell(cells[col]) == .hint) col += 1;
            try regions.append(arena, .{ .rect = .{ .row = @intCast(row), .col = @intCast(start), .width = @intCast(col - start) } });
        }
        if (decorated) for (cells) |cell| {
            if (self.window.document.cellOffset(cell) != null) break;
        } else try regions.append(arena, .{ .rect = .{ .row = @intCast(row), .width = width }, .padding = true });
    }
    self.drawn.retry_regions = regions.items;
}

pub fn showsMessageAction(self: *const Self, action: @import("session_notice.zig").Key) bool {
    const note = self.drawn.message_note orelse return false;
    const full = action.words(.full);
    if (!std.mem.endsWith(u8, note.text, full)) return false;
    const hint = note.text[note.text.len - full.len ..][0..action.words(.compact).len];
    var first = false;
    for (note.cells) |cell| {
        const offset = cell.char.sourceOffset(hint) orelse continue;
        if (offset == 0) first = true;
        if (offset + 1 == hint.len) return first;
    }
    return false;
}

pub fn drawnRetryOffer(self: *const Self) ?u64 {
    for (self.drawn.retry_regions) |region| if (!region.padding) return self.drawn.quote.presentation.retry.?.offer;
    return null;
}

fn event(raw: *anyopaque, ctx: *vxfw.EventContext, input: vxfw.Event) anyerror!void {
    const self: *Self = @ptrCast(@alignCast(raw));
    switch (input) {
        .mouse => |value| try self.hover.route(ctx, value, self, hitAt, mouse),
        .focus_out => {
            try self.hover.handleEvent(ctx, .mouse_leave);
            const ends = if (self.selection) |held| interruption.cancels(.focus_lost, held.held()) else true;
            if (ends and self.cancelInteraction()) ctx.redraw = true;
        },
        .mouse_leave => {
            try self.hover.handleEvent(ctx, .mouse_leave);
            self.reveal.interrupt();
            self.retry_press = null;
            if (self.selection) |held| if (interruption.cancels(.pointer_left, held.held())) {
                self.selection = null;
                ctx.redraw = true;
            };
        },
        else => {},
    }
}

fn buttonOf(value: vaxis.Mouse) feed_drag.Button {
    return .{ .left = value.button == .left or value.button == .none, .modified = value.mods.alt or value.mods.ctrl or value.mods.shift };
}

fn mouse(self: *Self, ctx: *vxfw.EventContext, value: vaxis.Mouse, hit: ?Hit) !void {
    self.error_hover = if (hit != null and hit.? == .error_copy) .{ .rect = hit.?.error_copy.region.rect, .revision = self.window.revision } else null;
    if (self.capturePointerLifecycle(ctx, value)) return;
    const handler = self.handler orelse return;
    const at: Cell = .{ .row = value.row, .col = value.col };
    if (self.selection) |*held| if (!self.current(held)) {
        _ = self.cancelSelection();
        ctx.consumeAndRedraw();
        return;
    };
    if (try self.tilePressed(ctx, handler, value, at, hit)) return;
    if (try self.retryPressed(ctx, handler, value, at, hit)) return;
    switch (value.type) {
        .press => try self.pressAt(ctx, handler, value, at, hit),
        .drag => try self.dragAt(ctx, at),
        .release => try self.releaseAt(ctx, handler, value, at, hit),
        .motion => {},
    }
}

fn tilePressed(self: *Self, ctx: *vxfw.EventContext, handler: Handler, value: vaxis.Mouse, at: Cell, hit: ?Hit) !bool {
    const pressed = self.tile_press orelse return false;
    switch (value.type) {
        .drag => {
            self.tile_press = null;
            ctx.consumeEvent();
            return true;
        },
        .release => {
            self.tile_press = null;
            ctx.consumeEvent();
            if (!value.releases(.left) or !std.meta.eql(at, pressed.cell)) return true;
            const target = hit orelse return true;
            if (target != .tile) return true;
            const released = target.tile;
            if (std.meta.eql(released, pressed.opened)) {
                if (handler.on_image) |open| try open(handler.userdata, ctx, released);
            }
            return true;
        },
        .press, .motion => {},
    }
    return false;
}

fn retryPressed(self: *Self, ctx: *vxfw.EventContext, handler: Handler, value: vaxis.Mouse, at: Cell, hit: ?Hit) !bool {
    const pressed = self.retry_press orelse return false;
    switch (value.type) {
        .drag => {
            self.retry_press = null;
            ctx.consumeEvent();
            return true;
        },
        .release => {
            self.retry_press = null;
            ctx.consumeEvent();
            if (!buttonOf(value).left or !std.meta.eql(at, pressed.cell)) return true;
            const target = hit orelse return true;
            if (target != .retry or target.retry != pressed.offer) return true;
            if (handler.on_retry) |retry| try retry(handler.userdata, ctx, target.retry);
            return true;
        },
        .press, .motion => {},
    }
    return false;
}

fn pressAt(self: *Self, ctx: *vxfw.EventContext, handler: Handler, value: vaxis.Mouse, at: Cell, hit: ?Hit) !void {
    if (value.button != .left) return;
    const purpose = self.pressPurpose(handler, value) orelse {
        ctx.consumeEvent();
        return;
    };
    if (purpose == .copy and self.pressControl(handler, at, hit)) {
        ctx.consumeEvent();
        return;
    }
    const spot = try self.spotAt(ctx.alloc, at) orelse return self.reveal.interrupt();
    self.pressed_click = self.clickTarget(at, spot, hit);
    self.selection = .begin(purpose, buttonOf(value), at, self.size, spot, self.linkHit(hit));
    ctx.consumeEvent();
}

fn pressPurpose(self: *Self, handler: Handler, value: vaxis.Mouse) ?Purpose {
    if (!value.mods.alt or value.mods.shift or value.mods.ctrl) return .copy;
    const quote = handler.quote orelse return null;
    const target = quote.begin(handler.userdata) orelse return null;
    return .{ .quote = .{ .target = target, .frame = self.drawn.quote } };
}

fn pressControl(self: *Self, handler: Handler, at: Cell, hit: ?Hit) bool {
    if (hit) |target| switch (target) {
        .tile => |opened| self.tile_press = .{ .cell = at, .opened = opened },
        .retry => |offer| self.retry_press = .{ .cell = at, .offer = offer },
        else => return false,
    } else {
        if (handler.on_retry == null) return false;
        const region = regionAt(self.drawn.retry_regions, at) orelse return false;
        if (!region.padding) return false;
    }
    self.reveal.interrupt();
    return true;
}

fn dragAt(self: *Self, ctx: *vxfw.EventContext, at: Cell) !void {
    const held = if (self.selection) |*selection| selection else return;
    switch (held.drag(at)) {
        .ignore => return,
        .start => self.reveal.interrupt(),
        .update => {},
        .consume => {
            ctx.consumeEvent();
            return;
        },
    }
    const head = try self.spotAt(ctx.alloc, at) orelse return;
    held.reached(head, self.drawn.first, self.drawn.row, at, self.drawn.height, nowMs(ctx.io));
    ctx.consumeAndRedraw();
}

fn releaseAt(self: *Self, ctx: *vxfw.EventContext, handler: Handler, value: vaxis.Mouse, at: Cell, hit: ?Hit) !void {
    var held = self.selection orelse return;
    const finished = held.release(at, buttonOf(value), self.linkHit(hit));
    self.finishSelection(finished);
    ctx.consumeAndRedraw();
    if (finished == .none) return;
    if (finished == .copy) if (text_drag.releaseSample(held.pointer, at)) |cell| {
        const previous = self.resolved(held.head) orelse return;
        if (!selecting.valid(&self.window.document, previous)) return;
        held.follow(try self.spotAt(ctx.alloc, cell) orelse return);
    };
    const anchor = self.resolved(held.anchor) orelse return self.reveal.interrupt();
    const head = self.resolved(held.head) orelse return self.reveal.interrupt();
    switch (finished) {
        .none => {},
        .click => |click| try self.releaseClick(ctx, handler, at, click.plain, hit),
        .link => |target| try self.releaseLink(ctx, handler, target),
        .copy => try self.releaseCopy(ctx, handler, held, anchor, head),
    }
}

fn releaseLink(self: *Self, ctx: *vxfw.EventContext, handler: Handler, target: ?Selection.LinkTarget) !void {
    const point = target orelse return;
    const offset = self.window.offsetOf(point) orelse return;
    const uri = self.window.document.messageWebLinkAt(offset) orelse return;
    if (handler.on_external) |open| try open(handler.userdata, ctx, uri);
}

pub fn copyText(self: *Self, ctx: *vxfw.EventContext, text: []const u8) !void {
    self.selection_revision +%= 1;
    try self.clipboard.text(ctx, text);
}

fn releaseCopy(self: *Self, ctx: *vxfw.EventContext, handler: Handler, held: Selection, anchor: text_drag.Spot, head: text_drag.Spot) !void {
    if (self.window.insertedBetween(held.anchor.start.key, held.head.start.key, self.drawn.quote.revision)) return;
    const selected = self.window.selection(held.anchor.pinned, anchor, held.head.pinned, head) orelse return;
    const result = try self.window.extractSelection(ctx.alloc, selected, self.layout(), self.presentation(), if (held.isQuote()) .quote else .clipboard);
    if (held.quoted()) |quoted| {
        switch (result) {
            .text => |text| {
                defer ctx.alloc.free(text.bytes);
                if (handler.quote) |quote| try quote.insert(handler.userdata, ctx, quoted.target, text.bytes);
            },
            .nothing => {},
        }
        return;
    }
    if (result == .text) {
        defer ctx.alloc.free(result.text.bytes);
        try self.copyText(ctx, result.text.bytes);
    }
    var buffer: [64]u8 = undefined;
    if (selecting.notice(result, &buffer)) |text| try handler.on_notice(handler.userdata, ctx, text);
}

const ClickTarget = union(enum) {
    elsewhere,
    error_copy: RegionClick(ErrorRegion),
    code_copy: RegionClick(CodeRegion),
    copy: resident.Key,
    message: @FieldType(Reveal.Event, "message"),
    peer: [@import("session_id.zig").bytes]u8,
    select: resident.Point,
    action: ActionClick,
};

fn clickTarget(self: *const Self, at: Cell, spot: Spot, hit: ?Hit) ClickTarget {
    if (at.row < 0 or at.row >= self.drawn.height or at.col < 0 or at.col >= self.drawn.width) return .elsewhere;
    if (hit) |target| if (target == .copy) return .{ .copy = target.copy };
    const position = self.rowPosition(@intCast(at.row)) orelse return .elsewhere;
    const point = self.window.pointAt(position.offset) orelse return .elsewhere;
    if (hit) |target| switch (target) {
        .peer => if (spot.pinned == null) {
            if (self.resolved(spot)) |cell| if (selecting.opens(&self.window.document, cell)) |peer| return .{ .peer = peer[0..@import("session_id.zig").bytes].* };
        },
        .error_copy => |click| return .{ .error_copy = click },
        .code_copy => |click| return .{ .code_copy = click },
        .action => |action| return .{ .action = action },
        else => {},
    };
    return if (self.window.said(point.key)) |said| .{ .message = .{ .key = point.key, .copyable = said.copyable } } else .{ .select = point };
}

fn releaseClick(self: *Self, ctx: *vxfw.EventContext, handler: Handler, at: Cell, plain: bool, hit: ?Hit) !void {
    const spot = try self.spotAt(ctx.alloc, at) orelse return self.reveal.interrupt();
    const target = self.clickTarget(at, spot, hit);
    if (!std.meta.eql(self.pressed_click, target)) return self.reveal.interrupt();
    if (target == .error_copy) {
        self.reveal.interrupt();
        if (plain) if (handler.on_error_copy) |copy| try copy(handler.userdata, ctx, target.error_copy.region.copy);
        return;
    }
    if (target == .code_copy) {
        self.reveal.interrupt();
        const code = target.code_copy.region.target;
        if (plain) try self.requestCopy(ctx, code.key, code.line);
        return;
    }
    const reveal: Reveal.Event = switch (target) {
        .message => |m| .{ .message = .{ .key = m.key, .copyable = m.copyable and plain } },
        .copy => |key| .{ .copy = key },
        .select => |point| .{ .select = .{ .key = point.key.item() } },
        else => .elsewhere,
    };
    if (try self.revealEvent(ctx, reveal, nowMs(ctx.io))) return;
    if (target == .message or target == .select or target == .action) {
        self.anchor.show(self.laidEntries(), self.drawn.height, spot.start.key, .{ .click = self.laidVisible() }, self.window.edges());
    }
    switch (target) {
        .error_copy, .code_copy => unreachable,
        .copy, .elsewhere => {},
        .message, .select => if (handler.on_focus) |focus| try focus(handler.userdata, ctx),
        .peer => |peer| if (handler.on_open) |open| try open(handler.userdata, ctx, &peer),
        .action => |region| if (handler.on_action) |act| try act(handler.userdata, ctx, region.action),
    }
}

fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *Self = @ptrCast(@alignCast(raw));
    var surface = try vxfw.Surface.init(ctx.cell_arena, self.widget(), ctx.max.size());
    self.size = surface.size;
    self.cell_size = ctx.cell_size;
    if (self.selection) |*held| if (held.outdated(self.size, self.current(held))) {
        _ = self.cancelSelection();
    };
    const tail = if (self.props.tail) |child| try child.draw(ctx.withConstraints(.{}, ctx.max)) else null;
    const tail_height: u16 = if (tail) |child| child.size.height else 0;
    const gap = self.window.placeTail(tail_height);
    var storage: [diagram_feed.capacity]Diagram = undefined;
    const measured = self.measureDiagrams(&storage);
    const entries = self.laidEntries();
    const visible = self.anchor.visible(entries, self.size.height, self.window.edges());
    var screen: vaxis.Screen = undefined;
    const win = surface.window(ctx.withWidthMethod(self.look.method), &screen);
    defer self.window.fitDisplayCells(screen);
    var projection: Window.Projection = .{ .grid = .{ .arena = ctx.arena } };
    const pin_caret = try self.window.drawWithPin(visible, win, self.props.colour, self.look.style, self.look.colours, self.presentation(), ctx.arena, &projection);
    if (self.props.welcome and self.window.count == 0 and self.size.height >= 2) {
        const title = "rui";
        const subtitle = glyphs.text(self.look.unicode, "cotton · light enough to carry far");
        const row = self.size.height / 3;
        _ = win.print(&.{.{ .text = title, .style = self.look.style }}, .{ .row_offset = row, .col_offset = (self.size.width -| @as(u16, title.len)) / 2, .wrap = .none });
        if (row + 1 < self.size.height) {
            const subtitle_width = @import("display_text.zig").width(subtitle, .{ .viewport = self.look.method });
            _ = win.print(&.{.{ .text = subtitle, .style = self.look.quiet }}, .{ .row_offset = row + 1, .col_offset = @intCast((self.size.width -| subtitle_width) / 2), .wrap = .none });
        }
    }

    const first = self.window.topOf(visible);
    self.drawn = .{ .grid = try projection.grid.finish(), .quote = self.quoteFrame(), .first = first, .row = visible.row, .pad = visible.pad, .width = self.size.width, .height = self.size.height, .visible = visible, .anchor = self.anchor.anchor };
    if (projection.message_note) |note| {
        const width: usize = surface.size.width;
        self.drawn.message_note = .{ .text = note.text, .cells = surface.buffer[note.first * width .. note.end * width] };
    }
    self.drawn.reveal = try self.drawReveal(ctx.arena, win, gap != 0);

    if (@as(u32, gap) + tail_height != 0) {
        var row: i64 = visible.pad;
        for (entries[@min(visible.first, entries.len)..], @min(visible.first, entries.len)..) |entry, i| {
            if (entry.key.order(resident.tail_key) == .eq) {
                if (i == visible.first) row -= visible.row;
                row += gap;
                if (tail) |child| if (row < self.size.height and row + child.size.height > 0) {
                    surface.children = try ctx.arena.alloc(vxfw.SubSurface, 1);
                    surface.children[0] = .{ .origin = .{ .row = @intCast(row), .col = 0 }, .surface = child };
                };
                break;
            }
            for (entry.lines, 0..) |height, line| {
                if (i == visible.first and line < visible.line) continue;
                row += height;
                if (i == visible.first and line == visible.line) row -= visible.row;
            }
        }
    }
    try self.drawnTiles(measured, ctx, &surface);
    try self.drawnLinks(ctx.arena, surface);
    try self.drawnRetry(ctx.arena, surface);
    try self.drawHover(ctx, surface, win, pin_caret);
    if (self.selection) |*held| {
        if (held.cancelled()) return surface;
        const anchor = self.resolved(held.anchor) orelse {
            _ = self.cancelSelection();
            return surface;
        };
        _ = self.resolved(held.head) orelse {
            _ = self.cancelSelection();
            return surface;
        };
        if (held.dragging() and self.size.width > 0 and self.size.height > 0) {
            switch (held.redrawn(first, visible.row)) {
                .none => {},
                .up => if (try self.spotAt(ctx.arena, .{ .row = -1, .col = held.pointer.col })) |spot| held.follow(spot),
                .down => if (try self.spotAt(ctx.arena, .{ .row = self.size.height, .col = held.pointer.col })) |spot| held.follow(spot),
            }
            const selected = self.window.selection(held.anchor.pinned, anchor, held.head.pinned, self.resolved(held.head).?) orelse {
                _ = self.cancelSelection();
                return surface;
            };
            const columns = try ctx.arena.alloc(bool, self.size.width);
            var rows = self.laidRows();
            for (0..self.size.height) |row| {
                const position = (rows.next() orelse break) orelse continue;
                const cells = surface.buffer[row * self.size.width ..][0..self.size.width];
                const grid = selecting.gridRow(self.drawn.grid, row);
                const line: viewport.SelectionLine = if (grid == null) self.window.selectionLine(self.layout(), position, self.presentation()) else .{ .offset = position.offset };
                selected.covered(Row{ .document = &self.window.document, .cells = cells, .line = line, .carried = self.drawn.pinned.carried(row) }, grid, columns);
                selecting.highlight(cells, columns);
            }
        }
    }
    return surface;
}

pub fn selectedSpot(self: *const Self) ?Window.Spot {
    return self.reveal.spot();
}

pub fn land(self: *Self, key: resident.Key, exact: bool, draft_revision: u64) void {
    self.landing = if (exact) .{ .key = key.item(), .draft_revision = draft_revision } else null;
    self.select(.{ .key = key });
}

pub fn select(self: *Self, at: Window.Spot) void {
    self.reveal = Reveal.update(self.reveal, .{ .select = at }, 0).state;
    const line: ?u32 = if (at.part) |side| if (self.window.partLine(at.key, side)) |part| part.index else null else null;
    self.anchor.show(self.laidEntries(), self.drawn.height, at.key, .{ .reveal = line }, self.window.edges());
}

pub fn expireReveal(self: *Self, ctx: *vxfw.EventContext, now_ms: u64) !void {
    _ = try self.revealEvent(ctx, .tick, now_ms);
    if (self.copied_code) |done| if (now_ms >= done.until_ms) {
        self.copied_code = null;
        ctx.redraw = true;
    };
}

pub fn advanceDrag(self: *Self, ctx: *vxfw.EventContext, now_ms: u64) !void {
    const held = if (self.selection) |*value| value else return;
    const edge = held.edge_scroll.due(now_ms) orelse return;
    if (self.handler) |handler| try handler.on_scroll(handler.userdata, ctx, edge == .up);
    ctx.redraw = true;
}

fn nowMs(io: std.Io) u64 {
    return @intCast(@max(std.Io.Clock.awake.now(io).toMilliseconds(), 0));
}

pub fn copiedMessage(self: *Self, message: resident.MessageCopy, io: std.Io) void {
    if (message.code_line) |line| {
        self.copied_code = .{ .target = .{ .key = message.key, .line = line }, .until_ms = nowMs(io) +| @import("message_reveal.zig").copied_ms };
        return;
    }
    const revealed_key = self.reveal.revealed() orelse return;
    if (std.meta.eql(revealed_key, message.key)) self.reveal = Reveal.update(self.reveal, .{ .copy = message.key }, nowMs(io)).state;
}

fn requestCopy(self: *Self, ctx: *vxfw.EventContext, key: resident.Key, code_line: ?u64) !void {
    const handler = self.handler orelse return;
    const copy = handler.on_copy orelse return;
    const said = self.window.said(key) orelse return;
    if (code_line == null) {
        if (!said.copyable) return;
        self.reveal = Reveal.update(self.reveal, .{ .select = .{ .key = key } }, 0).state;
    }
    try copy(handler.userdata, ctx, .{ .key = key, .code_line = code_line, .selection_revision = self.selection_revision, .tiles = said.tiled and self.props.caps.placesImages() });
}

fn revealEvent(self: *Self, ctx: *vxfw.EventContext, happened: Reveal.Event, now_ms: u64) !bool {
    const step = Reveal.update(self.reveal, happened, now_ms);
    const before = self.reveal;
    switch (step.effect) {
        .none => self.reveal = step.state,
        .copy => |key| {
            self.reveal.interrupt();
            try self.requestCopy(ctx, key, null);
        },
    }
    if (!std.meta.eql(before.mark, self.reveal.mark)) ctx.redraw = true;
    return step.effect == .copy;
}

fn copyMark(self: *const Self, done: bool) []const u8 {
    if (done) return if (self.look.unicode) "✓" else "sent";
    return if (self.look.unicode) "⧉" else "copy";
}

fn drawReveal(self: *const Self, arena: std.mem.Allocator, win: vaxis.Window, tail_gap: bool) !?Revealed {
    const key = self.reveal.revealed() orelse return null;
    const said = self.window.said(key) orelse return null;
    const index = self.window.indexOf(key).?;
    const row = self.gapBelow(key, tail_gap and index + 1 == self.window.count) orelse return null;
    const time: []const u8 = if (said.time) |value| try arena.dupe(u8, &value) else "";
    const mark = if (said.copyable) self.copyMark(self.reveal.done()) else "";
    const space: []const u8 = if (time.len != 0 and mark.len != 0) "  " else "";
    const mark_cells: u16 = @intCast(display_text.width(mark, .{ .viewport = self.look.method }));
    const cells: u16 = @intCast(time.len + space.len + mark_cells);
    if (cells == 0 or cells > win.width) return null;
    const bubble = viewport.box(win.width, 1).text;
    const col: u16 = switch (said.kind) {
        .sent => (bubble.x + bubble.width) -| cells,
        .answer => 0,
    };
    _ = win.print(&.{
        .{ .text = time, .style = self.look.quiet },
        .{ .text = space, .style = self.look.quiet },
        .{ .text = mark, .style = self.look.quiet },
    }, .{ .row_offset = row, .col_offset = col, .wrap = .none });
    return .{ .key = key, .row = row, .mark = if (mark.len == 0) null else .{ .row = @intCast(row), .col = @intCast(col + cells - mark_cells), .width = mark_cells } };
}

fn gapBelow(self: *const Self, key: resident.Key, before_tail: bool) ?u16 {
    var rows = self.laidRows();
    var last: ?u16 = null;
    var row: u16 = 0;
    while (row < self.drawn.height) : (row += 1) {
        const next = rows.next() orelse return if (before_tail and last != null and last.? + 1 == row) row else null;
        if (next) |position| {
            if (if (self.window.pointAt(position.offset)) |point| point.key.order(key) == .eq else false) {
                last = row;
            } else if (last != null) return null;
        } else if (last) |found| return if (found + 1 == row) row else null;
    }
    return null;
}

fn actionRegion(self: *const Self, position: viewport.Position, source: ?resident.Point, pin: resident.Window.Pin, pin_caret: ?u16, cells: []const vaxis.Cell, row: usize) ?ActionRegion {
    const point = source orelse return null;
    const full: Hover.Rect = .{ .row = @intCast(row), .width = @intCast(cells.len) };
    if (self.foldHit(position)) |hit| return .{
        .rect = full,
        .action = .{ .fold = hit },
        .offset = position.offset,
        .heading = true,
        .lit = !(self.props.colour and self.window.toolOpenAt(position, self.layout(), self.presentation())),
    };
    if (self.window.document.toolHeading(position.offset)) return .{
        .rect = full,
        .action = .{ .tool = point.key.item() },
        .offset = position.offset,
        .heading = true,
        .lit = !(self.props.colour and self.window.toolOpenAt(position, self.layout(), self.presentation())),
    };
    const pinned = row < pin.count;
    if (pinned) if (pin.caret_target) |caret| {
        const col = pin_caret orelse return null;
        return .{
            .rect = .{ .row = full.row, .col = @intCast(col), .width = 1 },
            .action = if (self.window.messageAt(caret)) |target| .{ .collapsed = target } else .{ .tool = point.key.item() },
            .offset = position.offset,
        };
    };
    const span = self.window.messageSpan(point) orelse return null;
    if (pinned) return .{ .rect = full, .action = .{ .collapsed = span.target }, .offset = position.offset };
    var first: ?usize = null;
    var end: usize = 0;
    var col: usize = 0;
    while (col < cells.len) {
        const cell = cells[col];
        const next = @min(cells.len, col + @max(1, cell.char.width));
        defer col = next;
        const owns = if (self.window.document.cellOffset(cell)) |offset|
            offset >= span.start and offset < span.end
        else
            self.window.document.cellIsTruncation(cell);
        if (!owns) continue;
        if (first == null) first = col;
        end = next;
    }
    const start = first orelse return null;
    return .{ .rect = .{ .row = full.row, .col = @intCast(start), .width = @intCast(end - start) }, .action = .{ .collapsed = span.target }, .offset = position.offset };
}

fn copySelected(self: *const Self, key: resident.Key) bool {
    const at = self.selectedSpot() orelse return false;
    return self.props.keys and at.key.order(key) == .eq and at.part == null and at.copy == self.window.separateCopy(key);
}

pub fn focusedError(self: *const Self) ?View.ErrorCopy {
    if (!self.drawnNow()) return null;
    for (self.drawn.errors) |region| if (region.focused and self.copySelected(region.key)) return region.copy;
    return null;
}

pub fn labelsError(self: *const Self) bool {
    if (self.error_hover) |over| if (self.window.revision == over.revision and self.hover.contains(over.rect)) return true;
    const at = self.selectedSpot() orelse return false;
    return self.copySelected(at.key) and self.window.errorAt(.{ .key = at.key, .offset = 0 }) != null;
}

fn drawCodeCopy(self: *const Self, win: vaxis.Window, row: usize, rows: *const resident.Window.Rows, position: viewport.Position) ?CodeRegion {
    const header = rows.codeAt(position) orelse return null;
    const target = header.target;
    const text = header.text;
    const width = PendingText.CodeHeader.action_cells;
    if (text.width < width) return null;
    const end = text.x + text.width;
    const rect: Hover.Rect = .{ .row = @intCast(row), .col = end - width, .width = width };
    const done = if (self.copied_code) |copied| std.meta.eql(copied.target, target) else false;
    const mark = self.copyMark(done);
    const cells = display_text.width(mark, .{ .viewport = self.look.method });
    const col = end - 1 - cells;
    var ink = win.readCell(col, @intCast(row)).?.style;
    ink.fg = self.look.quiet.fg;
    if (self.hover.contains(rect)) ink = Hover.underlined(ink);
    _ = win.print(&.{.{ .text = mark, .style = ink }}, .{ .row_offset = @intCast(row), .col_offset = col, .wrap = .none });
    return .{ .rect = rect, .target = target };
}

fn drawHover(self: *Self, ctx: vxfw.DrawContext, surface: vxfw.Surface, win: vaxis.Window, pin_caret: ?u16) !void {
    const arena = ctx.arena;
    const handler = self.handler orelse return;
    const width = surface.size.width;
    if (width == 0) return;
    var peer_hover: selecting.PeerHover = .{};
    var peers: std.ArrayList(Hover.Rect) = .empty;
    var messages: std.ArrayList(Hover.Rect) = .empty;
    var errors: std.ArrayList(ErrorRegion) = .empty;
    var code: std.ArrayList(CodeRegion) = .empty;
    var actions: std.ArrayList(ActionRegion) = .empty;
    var rows = self.window.rowsWith(self.drawn.visible, self.layout(), self.presentation());
    for (0..surface.size.height) |row| {
        const position = (rows.next() orelse break) orelse continue;
        const cells = surface.buffer[row * width ..][0..width];
        rows.recordPin(&self.drawn.pinned, row, position, cells);
        if (handler.on_copy != null) if (self.drawCodeCopy(win, row, &rows, position)) |region| {
            try code.append(arena, region);
        };
        const source = self.window.pointAt(position.offset);
        if (handler.on_error_copy != null) if (source) |point| {
            if (self.window.errorAt(point)) |copy| {
                var col: usize = 0;
                while (col < cells.len) : (col += 1) {
                    if (resident.endingCell(cells[col]) != .copy) continue;
                    const start = col;
                    while (col < cells.len and resident.endingCell(cells[col]) == .copy) col += 1;
                    const rect: Hover.Rect = .{ .row = @intCast(row), .col = @intCast(start), .width = @intCast(col - start) };
                    const focused = self.copySelected(point.key);
                    try errors.append(arena, .{ .rect = rect, .key = point.key, .copy = copy, .focused = focused });
                    if (focused or self.hover.contains(rect)) for (cells[start..col]) |*cell| {
                        cell.style = Hover.underlined(cell.style);
                    };
                }
            }
        };
        if (self.landing) |at| if (source) |point| {
            if (point.key.item().order(at.key) == .eq) for (cells) |*cell| {
                cell.style.bg = self.look.selected_style.bg;
                if (self.look.selected_style.reverse) cell.style.reverse = true;
            };
        };
        const region = if (handler.on_action != null) self.actionRegion(position, source, rows.pin, pin_caret, cells, row) else null;
        if (region) |action| {
            try actions.append(arena, action);
        } else if (handler.on_focus != null) {
            if (source != null and self.window.messageSpan(source.?) == null) {
                const inset = self.window.lineInset(position.offset, self.layout(), self.presentation());
                if (self.window.document.sentBand(position.offset, width -| inset)) |band|
                    try messages.append(arena, .{ .row = @intCast(row), .col = @as(i17, inset) + band.x, .width = band.width });
            }
        }
        if (handler.on_open != null) try peer_hover.row(&self.window.document, cells, row, &self.hover, &peers, arena);
    }
    self.drawn.errors = errors.items;
    self.drawn.code = code.items;
    self.drawn.actions = actions.items;
    if (handler.on_retry != null) for (self.drawn.retry_regions) |region| {
        if (region.padding) continue;
        const rect = region.rect;
        const start = @as(usize, @intCast(rect.row)) * surface.size.width + @as(usize, @intCast(rect.col));
        if (self.hover.contains(rect)) for (surface.buffer[start..][0..rect.width]) |*cell| {
            cell.style = Hover.underlined(cell.style);
        };
    };
    if (self.drawn.reveal) |shown| if (shown.mark) |mark| {
        if (self.hover.contains(mark)) for (surface.buffer[@as(usize, @intCast(mark.row)) * surface.size.width ..][@intCast(mark.col)..][0..mark.width]) |*cell| {
            cell.style = Hover.underlined(cell.style);
        };
    };
    const selected: ?Reveal.Spot = if (self.props.keys) self.reveal.spot() else null;
    const part_line: ?usize = if (selected) |at| if (at.part) |side| if (self.window.partLine(at.key, side)) |part| part.offset else null else null else null;
    var remaining = actions.items;
    while (remaining.len != 0) {
        const region = remaining[0];
        var count: usize = 1;
        var over = self.hover.contains(region.rect);
        while (count < remaining.len) : (count += 1) {
            const next = remaining[count];
            if (next.rect.row != region.rect.row + @as(i32, @intCast(count)) or next.offset != region.offset or !std.meta.eql(next.action, region.action)) break;
            over = over or self.hover.contains(next.rect);
        }
        const on_item = if (part_line) |offset| region.offset == offset else match: {
            const at = selected orelse break :match false;
            if (at.copy or !region.heading) break :match false;
            const point = self.window.pointAt(region.offset) orelse break :match false;
            const group = region.action == .fold and region.action.fold == .group;
            break :match point.key.order(at.key) == .eq and group == at.group;
        };
        if (on_item or (region.lit and over)) for (remaining[0..count]) |part| {
            const rect = part.rect;
            const start = @as(usize, @intCast(rect.row)) * width + @as(usize, @intCast(rect.col));
            for (surface.buffer[start..][0..rect.width]) |*cell| {
                cell.style = Hover.look(cell.style, if (on_item) self.look.selected_style else self.look.hover_style);
            }
        };
        remaining = remaining[count..];
    }
    peer_hover.paint(surface);
    self.drawn.peers = peers.items;
    self.drawn.messages = messages.items;
}

fn testFrame(self: *Self, arena: std.mem.Allocator, width: u16, height: u16) !vxfw.Surface {
    vxfw.DrawContext.init(.unicode);
    return self.widget().draw(.{ .arena = arena, .cell_arena = arena, .min = .{}, .max = .{ .width = width, .height = height }, .cell_size = .{} });
}

fn presentFrame(self: *Self, arena: std.mem.Allocator, props: Props) !void {
    self.present(props);
    _ = try testFrame(self, arena, 80, 4);
}

fn testWindow() !*Window {
    const window = try std.testing.allocator.create(Window);
    window.* = .{};
    window.at_start = true;
    window.at_end = true;
    return window;
}

fn testCell(surface: vxfw.Surface, row: usize, col: usize) []const u8 {
    return surface.buffer[row * surface.size.width + col].char.grapheme;
}

fn activityScrollRoundTrip() !void {
    const window = try testWindow();
    defer std.testing.allocator.destroy(window);
    try window.append(&.{.{ .key = .{ .position = 10 }, .text = .{ .bytes = "0\n1\n2\n3\n4\n5\n6\n7\n8\n9\na\nb\n" } }});
    var anchor: Feed = .{};
    const tail: vxfw.Text = .{ .text = "work\nqueued" };
    var view: Self = .{ .window = window, .anchor = &anchor };
    view.present(.{ .caps = .{ .width = .unicode }, .tail = tail.widget() });
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const initial = try testFrame(&view, arena.allocator(), 12, 5);
    try std.testing.expectEqualStrings("9", testCell(initial, 0, 0));
    try std.testing.expectEqual(@as(i17, 3), initial.children[0].origin.row);
    try std.testing.expectEqual(@as(u32, 2), window.tail_rows);
    view.scroll(-3);
    const older = try testFrame(&view, arena.allocator(), 12, 5);
    try std.testing.expectEqualStrings("6", testCell(older, 0, 0));
    try std.testing.expectEqual(@as(usize, 0), older.children.len);
    try std.testing.expectEqual(@as(u32, 2), window.tail_rows);
    try std.testing.expectEqual(Feed.Need.none, view.need());
    view.scroll(3);
    const restored = try testFrame(&view, arena.allocator(), 12, 5);
    try std.testing.expect(anchor.following());
    try std.testing.expectEqualDeep(initial.buffer, restored.buffer);
    try std.testing.expectEqual(initial.children[0].origin, restored.children[0].origin);
    try std.testing.expectEqualDeep(initial.children[0].surface.buffer, restored.children[0].surface.buffer);
    window.trim(0, 1);
    try window.append(&.{.{ .key = .{ .position = 20 }, .text = .{ .bytes = "short\n" } }});
    const short = try testFrame(&view, arena.allocator(), 12, 5);
    try std.testing.expectEqualStrings("s", testCell(short, 2, 0));
    try std.testing.expectEqual(@as(i17, 3), short.children[0].origin.row);
    window.at_end = true;
    anchor.apply(.{ .pin = .{ .key = .{ .position = 20 } } });
    const pinned = try testFrame(&view, arena.allocator(), 12, 5);
    try std.testing.expectEqualDeep(short.buffer, pinned.buffer);
    try std.testing.expectEqual(short.children[0].origin, pinned.children[0].origin);
    try std.testing.expect(!anchor.following());
}

test "FeedView selection endpoints survive prepends and edits but not eviction" {
    const window = try testWindow();
    defer std.testing.allocator.destroy(window);
    try window.append(&.{.{ .key = .{ .position = 20 }, .text = .{ .bytes = "alpha beta\ngamma delta\n" } }});
    var anchor: Feed = .{};
    var view: Self = .{ .window = window, .anchor = &anchor };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    _ = try testFrame(&view, arena.allocator(), 16, 2);
    const start = (try view.spotAt(arena.allocator(), .{ .row = 0, .col = 6 })).?;
    const end = (try view.spotAt(arena.allocator(), .{ .row = 1, .col = 4 })).?;
    view.selection = .{ .press = .{ .row = 0, .col = 6 }, .pointer = .{ .row = 1, .col = 4 }, .size = view.size, .anchor = start, .head = end, .phase = .dragging };
    view.scroll(-1);
    try window.prepend(&.{.{ .key = .{ .position = 10 }, .text = .{ .bytes = "older\n" } }});
    const first_copy = try selecting.copy(std.testing.allocator, &window.document, .of(view.resolved(start).?, view.resolved(end).?));
    defer std.testing.allocator.free(first_copy.text.bytes);
    try std.testing.expectEqualStrings("beta\ngamma", first_copy.text.bytes);
    _ = try testFrame(&view, arena.allocator(), 16, 2);
    try std.testing.expect(view.dragging());
    try window.replace(.{ .position = 20 }, .{ .bytes = "a\n" });
    _ = try testFrame(&view, arena.allocator(), 16, 2);
    try std.testing.expect(view.dragging());
    try std.testing.expectEqual(window.document.length, view.resolved(end).?.end);
    window.trim(0, 1);
    _ = try testFrame(&view, arena.allocator(), 16, 2);
    try std.testing.expect(!view.dragging());
}

test "FeedView collapsed targets use keyed byte positions, and a row naming a peer opens its message, else that chat" {
    const window = try testWindow();
    defer std.testing.allocator.destroy(window);
    var prepared: viewport.Sized(1024, true) = .{};
    try prepared.append("first\n" ++ View.Mark.summary ++ "┄ 9 more lines" ++ View.Mark.reset ++ "\nsecond\n" ++ View.Mark.summary ++ "┄ 8 more lines" ++ View.Mark.reset ++ "\n");
    try prepared.prepare();
    const first_mark = prepared.collapsed(0, prepared.text().len).last.?;
    const first = std.mem.indexOf(u8, prepared.text(), "┄").?;
    const a: View.Collapsed = .{ .position = 11, .ordinal = 0, .content = .{ .text = .{ .length = 0, .digest = @splat(0) } } };
    var b = a;
    b.position = 12;
    try window.append(&.{.{ .key = .{ .position = 20 }, .text = resident.Text.fromDocument(&prepared), .messages = &.{ .{ .offset = first, .target = a }, .{ .offset = first_mark, .target = b } } }});
    var anchor: Feed = .{};
    var view: Self = .{ .window = window, .anchor = &anchor };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    _ = try testFrame(&view, arena.allocator(), 30, 4);
    try std.testing.expectEqual(@as(u64, 11), view.messageAt(.{ .key = .{ .position = 20 }, .offset = first }).?.position);
    try std.testing.expect(view.messageAt(.{ .key = .{ .position = 20 }, .offset = 0 }) == null);
    window.trim(1, 0);
    try window.append(&.{.{ .key = .{ .position = 20 }, .text = resident.Text.fromDocument(&prepared), .messages = &.{.{ .offset = first, .target = b }} }});
    try std.testing.expectEqual(@as(u64, 12), view.messageAt(.{ .key = .{ .position = 20 }, .offset = first }).?.position);
    try std.testing.expect(view.messageAt(.{ .key = .{ .position = 20 }, .offset = first_mark }) == null);
    const TerminalText = @import("TerminalText.zig");
    try prepared.append("peer " ++ TerminalText.link_open ++ TerminalText.session_link ++ "k7m2qx" ++ TerminalText.link_end ++ "Plan" ++ TerminalText.link_close ++ "\n");
    try prepared.prepare();
    window.trim(1, 0);
    try window.append(&.{.{ .key = .{ .position = 30 }, .text = resident.Text.fromDocument(&prepared), .messages = &.{.{ .offset = first, .target = a }} }});
    try std.testing.expectEqual(@as(u64, 11), window.itemAct(.{ .position = 30 }).?.act.message.position);
    window.trim(1, 0);
    try window.append(&.{.{ .key = .{ .position = 30 }, .text = resident.Text.fromDocument(&prepared) }});
    try std.testing.expectEqualStrings("k7m2qx", &window.itemAct(.{ .position = 30 }).?.act.session);
}

test "a drawn retry offer appears only on its Turn ending at every width" {
    const window = try testWindow();
    defer std.testing.allocator.destroy(window);
    const words = "× Provider unreachable\n";
    try window.append(&.{
        .{ .key = .{ .position = 10 }, .ended_turn = 7, .text = .{ .bytes = words } },
        .{ .key = .{ .position = 20 }, .ended_turn = 8, .text = .{ .bytes = words } },
        .{ .key = .{ .position = 20, .ordinal = 1 }, .text = .{ .bytes = words } },
    });
    var anchor: Feed = .{};
    var view: Self = .{ .window = window, .anchor = &anchor };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const original = try std.testing.allocator.dupe(u8, window.document.text());
    defer std.testing.allocator.free(original);
    for ([_]?u64{ null, 7, 8, 9 }) |turn| {
        view.present(.{ .caps = .{ .width = .unicode }, .retry = if (turn) |id| .{ .turn = id, .offer = 91 } else null });
        for (1..141) |width| {
            const surface = try testFrame(&view, arena.allocator(), @intCast(width), 180);
            for (window.entries[0..window.count], 0..) |entry, index| {
                const expected_hint = turn != null and entry.ended_turn == turn;
                var expected: viewport.Sized(128, true) = .{ .quotes = true };
                try expected.append(if (expected_hint) "× Provider unreachable · ctrl+r retries\n" else words);
                try expected.prepare();
                const rows = expected.lineRows(.{ .width = @intCast(width), .method = .unicode }, 0);
                try std.testing.expectEqual(@as(u32, rows) + window.gapAfter(index), window.dimensions[index].lines[0]);
                var top: u32 = anchor.visible(window.dimensions[0..window.count], 180, window.edges()).pad;
                for (window.dimensions[0..index]) |before| for (before.lines) |height| {
                    top += height;
                };
                const cells = try arena.allocator().alloc(vaxis.Cell, rows * width);
                @memset(cells, .{});
                var screen: vaxis.Screen = .{ .width = @intCast(width), .height = rows, .width_method = .unicode, .buf = cells };
                const win: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = screen.width, .height = rows, .screen = &screen };
                _ = expected.printLine(win, 0, 0, true, false, .{}, .{});
                const drawn = surface.buffer[top * width ..][0 .. rows * width];
                for (cells, drawn) |want, got| try std.testing.expectEqualStrings(want.char.grapheme, got.char.grapheme);
            }
            try std.testing.expectEqualStrings(original, window.document.text());
            _ = arena.reset(.retain_capacity);
        }
    }
}

const RetryClicks = struct {
    count: usize = 0,
    fn retry(raw: *anyopaque, _: *vxfw.EventContext, offer: u64) !void {
        try std.testing.expectEqual(@as(u64, 91), offer);
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.count += 1;
    }
    fn notice(_: *anyopaque, _: *vxfw.EventContext, _: []const u8) !void {}
    fn scroll(_: *anyopaque, _: *vxfw.EventContext, _: bool) !void {
        return error.UnexpectedRetryScroll;
    }
    fn handler(self: *@This()) Handler {
        return .{ .userdata = self, .on_retry = retry, .on_notice = notice, .on_scroll = @This().scroll };
    }
};

fn retryMouse(view: *Self, ctx: *vxfw.EventContext, at: Cell, kind: vaxis.Mouse.Type) !void {
    try view.widget().handleEvent(ctx, .{ .mouse = .{ .col = @intCast(at.col), .row = @intCast(at.row), .button = .left, .mods = .{}, .type = kind } });
}

test "retry frame exposes a keyboard offer only while hint cells are visible" {
    const window = try testWindow();
    defer std.testing.allocator.destroy(window);
    try window.append(&.{
        .{ .key = .{ .position = 10 }, .text = .{ .bytes = "older text\n" } },
        .{ .key = .{ .position = 20 }, .ended_turn = 8, .text = .{ .bytes = "× Provider unreachable\n" } },
    });
    var anchor: Feed = .{};
    var clicks: RetryClicks = .{};
    var view: Self = .{ .window = window, .anchor = &anchor, .handler = clicks.handler() };
    view.present(.{ .caps = .{ .width = .unicode }, .retry = .{ .turn = 8, .offer = 91 } });
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]u64{ 10, 20 }) |position| {
        anchor.apply(.{ .pin = .{ .key = .{ .position = position } } });
        const surface = try testFrame(&view, arena.allocator(), 8, 1);
        try std.testing.expectEqualStrings(if (position == 10) "o" else "×", testCell(surface, 0, 0));
        try std.testing.expectEqual(@as(?u64, null), view.drawnRetryOffer());
    }
    anchor.follow();
    _ = try testFrame(&view, arena.allocator(), 8, 2);
    try std.testing.expectEqual(@as(?u64, 91), view.drawnRetryOffer());
}

test "retry frame keeps a painted press and release across an unrelated resident fill" {
    const window = try testWindow();
    defer std.testing.allocator.destroy(window);
    try window.append(&.{.{ .key = .{ .position = 20 }, .ended_turn = 8, .text = .{ .bytes = "× The model's reply didn't come through\n" } }});
    var anchor: Feed = .{};
    var clicks: RetryClicks = .{};
    var view: Self = .{ .window = window, .anchor = &anchor, .handler = clicks.handler() };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try presentFrame(&view, arena.allocator(), .{ .caps = .{ .width = .unicode }, .retry = .{ .turn = 8, .offer = 91 } });
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = std.testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(std.testing.allocator);
    const at: Cell = .{ .row = 3, .col = 42 };
    try retryMouse(&view, &ctx, at, .press);
    try window.prepend(&.{.{ .key = .{ .position = 10 }, .text = .{ .bytes = "earlier conversation\n" } }});
    try retryMouse(&view, &ctx, at, .release);
    try std.testing.expectEqual(@as(usize, 1), clicks.count);
}

test "error copy omits even a maximal untrusted report and keeps the retry hint" {
    const protocol = @import("protocol.zig");
    const failure = @import("failure_report.zig");
    var message: [failure.max_stored_bytes]u8 = undefined;
    for (0..message.len / 2) |i| message[i * 2 ..][0..2].* = "\xc2\x85".*;
    var code: protocol.Bounded(protocol.max_code_bytes) = .{};
    try code.set("retry_exhausted");
    const item: protocol.ActivityItem = .{ .position = 20, .at = 1, .value = .{ .turn_ended = .{
        .session = .{ .bytes = "k7m2qx".*, .len = 6 },
        .turn = 8,
        .operation = 1,
        .ending = .provider_unavailable,
        .code = code,
        .content = null,
        .report = try failure.Report.restore(null, false, &message, false),
    } } };
    const Sink = struct {
        doc: viewport.Sized(4096, true) = .{},
        pub fn feed(self: *@This(), bytes: []const u8) !void {
            try self.doc.append(bytes);
        }
        pub fn excluding(_: *@This(), _: u64) void {}
    };
    var sink: Sink = .{};
    _ = try View.render(undefined, "unused", "k7m2qx", undefined, null, item, false, &sink, true, "", .{ .viewport = .unicode }, .none, false);
    try sink.doc.prepare();
    try std.testing.expectEqualStrings("× Retries ran out\n", sink.doc.text());
    const window = try testWindow();
    defer std.testing.allocator.destroy(window);
    try window.append(&.{.{ .key = .{ .position = 20 }, .ended_turn = 8, .text = resident.Text.fromDocument(&sink.doc) }});
    var anchor: Feed = .{};
    var clicks: RetryClicks = .{};
    var view: Self = .{ .window = window, .anchor = &anchor, .handler = clicks.handler() };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try presentFrame(&view, arena.allocator(), .{ .caps = .{ .width = .unicode }, .retry = .{ .turn = 8, .offer = 91 } });
    try std.testing.expectEqual(@as(?u64, 91), view.drawnRetryOffer());
}

test "FeedView retry click hits only painted suffix cells including wrapped tails at every width" {
    const gpa = std.testing.allocator;
    const window = try testWindow();
    defer gpa.destroy(window);
    const words = "× The model's reply didn't come through\n";
    const older = "ctrl+r retries elsewhere\n";
    try window.append(&.{
        .{ .key = .{ .position = 10 }, .text = .{ .bytes = older }, .tight = true },
        .{ .key = .{ .position = 20 }, .ended_turn = 8, .text = .{ .bytes = words }, .tight = true },
    });
    var anchor: Feed = .{};
    var clicks: RetryClicks = .{};
    var view: Self = .{ .window = window, .anchor = &anchor, .handler = clicks.handler() };
    view.present(.{ .caps = .{ .width = .unicode }, .retry = .{ .turn = 8, .offer = 91 } });
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = gpa, .cmds = .empty };
    defer ctx.cmds.deinit(gpa);
    const shown = older ++ "× The model's reply didn't come through · ctrl+r retries\n";
    const start = std.mem.lastIndexOf(u8, shown, "ctrl+r retries").?;
    var expected: viewport.Sized(256, true) = .{ .quotes = true };
    try expected.append(shown);
    try expected.prepare();
    for (1..141) |width| {
        const surface = try testFrame(&view, arena.allocator(), @intCast(width), 180);
        const height = expected.measure(.{ .width = @intCast(width), .method = .unicode }, .{}, 180).rows;
        const cells = try gpa.alloc(vaxis.Cell, width * height);
        defer gpa.free(cells);
        @memset(cells, .{});
        var screen: vaxis.Screen = .{ .width = @intCast(width), .height = @intCast(height), .width_method = .unicode, .buf = cells };
        const win: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = screen.width, .height = screen.height, .screen = &screen };
        _ = expected.draw(win, .{}, true, false, .{}, .{});
        const pad = 180 - height;
        for (cells, 0..) |cell, index| {
            const row = index / width;
            const col = index % width;
            try std.testing.expectEqualStrings(cell.char.grapheme, testCell(surface, pad + row, col));
            const offset = expected.cellOffset(cell);
            const link = if (offset) |at| at >= start and at < start + "ctrl+r retries".len else false;
            const before = clicks.count;
            const at: Cell = .{ .row = @intCast(pad + row), .col = @intCast(col) };
            try retryMouse(&view, &ctx, at, .motion);
            try std.testing.expectEqual(link, view.hover.pointing);
            try retryMouse(&view, &ctx, at, .press);
            try std.testing.expectEqual(before, clicks.count);
            try retryMouse(&view, &ctx, at, .release);
            try std.testing.expectEqual(before + @intFromBool(link), clicks.count);
            try std.testing.expect(view.selection == null and view.retry_press == null);
        }
        try std.testing.expect(anchor.following());
        try std.testing.expectEqualStrings(older ++ words, window.document.text());
        _ = arena.reset(.retain_capacity);
    }
}

test "FeedView retry click cancels drag departure and lost eligibility or ending identity" {
    const gpa = std.testing.allocator;
    const window = try testWindow();
    defer gpa.destroy(window);
    try window.append(&.{.{ .key = .{ .position = 20 }, .ended_turn = 8, .text = .{ .bytes = "× The model's reply didn't come through\n" } }});
    var anchor: Feed = .{};
    var clicks: RetryClicks = .{};
    const latest: resident.RetryOffer = .{ .turn = 8, .offer = 91 };
    var view: Self = .{ .window = window, .anchor = &anchor, .handler = clicks.handler() };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = gpa, .cmds = .empty };
    defer ctx.cmds.deinit(gpa);
    const at: Cell = .{ .row = 3, .col = 42 };
    const Cases = enum { drag_same, drag_away_back, release_elsewhere, leave, scroll, held, unkeyed, other_ending, hidden_press, disabled, no_press };
    for (std.enums.values(Cases)) |case| {
        var props: Self.Props = .{ .caps = .{ .width = .unicode }, .retry = if (case != .disabled) latest else null };
        try presentFrame(&view, arena.allocator(), props);
        if (case == .hidden_press) {
            props.retry = null;
            try presentFrame(&view, arena.allocator(), props);
        }
        if (case != .no_press) try retryMouse(&view, &ctx, at, .press);
        switch (case) {
            .scroll => try std.testing.expect(!view.capturePointerLifecycle(&ctx, .{ .row = 0, .col = 0, .button = .wheel_up, .type = .press, .mods = .{} })),
            .drag_same => try retryMouse(&view, &ctx, at, .drag),
            .drag_away_back => {
                try retryMouse(&view, &ctx, .{ .row = 3, .col = 0 }, .drag);
                try retryMouse(&view, &ctx, at, .drag);
            },
            .leave => try view.widget().handleEvent(&ctx, .mouse_leave),
            .held => {
                props.retry = null;
                try presentFrame(&view, arena.allocator(), props);
            },
            .unkeyed => {
                props.retry.?.offer += 1;
                try presentFrame(&view, arena.allocator(), props);
            },
            .other_ending => {
                props.retry.?.turn += 1;
                try presentFrame(&view, arena.allocator(), props);
            },
            .release_elsewhere, .hidden_press, .disabled, .no_press => {},
        }
        if (case == .hidden_press) {
            props.retry = latest;
            try presentFrame(&view, arena.allocator(), props);
        }
        try retryMouse(&view, &ctx, if (case == .release_elsewhere) .{ .row = 3, .col = 0 } else at, .release);
        try std.testing.expectEqual(@as(usize, 0), clicks.count);
        try std.testing.expect(view.retry_press == null and view.selection == null);
    }
}

test "FeedView retry click accepts left and legacy no-button release only" {
    const gpa = std.testing.allocator;
    const window = try testWindow();
    defer gpa.destroy(window);
    try window.append(&.{.{ .key = .{ .position = 20 }, .ended_turn = 8, .text = .{ .bytes = "× The model's reply didn't come through\n" } }});
    var anchor: Feed = .{};
    var clicks: RetryClicks = .{};
    var view: Self = .{ .window = window, .anchor = &anchor, .handler = clicks.handler() };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = gpa, .cmds = .empty };
    defer ctx.cmds.deinit(gpa);
    try presentFrame(&view, arena.allocator(), .{ .caps = .{ .width = .unicode }, .retry = .{ .turn = 8, .offer = 91 } });
    for (std.enums.values(vaxis.Mouse.Button)) |button| {
        clicks.count = 0;
        try retryMouse(&view, &ctx, .{ .row = 3, .col = 42 }, .press);
        try view.widget().handleEvent(&ctx, .{ .mouse = .{ .row = 3, .col = 42, .button = button, .mods = .{}, .type = .release } });
        try std.testing.expectEqual(@as(usize, @intFromBool(button == .left or button == .none)), clicks.count);
        try std.testing.expect(view.retry_press == null);
    }
}

test "FeedView terminal aggregate blocks clicks without opening earlier Messages" {
    const window = try testWindow();
    defer std.testing.allocator.destroy(window);
    var prepared: viewport.Sized(1024, true) = .{};
    try prepared.append(View.Mark.summary ++ "┄ 9 more lines" ++ View.Mark.reset ++ "\n" ++ View.Mark.summary ++ "┄ 4 more summaries" ++ View.Mark.reset ++ "\n");
    try prepared.prepare();
    const aggregate = prepared.collapsed(0, prepared.length).last.?;
    const target: View.Collapsed = .{ .position = 44, .ordinal = 3, .content = .{ .text = .{ .length = 10, .digest = @splat(2) } } };
    try window.append(&.{.{ .key = .{ .position = 50 }, .text = resident.Text.fromDocument(&prepared), .messages = &.{.{ .offset = 0, .target = target }} }});
    var anchor: Feed = .{};
    var view: Self = .{ .window = window, .anchor = &anchor };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    _ = try testFrame(&view, arena.allocator(), 30, 2);
    try std.testing.expect(view.messageAt(.{ .key = .{ .position = 50 }, .offset = aggregate }) == null);
    try std.testing.expectEqualDeep(target, view.messageAt(.{ .key = .{ .position = 50 }, .offset = 0 }).?);
    _ = try testFrame(&view, arena.allocator(), 30, 1);
    window.trim(1, 0);
    try window.append(&.{.{ .key = .{ .position = 50 }, .text = resident.Text.fromDocument(&prepared), .messages = &.{.{ .offset = 0, .target = target }} }});
    _ = try testFrame(&view, arena.allocator(), 30, 2);
    try std.testing.expect(view.messageAt(.{ .key = .{ .position = 50 }, .offset = aggregate }) == null);
}

test "FeedView tool rows and retry chips hover only their painted targets without selecting" {
    const Actions = struct {
        tools: usize = 0,
        retries: usize = 0,
        fn tool(raw: *anyopaque, _: *vxfw.EventContext, _: Action) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.tools += 1;
        }
        fn retry(raw: *anyopaque, _: *vxfw.EventContext, offer: u64) !void {
            try std.testing.expectEqual(@as(u64, 91), offer);
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.retries += 1;
        }
    };
    const window = try testWindow();
    defer std.testing.allocator.destroy(window);
    var heading: viewport.Sized(256, true) = .{};
    try heading.append(@import("tool_fold.zig").heading_marker ++ "$ Bash done\n");
    try heading.prepare();
    try window.append(&.{
        .{ .key = .{ .position = 10 }, .text = resident.Text.fromDocument(&heading), .tight = true },
        .{ .key = .{ .position = 20 }, .ended_turn = 8, .text = .{ .bytes = "× The model's reply didn't come through\n" }, .tight = true },
    });
    var anchor: Feed = .{};
    var actions: Actions = .{};
    var view: Self = .{
        .window = window,
        .anchor = &anchor,
        .handler = .{ .userdata = &actions, .on_action = Actions.tool, .on_retry = Actions.retry, .on_notice = RetryClicks.notice, .on_scroll = RetryClicks.scroll },
    };
    const props: Self.Props = .{ .caps = .{ .width = .unicode }, .retry = .{ .turn = 8, .offer = 91 } };
    view.present(props);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    for ([_]u16{ 16, 80 }) |width| {
        const initial = try testFrame(&view, arena.allocator(), width, 8);
        const tool = view.drawn.actions[0].rect;
        const retry = for (view.drawn.retry_regions) |region| {
            if (!region.padding) break region.rect;
        } else return error.MissingRetry;
        const before_tools = actions.tools;
        const before_retries = actions.retries;
        for ([_]struct { rect: Hover.Rect, tool: bool }{ .{ .rect = tool, .tool = true }, .{ .rect = retry, .tool = false } }) |case| {
            try view.widget().handleEvent(&ctx, .mouse_enter);
            const motion: vaxis.Mouse = .{ .row = @intCast(case.rect.row), .col = @intCast(case.rect.col), .button = .none, .mods = .{}, .type = .motion };
            try view.widget().handleEvent(&ctx, .{ .mouse = motion });
            const hovered = try testFrame(&view, arena.allocator(), width, 8);
            const cell = hovered.readCell(@intCast(case.rect.col), @intCast(case.rect.row));
            const original = initial.readCell(@intCast(case.rect.col), @intCast(case.rect.row));
            if (case.tool) {
                try std.testing.expectEqual(vaxis.Color{ .rgb = .{ 0x2a, 0x31, 0x4a } }, cell.style.bg);
                try std.testing.expectEqual(original.style.fg, cell.style.fg);
            } else try std.testing.expectEqual(.single, cell.style.ul_style);
            try std.testing.expect(view.selection == null);
            try std.testing.expectEqual(before_tools, actions.tools);
            try std.testing.expectEqual(before_retries, actions.retries);
            try std.testing.expectEqual(vaxis.Mouse.Shape.pointer, ctx.cmds.items[ctx.cmds.items.len - 1].set_mouse_shape);
            try view.widget().handleEvent(&ctx, .mouse_leave);
            const left = try testFrame(&view, arena.allocator(), width, 8);
            try std.testing.expectEqual(original.style, left.readCell(@intCast(case.rect.col), @intCast(case.rect.row)).style);
        }
        try retryMouse(&view, &ctx, .{ .row = tool.row, .col = tool.col }, .press);
        try retryMouse(&view, &ctx, .{ .row = tool.row, .col = tool.col }, .release);
        try std.testing.expectEqual(before_tools + 1, actions.tools);
        try retryMouse(&view, &ctx, .{ .row = retry.row, .col = retry.col }, .press);
        try retryMouse(&view, &ctx, .{ .row = retry.row, .col = retry.col }, .release);
        try std.testing.expectEqual(before_retries + 1, actions.retries);
        var hidden = props;
        hidden.retry = null;
        view.present(hidden);
        _ = try testFrame(&view, arena.allocator(), width, 8);
        try std.testing.expectEqual(@as(?u64, null), view.drawnRetryOffer());
        view.present(props);
    }
}

test "FeedView open tool heading keeps its selection background under the pointer" {
    const Actions = struct {
        fn tool(_: *anyopaque, _: *vxfw.EventContext, _: Action) !void {}
    };
    const window = try testWindow();
    defer std.testing.allocator.destroy(window);
    const fold = @import("tool_fold.zig");
    var tools: viewport.Sized(256, true) = .{};
    try tools.append(fold.heading_marker ++ "$ Bash open\n" ++ fold.output_marker ++ "out\n" ++ fold.heading_marker ++ "$ Bash shut\n");
    try tools.prepare();
    try window.append(&.{.{ .key = .{ .position = 10 }, .text = resident.Text.fromDocument(&tools), .tight = true }});
    var anchor: Feed = .{};
    var unused: u8 = 0;
    var view: Self = .{
        .window = window,
        .anchor = &anchor,
        .handler = .{ .userdata = &unused, .on_action = Actions.tool, .on_notice = RetryClicks.notice, .on_scroll = RetryClicks.scroll },
    };
    view.present(.{ .caps = .{ .width = .unicode } });
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    const selection: vaxis.Color = .{ .rgb = .{ 0x30, 0x37, 0x4f } };
    const hover: vaxis.Color = .{ .rgb = .{ 0x2a, 0x31, 0x4a } };
    const initial = try testFrame(&view, arena.allocator(), 40, 3);
    try std.testing.expectEqual(selection, initial.readCell(0, 0).style.bg);
    try view.widget().handleEvent(&ctx, .mouse_enter);
    for ([_]struct { row: u16, bg: vaxis.Color }{ .{ .row = 0, .bg = selection }, .{ .row = 2, .bg = hover } }) |case| {
        try view.widget().handleEvent(&ctx, .{ .mouse = .{ .row = @intCast(case.row), .col = 1, .button = .none, .mods = .{}, .type = .motion } });
        const hovered = try testFrame(&view, arena.allocator(), 40, 3);
        for (0..40) |col| try std.testing.expectEqual(case.bg, hovered.readCell(@intCast(col), case.row).style.bg);
        try std.testing.expectEqual(selection, hovered.readCell(0, 0).style.bg);
    }
}

test "FeedView peer heading retains its open band on hover with and without a group" {
    const Actions = struct {
        fn tool(_: *anyopaque, _: *vxfw.EventContext, _: Action) !void {}
    };
    const T = @import("TerminalText.zig");
    const heading = @import("tool_fold.zig").heading_marker ++ View.Mark.summary ++ View.peer_prefix ++ T.link_open ++ T.session_link ++ "9f8e7d" ++ T.link_end ++ "Rui" ++ T.link_close ++ View.Mark.reset ++ "\n";
    const key: resident.Key = .{ .position = 1 };
    const selection: vaxis.Color = .{ .rgb = .{ 0x30, 0x37, 0x4f } };
    const hover: vaxis.Color = .{ .rgb = .{ 0x2a, 0x31, 0x4a } };
    var closed: viewport.Sized(256, true) = .{};
    try closed.append(heading);
    try closed.prepare();
    var expanded: viewport.Sized(256, true) = .{};
    try expanded.append(heading ++ T.body_on ++ "\x1b[1mHello\x1b[0m world\n" ++ T.body_off);
    try expanded.prepare();
    for ([_]bool{ false, true }) |grouped| {
        const window = try testWindow();
        defer std.testing.allocator.destroy(window);
        defer window.deinit();
        try window.append(&.{.{ .key = key, .text = resident.Text.fromDocument(&closed), .tight = true, .joins_group = true }});
        if (grouped) {
            try window.append(&.{.{ .key = .{ .position = 2 }, .text = .{ .bytes = "Other\n" }, .tight = true, .joins_group = true }});
            try window.toggleGroup(key);
        }
        var anchor: Feed = .{};
        var unused: u8 = 0;
        var view: Self = .{
            .window = window,
            .anchor = &anchor,
            .handler = .{ .userdata = &unused, .on_action = Actions.tool, .on_notice = RetryClicks.notice, .on_scroll = RetryClicks.scroll },
        };
        view.present(.{ .caps = .{ .width = .unicode } });
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        for ([_]bool{ true, false }) |open| {
            _ = try window.showTool(key, open, .{}, if (open) resident.Text.fromDocument(&expanded) else resident.Text.fromDocument(&closed), .{}, &.{}, 1);
            const height: u16 = (if (grouped) @as(u16, 3) else 1) + @as(u16, @intFromBool(open));
            const row: u16 = @intFromBool(grouped);
            const initial = try testFrame(&view, ctx.alloc, 48, height);
            if (grouped) try std.testing.expectEqualStrings(if (open) "▾" else "›", testCell(initial, row, 2));
            if (open) try std.testing.expectEqualStrings("H", testCell(initial, row + 1, if (grouped) 4 else 0));
            try view.widget().handleEvent(&ctx, .mouse_enter);
            try view.widget().handleEvent(&ctx, .{ .mouse = .{ .row = @intCast(row), .col = 6, .button = .none, .mods = .{}, .type = .motion } });
            const hovered = try testFrame(&view, ctx.alloc, 48, height);
            for (0..48) |col| {
                if (open) try std.testing.expectEqual(selection, initial.readCell(@intCast(col), row).style.bg);
                try std.testing.expectEqual(if (open) selection else hover, hovered.readCell(@intCast(col), row).style.bg);
            }
            try view.widget().handleEvent(&ctx, .mouse_leave);
        }
    }
}

test "FeedView open grouped step row keeps its selection background under the pointer, as an open heading does" {
    const Actions = struct {
        fn tool(_: *anyopaque, _: *vxfw.EventContext, _: Action) !void {}
    };
    const fold = @import("tool_fold.zig");
    var read: viewport.Sized(256, true) = .{};
    try read.append(fold.heading_marker ++ "Read the project configuration file\n");
    try read.prepare();
    var edit: viewport.Sized(256, true) = .{};
    try edit.append(fold.heading_marker ++ "Edit b.zig\n" ++ fold.output_marker ++ "    edited\n");
    try edit.prepare();
    const selection: vaxis.Color = .{ .rgb = .{ 0x30, 0x37, 0x4f } };
    const hover: vaxis.Color = .{ .rgb = .{ 0x2a, 0x31, 0x4a } };
    const header = 1;
    const closed_step = 2;
    const open_step = 3;
    for ([_]bool{ false, true }) |colour| {
        const window = try testWindow();
        defer std.testing.allocator.destroy(window);
        defer window.deinit();
        try window.append(&.{
            .{ .key = .{ .position = 10 }, .text = .{ .bytes = "user\n" }, .tight = true, .at = 100 },
            .{ .key = .{ .position = 20 }, .text = resident.Text.fromDocument(&read), .tight = true, .at = 110, .joins_group = true },
            .{ .key = .{ .position = 30 }, .text = resident.Text.fromDocument(&edit), .tight = true, .at = 125, .joins_group = true },
            .{ .key = .{ .position = 50 }, .text = .{ .bytes = "assistant\n" }, .tight = true, .at = 170 },
        });
        try window.toggleGroup(.{ .position = 20 });
        try window.tools.set(.{ .position = 30 }, .{ .open = true });
        var anchor: Feed = .{};
        var unused: u8 = 0;
        var view: Self = .{
            .window = window,
            .anchor = &anchor,
            .handler = .{ .userdata = &unused, .on_action = Actions.tool, .on_notice = RetryClicks.notice, .on_scroll = RetryClicks.scroll },
        };
        view.present(.{ .caps = .{ .width = .unicode, .depth = if (colour) .direct else .none }, .colour = colour });
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        const initial = try testFrame(&view, arena.allocator(), 48, 6);
        try std.testing.expectEqualStrings("▾", testCell(initial, open_step, 2));
        for (0..48) |col| try std.testing.expectEqual(if (colour) selection else vaxis.Color.default, initial.readCell(@intCast(col), open_step).style.bg);
        view.props.keys = true;
        for ([_]bool{ true, false }) |group| {
            view.select(.{ .key = .{ .position = 20 }, .group = group });
            const focused = try testFrame(&view, arena.allocator(), 48, 6);
            for ([_]u16{ header, closed_step }) |row| {
                const changed = !std.meta.eql(initial.readCell(6, row).style, focused.readCell(6, row).style);
                try std.testing.expectEqual(group == (row == header), changed);
            }
        }
        view.props.keys = false;
        try view.widget().handleEvent(&ctx, .mouse_enter);
        for ([_]u16{ header, closed_step, open_step }) |row| {
            try view.widget().handleEvent(&ctx, .{ .mouse = .{ .row = @intCast(row), .col = 6, .button = .none, .mods = .{}, .type = .motion } });
            const hovered = try testFrame(&view, arena.allocator(), 48, 6);
            for (0..48) |col| {
                const before = initial.readCell(@intCast(col), row).style;
                const after = hovered.readCell(@intCast(col), row).style;
                if (!colour) {
                    try std.testing.expect(!std.meta.eql(before, after));
                } else try std.testing.expectEqual(if (row == open_step) selection else hover, after.bg);
            }
        }
    }
}

const StepClip = enum { whole, bottom, top };

const StepScreen = struct { header: ?usize, step_start: usize, step_end: usize, output: ?usize };

fn stepScreen(clip: StepClip, open: bool) StepScreen {
    return switch (clip) {
        .whole => .{ .header = 1, .step_start = 2, .step_end = 5, .output = if (open) 5 else null },
        .bottom => .{ .header = 1, .step_start = 2, .step_end = 4, .output = null },
        .top => .{ .header = null, .step_start = 0, .step_end = 1, .output = if (open) 1 else null },
    };
}

fn drawStepClip(self: *Self, arena: std.mem.Allocator, width: u16, clip: StepClip, open: bool) !vxfw.Surface {
    const height: u16 = switch (clip) {
        .whole => 7 + @as(u16, @intFromBool(open)),
        .bottom => 4,
        .top => 3 + @as(u16, @intFromBool(open)),
    };
    if (clip == .bottom) {
        _ = try testFrame(self, arena, width, height);
        self.scroll(-100);
    }
    return testFrame(self, arena, width, height);
}

test "FeedView a wrapped tool step is one object under the pointer: its visible rows light together, and its header and neighbours never light with it" {
    const Actions = struct {
        fn tool(_: *anyopaque, _: *vxfw.EventContext, _: Action) !void {}
    };
    const fold = @import("tool_fold.zig");
    const TerminalText = @import("TerminalText.zig");
    const hover: vaxis.Color = .{ .rgb = .{ 0x2a, 0x31, 0x4a } };
    const selection: vaxis.Color = .{ .rgb = .{ 0x30, 0x37, 0x4f } };
    const width = 23;
    const heading_chars = [_][]const u8{ "P", "b", "h" };
    inline for ([_]bool{ false, true }) |leader| {
        const heading = (if (leader) TerminalText.leader_on ++ "✓" ++ TerminalText.leader_off ++ " " else "") ++ "Place Finicky beyond the whole hidden group";
        const closed_doc = fold.heading_marker ++ heading ++ "\n";
        const open_doc = closed_doc ++ fold.output_marker ++ "    edited\n";
        const text_col: u16 = if (leader) 6 else 4;
        for ([_]bool{ true, false }) |unicode| for ([_]bool{ false, true }) |open| for ([_]StepClip{ .whole, .bottom, .top }) |clip| for ([_]bool{ false, true }) |colour| {
            const place_doc = if (open) open_doc else closed_doc;
            const window = try testWindow();
            defer std.testing.allocator.destroy(window);
            defer window.deinit();
            var place: viewport.Sized(256, true) = .{};
            try place.append(place_doc);
            try place.prepare();
            var edit: viewport.Sized(256, true) = .{};
            try edit.append(fold.heading_marker ++ "Edit b.zig\n");
            try edit.prepare();
            try window.append(&.{
                .{ .key = .{ .position = 10 }, .text = .{ .bytes = "user\n" }, .tight = true, .at = 100 },
                .{ .key = .{ .position = 20 }, .text = resident.Text.fromDocument(&place), .tight = true, .at = 110, .joins_group = true },
                .{ .key = .{ .position = 30 }, .text = resident.Text.fromDocument(&edit), .tight = true, .at = 125, .joins_group = true },
                .{ .key = .{ .position = 50 }, .text = .{ .bytes = "assistant\n" }, .tight = true, .at = 170 },
            });
            try window.toggleGroup(.{ .position = 20 });
            if (open) try window.tools.set(.{ .position = 20 }, .{ .open = true });
            var anchor: Feed = .{};
            var unused: u8 = 0;
            var view: Self = .{
                .window = window,
                .anchor = &anchor,
                .handler = .{ .userdata = &unused, .on_action = Actions.tool, .on_notice = RetryClicks.notice, .on_scroll = RetryClicks.scroll },
            };
            view.present(.{ .caps = .{ .width = .unicode, .depth = if (colour) .direct else .none, .unicode = unicode }, .colour = colour });
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
            const screen = stepScreen(clip, open);

            const initial = try drawStepClip(&view, arena.allocator(), width, clip, open);
            if (clip != .top) try std.testing.expectEqualStrings(if (open) (if (unicode) "▾" else "v") else (if (unicode) "›" else ">"), testCell(initial, screen.step_start, 2));
            for (screen.step_start..screen.step_end) |row| {
                const heading_row = if (clip == .top) row + 2 else row - 2;
                if (heading_row < heading_chars.len) try std.testing.expectEqualStrings(heading_chars[heading_row], testCell(initial, row, text_col));
            }
            if (colour and open and clip != .top) try std.testing.expectEqual(selection, initial.readCell(0, @intCast(screen.step_start)).style.bg);

            try view.widget().handleEvent(&ctx, .mouse_enter);
            for (screen.step_start..screen.step_end) |pointed| {
                try view.widget().handleEvent(&ctx, .{ .mouse = .{ .row = @intCast(pointed), .col = 8, .button = .none, .mods = .{}, .type = .motion } });
                const hovered = try drawStepClip(&view, arena.allocator(), width, clip, open);
                for (0..hovered.size.height) |row| for (0..width) |col| {
                    const before = initial.readCell(@intCast(col), @intCast(row)).style;
                    const after = hovered.readCell(@intCast(col), @intCast(row)).style;
                    if (row >= screen.step_start and row < screen.step_end) {
                        if (!colour) try std.testing.expect(!std.meta.eql(before, after)) else if (open) try std.testing.expectEqual(before.bg, after.bg) else try std.testing.expectEqual(hover, after.bg);
                    } else if (screen.output == null or row != screen.output.?) try std.testing.expect(std.meta.eql(before, after));
                };
            }
            if (screen.header) |header| {
                try view.widget().handleEvent(&ctx, .{ .mouse = .{ .row = @intCast(header), .col = 8, .button = .none, .mods = .{}, .type = .motion } });
                const on_header = try drawStepClip(&view, arena.allocator(), width, clip, open);
                for (0..on_header.size.height) |row| for (0..width) |col| {
                    const before = initial.readCell(@intCast(col), @intCast(row)).style;
                    const after = on_header.readCell(@intCast(col), @intCast(row)).style;
                    if (row == header) {
                        if (!colour) try std.testing.expect(!std.meta.eql(before, after)) else try std.testing.expectEqual(hover, after.bg);
                    } else try std.testing.expect(std.meta.eql(before, after));
                };
            }
        };
    }
}

test "FeedView a click anywhere on a tool's heading row opens it; a click on any other row selects it" {
    const Actions = struct {
        opened: usize = 0,
        selected: usize = 0,
        fn open(raw: *anyopaque, _: *vxfw.EventContext, _: Action) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.opened += 1;
        }
        fn focus(raw: *anyopaque, _: *vxfw.EventContext) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.selected += 1;
        }
    };
    const window = try testWindow();
    defer std.testing.allocator.destroy(window);
    defer window.deinit();
    var heading: viewport.Sized(256, true) = .{};
    try heading.append(@import("tool_fold.zig").heading_marker ++ "✓ List files\n");
    try heading.prepare();
    try window.append(&.{
        .{ .key = .{ .position = 10 }, .text = .{ .bytes = "plain answer\n" }, .tight = true },
        .{ .key = .{ .position = 20 }, .text = resident.Text.fromDocument(&heading), .tight = true },
        .{ .key = .{ .position = 30 }, .text = .{ .bytes = "* starred answer\n" }, .tight = true },
    });
    var anchor: Feed = .{};
    var actions: Actions = .{};
    var view: Self = .{
        .window = window,
        .anchor = &anchor,
        .handler = .{ .userdata = &actions, .on_action = Actions.open, .on_focus = Actions.focus, .on_notice = RetryClicks.notice, .on_scroll = RetryClicks.scroll },
    };
    view.present(.{ .caps = .{ .width = .unicode } });
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    const surface = try testFrame(&view, arena.allocator(), 40, 3);
    var tool_row: ?u16 = null;
    for (0..3) |row| if (std.mem.eql(u8, surface.readCell(0, @intCast(row)).char.grapheme, "✓")) {
        tool_row = @intCast(row);
    };
    const cases = [_]struct { row: u16, col: u16, opens: bool }{
        .{ .row = tool_row.?, .col = 0, .opens = true },
        .{ .row = tool_row.?, .col = 5, .opens = true },
        .{ .row = if (tool_row.? == 0) 1 else 0, .col = 0, .opens = false },
        .{ .row = 2, .col = 0, .opens = false },
    };
    for (cases) |case| {
        errdefer std.debug.print("row {d} col {d}\n", .{ case.row, case.col });
        const before: Actions = actions;
        try retryMouse(&view, &ctx, .{ .row = case.row, .col = case.col }, .press);
        try retryMouse(&view, &ctx, .{ .row = case.row, .col = case.col }, .release);
        try std.testing.expectEqual(before.opened + @intFromBool(case.opens), actions.opened);
        try std.testing.expectEqual(before.selected + @intFromBool(!case.opens), actions.selected);
        _ = try testFrame(&view, arena.allocator(), 40, 3);
    }
    anchor.apply(.{ .pin = .{ .key = .{ .position = 30 } } });
    _ = try testFrame(&view, arena.allocator(), 40, 3);
    try retryMouse(&view, &ctx, .{ .row = tool_row.?, .col = 1 }, .press);
    try retryMouse(&view, &ctx, .{ .row = tool_row.?, .col = 1 }, .release);
    const key: resident.Key = .{ .position = 20 };
    var opened: viewport.Sized(256, true) = .{};
    try opened.append(@import("tool_fold.zig").heading_marker ++ "✓ List files\n1\n2\n3\n4\n");
    try opened.prepare();
    _ = try window.showTool(key, true, .{}, resident.Text.fromDocument(&opened), .{}, &.{}, 1);
    const expanded = try testFrame(&view, arena.allocator(), 40, 3);
    try std.testing.expectEqualStrings("✓", testCell(expanded, 0, 0));
    _ = try window.showTool(key, false, .{}, resident.Text.fromDocument(&heading), .{}, &.{}, 1);
    anchor.follow();
    _ = try testFrame(&view, arena.allocator(), 40, 3);
    const before = actions;
    try retryMouse(&view, &ctx, .{ .row = 2, .col = 1 }, .press);
    try window.append(&.{.{ .key = .{ .position = 40 }, .text = resident.Text.fromDocument(&heading), .tight = true }});
    const redrawn = try testFrame(&view, arena.allocator(), 40, 3);
    try std.testing.expectEqualStrings("✓", redrawn.readCell(0, 2).char.grapheme);
    try retryMouse(&view, &ctx, .{ .row = 2, .col = 1 }, .release);
    try std.testing.expectEqualDeep(before, actions);
}

test "FeedView steps fold: a click anywhere on a group's or step's heading row folds it, a click on another row selects it" {
    const Actions = struct {
        hits: usize = 0,
        last: ?resident.FoldHit = null,
        fn fold(raw: *anyopaque, _: *vxfw.EventContext, action: Action) !void {
            const hit = action.fold;
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.hits += 1;
            self.last = hit;
        }
    };
    const window = try testWindow();
    defer std.testing.allocator.destroy(window);
    defer window.deinit();
    const fold = @import("tool_fold.zig");
    var read: viewport.Sized(256, true) = .{};
    try read.append(fold.heading_marker ++ "Read the project configuration file\n");
    try read.prepare();
    var build: viewport.Sized(256, true) = .{};
    try build.append(fold.heading_marker ++ "Run zig build\n");
    try build.prepare();
    var edit: viewport.Sized(256, true) = .{};
    try edit.append(fold.heading_marker ++ "Edit b.zig\n");
    try edit.prepare();
    try window.append(&.{
        .{ .key = .{ .position = 10 }, .text = .{ .bytes = "user\n" }, .tight = true, .at = 100 },
        .{ .key = .{ .position = 20 }, .text = resident.Text.fromDocument(&read), .tight = true, .at = 110, .joins_group = true },
        .{ .key = .{ .position = 30 }, .text = resident.Text.fromDocument(&build), .tight = true, .at = 115, .joins_group = true },
        .{ .key = .{ .position = 40 }, .text = resident.Text.fromDocument(&edit), .tight = true, .at = 160, .joins_group = true },
        .{ .key = .{ .position = 50 }, .text = .{ .bytes = "assistant\n" }, .tight = true, .at = 170 },
    });
    var anchor: Feed = .{};
    var actions: Actions = .{};
    var view: Self = .{
        .window = window,
        .anchor = &anchor,
        .handler = .{ .userdata = &actions, .on_action = Actions.fold, .on_notice = RetryClicks.notice, .on_scroll = RetryClicks.scroll },
    };
    view.present(.{ .caps = .{ .width = .unicode } });
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };

    _ = try testFrame(&view, arena.allocator(), 40, 3);

    try retryMouse(&view, &ctx, .{ .row = 0, .col = 1 }, .press);
    try retryMouse(&view, &ctx, .{ .row = 0, .col = 1 }, .release);
    try std.testing.expectEqual(@as(usize, 0), actions.hits);
    try std.testing.expectEqual(resident.Key{ .position = 10 }, view.selectedSpot().?.key);

    try retryMouse(&view, &ctx, .{ .row = 1, .col = 8 }, .press);
    try retryMouse(&view, &ctx, .{ .row = 1, .col = 8 }, .release);
    try std.testing.expectEqual(@as(usize, 1), actions.hits);
    try std.testing.expectEqual(resident.FoldHit{ .group = .{ .position = 20 } }, actions.last.?);

    try window.toggleGroup(.{ .position = 20 });
    _ = try testFrame(&view, arena.allocator(), 40, 6);
    try retryMouse(&view, &ctx, .{ .row = 2, .col = 3 }, .press);
    try retryMouse(&view, &ctx, .{ .row = 2, .col = 3 }, .release);
    try std.testing.expectEqual(@as(usize, 2), actions.hits);
    try std.testing.expectEqual(resident.FoldHit{ .step = .{ .position = 20 } }, actions.last.?);
    try retryMouse(&view, &ctx, .{ .row = 3, .col = 12 }, .press);
    try retryMouse(&view, &ctx, .{ .row = 3, .col = 12 }, .release);
    try std.testing.expectEqual(@as(usize, 3), actions.hits);
    try std.testing.expectEqual(resident.FoldHit{ .step = .{ .position = 30 } }, actions.last.?);

    try retryMouse(&view, &ctx, .{ .row = 5, .col = 1 }, .press);
    try retryMouse(&view, &ctx, .{ .row = 5, .col = 1 }, .release);
    try std.testing.expectEqual(@as(usize, 3), actions.hits);
    try std.testing.expectEqual(resident.Key{ .position = 50 }, view.selectedSpot().?.key);

    try retryMouse(&view, &ctx, .{ .row = 1, .col = 8 }, .press);
    try window.toggleGroup(.{ .position = 20 });
    try retryMouse(&view, &ctx, .{ .row = 1, .col = 8 }, .release);
    try std.testing.expectEqual(@as(usize, 3), actions.hits);
    _ = try testFrame(&view, arena.allocator(), 40, 3);
    try std.testing.expect(!window.groupOpen(.{ .position = 20 }));
}

test "FeedView an open step folds from anywhere on its heading row through the heading band, each part's more-lines row opens that part, labels and body lines select" {
    const Actions = struct {
        folds: usize = 0,
        opened: ?View.Collapsed = null,
        selected: usize = 0,
        fn act(raw: *anyopaque, _: *vxfw.EventContext, action: Action) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            switch (action) {
                .fold => |hit| {
                    try std.testing.expectEqual(resident.FoldHit{ .step = .{ .position = 30 } }, hit);
                    self.folds += 1;
                },
                .collapsed => |target| self.opened = target,
                .tool => return error.UnexpectedTool,
            }
        }
        fn focus(raw: *anyopaque, _: *vxfw.EventContext) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.selected += 1;
        }
    };
    const fold = @import("tool_fold.zig");
    const S = View.Mark.summary;
    const R = View.Mark.reset;
    const window = try testWindow();
    defer std.testing.allocator.destroy(window);
    defer window.deinit();
    var read: viewport.Sized(256, true) = .{};
    try read.append(fold.heading_marker ++ "Read b.zig\n");
    try read.prepare();
    var edit: viewport.Sized(512, true) = .{};
    try edit.append(fold.heading_marker ++ "Edit b.zig\n" ++
        fold.input_marker ++ "  " ++ S ++ "Input" ++ R ++ "\n" ++ fold.input_marker ++ "  path: b.zig\n" ++ fold.input_marker ++ "  line: 2\n" ++ fold.input_marker ++ S ++ "┄ 4 more lines" ++ R ++ "\n" ++
        fold.output_marker ++ "  " ++ S ++ "Output" ++ R ++ "\n" ++ fold.output_marker ++ "  edited\n" ++ fold.output_marker ++ "  saved\n" ++ fold.output_marker ++ S ++ "┄ 3 more lines" ++ R ++ "\n");
    try edit.prepare();
    const part = struct {
        fn of(side: fold.Side) View.Collapsed {
            return .{ .position = 30, .ordinal = 0, .content = .{ .text = .{ .length = 1, .digest = @splat(0) } }, .part = side };
        }
    };
    const written = [_]View.Collapsed{ part.of(.input), part.of(.output) };
    var targets: [16]resident.MessageTarget = undefined;
    const marks = resident.markTargets(&edit, &written, &targets);
    try std.testing.expectEqual(written.len, marks.len);
    try window.append(&.{
        .{ .key = .{ .position = 10 }, .text = .{ .bytes = "user\n" }, .tight = true, .at = 100 },
        .{ .key = .{ .position = 20 }, .text = resident.Text.fromDocument(&read), .tight = true, .at = 110, .joins_group = true },
        .{ .key = .{ .position = 30 }, .text = resident.Text.fromDocument(&edit), .tight = true, .at = 115, .joins_group = true, .messages = marks },
        .{ .key = .{ .position = 50 }, .text = .{ .bytes = "assistant\n" }, .tight = true, .at = 170 },
    });
    try window.toggleGroup(.{ .position = 20 });
    try window.tools.set(.{ .position = 30 }, .{ .open = true });
    var anchor: Feed = .{};
    var actions: Actions = .{};
    var view: Self = .{
        .window = window,
        .anchor = &anchor,
        .handler = .{ .userdata = &actions, .on_action = Actions.act, .on_focus = Actions.focus, .on_notice = RetryClicks.notice, .on_scroll = RetryClicks.scroll },
    };
    view.present(.{ .caps = .{ .width = .unicode } });
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    const height = 14;
    const surface = try testFrame(&view, arena.allocator(), 40, height);
    const Find = struct {
        fn row(frame: vxfw.Surface, words: []const u8) ?u16 {
            var line: [160]u8 = undefined;
            for (0..frame.size.height) |at| {
                var length: usize = 0;
                for (0..frame.size.width) |x| {
                    const grapheme = frame.readCell(@intCast(x), @intCast(at)).char.grapheme;
                    if (length + grapheme.len > line.len) break;
                    @memcpy(line[length..][0..grapheme.len], grapheme);
                    length += grapheme.len;
                }
                if (std.mem.indexOf(u8, line[0..length], words) != null) return @intCast(at);
            }
            return null;
        }
        fn col(frame: vxfw.Surface, at: u16, glyph: []const u8) u16 {
            for (0..frame.size.width) |c| if (std.mem.eql(u8, frame.readCell(@intCast(c), at).char.grapheme, glyph)) return @intCast(c);
            unreachable;
        }
    };
    const step = Find.row(surface, "Edit b.zig").?;
    try std.testing.expect(!std.meta.eql(surface.readCell(0, step).style.bg, view.look.style.bg));
    const Case = struct { row: u16, col: u16, act: enum { fold, input, output, select } };
    const input_label = Find.row(surface, "Input").?;
    const input_more = Find.row(surface, "4 more lines").?;
    const output_label = Find.row(surface, "Output").?;
    const output_more = Find.row(surface, "3 more lines").?;
    const cases = [_]Case{
        .{ .row = step, .col = Find.col(surface, step, "▾"), .act = .fold },
        .{ .row = step, .col = Find.col(surface, step, "E"), .act = .fold },
        .{ .row = step, .col = 0, .act = .fold },
        .{ .row = input_label, .col = Find.col(surface, input_label, "I"), .act = .select },
        .{ .row = input_more, .col = Find.col(surface, input_more, "┄"), .act = .input },
        .{ .row = input_more, .col = Find.col(surface, input_more, "4"), .act = .input },
        .{ .row = input_more, .col = 0, .act = .select },
        .{ .row = input_more, .col = 39, .act = .select },
        .{ .row = output_label, .col = Find.col(surface, output_label, "O"), .act = .select },
        .{ .row = output_more, .col = Find.col(surface, output_more, "┄"), .act = .output },
        .{ .row = Find.row(surface, "edited").?, .col = 1, .act = .select },
    };
    for (cases) |case| {
        errdefer std.debug.print("row {d} col {d} expected {s}\n", .{ case.row, case.col, @tagName(case.act) });
        const before = actions;
        actions.opened = null;
        try retryMouse(&view, &ctx, .{ .row = case.row, .col = case.col }, .motion);
        try std.testing.expectEqual(case.act != .select, view.hover.pointing);
        try retryMouse(&view, &ctx, .{ .row = case.row, .col = case.col }, .press);
        try retryMouse(&view, &ctx, .{ .row = case.row, .col = case.col }, .release);
        try std.testing.expectEqual(before.folds + @intFromBool(case.act == .fold), actions.folds);
        try std.testing.expectEqual(before.selected + @intFromBool(case.act == .select), actions.selected);
        switch (case.act) {
            .input, .output => try std.testing.expectEqual(if (case.act == .input) fold.Side.input else fold.Side.output, actions.opened.?.part.?),
            .fold, .select => try std.testing.expect(actions.opened == null),
        }
        _ = try testFrame(&view, arena.allocator(), 40, height);
    }

    const key: resident.Key = .{ .position = 30 };
    for ([_]u16{ input_label, output_label }, [_][]const u8{ "Input", "Output" }, written) |row, label, target| {
        view.select(.{ .key = .{ .position = 10 } });
        anchor.apply(.{ .pin = .{ .key = key, .line = row - step + 1 } });
        const pinned = try testFrame(&view, ctx.alloc, 40, 3);
        try std.testing.expectEqual(0, Find.row(pinned, "Edit b.zig").?);
        try std.testing.expectEqual(1, Find.row(pinned, label).?);
        try std.testing.expectEqual(2, Find.row(pinned, "more lines").?);

        actions = .{};
        const plain: Cell = .{ .row = 1, .col = Find.col(pinned, 1, label[0..1]) };
        try retryMouse(&view, &ctx, plain, .motion);
        try retryMouse(&view, &ctx, plain, .press);
        try retryMouse(&view, &ctx, plain, .release);
        try std.testing.expectEqualDeep(Actions{ .selected = 1 }, actions);
        try std.testing.expectEqualDeep(Window.Spot{ .key = key }, view.selectedSpot().?);
        try std.testing.expect(!view.hover.pointing);

        const selected = try testFrame(&view, ctx.alloc, 40, 3);
        const control: Cell = .{ .row = 2, .col = Find.col(selected, 2, "┄") };
        try retryMouse(&view, &ctx, control, .press);
        try retryMouse(&view, &ctx, control, .release);
        try std.testing.expectEqualDeep(Actions{ .selected = 1, .opened = target }, actions);
    }
}

test "FeedView sent more and show less hover and click only their painted labels" {
    const Actions = struct {
        opened: ?View.Collapsed = null,
        fn act(raw: *anyopaque, _: *vxfw.EventContext, action: Action) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.opened = action.collapsed;
        }
        fn focus(_: *anyopaque, _: *vxfw.EventContext) !void {}
    };
    const target: View.Collapsed = .{ .position = 20, .ordinal = 0, .content = .{ .text = .{ .length = 200, .digest = @splat(0) } } };
    inline for (.{ View.Mark.summary ++ "┄ 4 more lines" ++ View.Mark.reset, View.Mark.summary ++ "┄" ++ View.Mark.reset ++ " show less" }, .{ "…", "w" }) |label, narrow_glyph| {
        const window = try testWindow();
        defer std.testing.allocator.destroy(window);
        var sent: viewport.Sized(256, true) = .{};
        try sent.append(PendingText.user_message_on ++ "a sent message body\n" ++ label ++ PendingText.user_message_off ++ "\n");
        try sent.prepare();
        var marks: [1]resident.MessageTarget = undefined;
        try window.append(&.{
            .{ .key = .{ .position = 10 }, .text = .{ .bytes = "one\ntwo\nthree\nfour\nfive\nsix\n" } },
            .{ .key = .{ .position = 20 }, .text = resident.Text.fromDocument(&sent), .messages = resident.markTargets(&sent, &.{target}, &marks) },
        });
        var anchor: Feed = .{};
        var actions: Actions = .{};
        var view: Self = .{ .window = window, .anchor = &anchor, .handler = .{ .userdata = &actions, .on_action = Actions.act, .on_focus = Actions.focus, .on_notice = RetryClicks.notice, .on_scroll = RetryClicks.scroll } };
        view.present(.{ .caps = .{ .width = .unicode } });
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = alloc, .cmds = .empty };
        const surface = try testFrame(&view, alloc, 40, 6);
        var mark: ?Cell = null;
        for (0..surface.size.height) |row| for (0..surface.size.width) |col| {
            if (std.mem.eql(u8, testCell(surface, row, col), "┄")) mark = .{ .row = @intCast(row), .col = @intCast(col) };
        };
        var label_cell = mark orelse return error.MissingSummary;
        label_cell.col += 2;
        const outside = Cell{ .row = label_cell.row, .col = label_cell.col - 3 };
        try retryMouse(&view, &ctx, outside, .motion);
        try std.testing.expect(!view.hover.pointing);
        try retryMouse(&view, &ctx, outside, .press);
        try retryMouse(&view, &ctx, outside, .release);
        try std.testing.expect(actions.opened == null);
        try retryMouse(&view, &ctx, label_cell, .motion);
        try std.testing.expect(view.hover.pointing);
        try retryMouse(&view, &ctx, label_cell, .press);
        const hovered = try testFrame(&view, alloc, 40, 6);
        const row: u16 = @intCast(label_cell.row);
        const col: u16 = @intCast(label_cell.col);
        try std.testing.expect(!std.meta.eql(surface.readCell(col, row).style, hovered.readCell(col, row).style));
        try std.testing.expectEqual(surface.readCell(col - 3, row).style, hovered.readCell(col - 3, row).style);
        try retryMouse(&view, &ctx, label_cell, .release);
        try std.testing.expectEqualDeep(target, actions.opened.?);
        actions.opened = null;
        try retryMouse(&view, &ctx, label_cell, .press);
        view.scroll(-2);
        try retryMouse(&view, &ctx, label_cell, .release);
        try std.testing.expect(actions.opened == null);

        anchor.follow();
        const narrow = try testFrame(&view, alloc, 9, 20);
        var visible_label: ?Cell = null;
        for (0..narrow.size.height) |y| for (0..narrow.size.width) |x| {
            if (std.mem.eql(u8, testCell(narrow, y, x), narrow_glyph)) visible_label = .{ .row = @intCast(y), .col = @intCast(x) };
        };
        const visible = visible_label orelse return error.MissingNarrowSummary;
        try retryMouse(&view, &ctx, visible, .motion);
        try std.testing.expect(view.hover.pointing);
        try retryMouse(&view, &ctx, visible, .press);
        try retryMouse(&view, &ctx, visible, .release);
        try std.testing.expectEqualDeep(target, actions.opened.?);
    }
}

test "FeedView step rows copy, quote and highlight the heading text they show" {
    const gpa = std.testing.allocator;
    const fold = @import("tool_fold.zig");
    const window = try testWindow();
    defer gpa.destroy(window);
    defer window.deinit();
    var read: viewport.Sized(256, true) = .{};
    try read.append(fold.heading_marker ++ "Read the project configuration file\n");
    try read.prepare();
    var build: viewport.Sized(256, true) = .{};
    try build.append(fold.heading_marker ++ "Run zig build\n  build ok\n");
    try build.prepare();
    try window.append(&.{
        .{ .key = .{ .position = 10 }, .text = .{ .bytes = "user\n" }, .tight = true, .at = 100 },
        .{ .key = .{ .position = 20 }, .text = resident.Text.fromDocument(&read), .tight = true, .at = 110, .joins_group = true },
        .{ .key = .{ .position = 30 }, .text = resident.Text.fromDocument(&build), .tight = true, .at = 115, .joins_group = true },
        .{ .key = .{ .position = 50 }, .text = .{ .bytes = "assistant\n" }, .tight = true, .at = 170 },
    });
    try window.toggleGroup(.{ .position = 20 });
    try window.tools.set(.{ .position = 30 }, .{ .open = true });
    const input = try gpa.create(SessionInput);
    defer gpa.destroy(input);
    var anchor: Feed = .{};
    var fixture: QuoteFixture = .{ .input = input };
    var view: Self = .{ .window = window, .anchor = &anchor, .handler = fixture.handler() };
    view.present(.{ .caps = .{ .width = .unicode } });
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const Case = struct { width: u16, from: [2]u16, to: [2]u16, text: []const u8 };
    const cases = [_]Case{
        .{ .width = 48, .from = .{ 2, 4 }, .to = .{ 2, 38 }, .text = "Read the project configuration file" },
        .{ .width = 48, .from = .{ 2, 0 }, .to = .{ 3, 16 }, .text = "Read the project configuration file\nRun zig build" },
        .{ .width = 48, .from = .{ 3, 8 }, .to = .{ 4, 13 }, .text = "zig build\n  build ok" },
        .{ .width = 48, .from = .{ 1, 0 }, .to = .{ 2, 7 }, .text = "Read" },
        .{ .width = 20, .from = .{ 2, 4 }, .to = .{ 4, 7 }, .text = "Read the project configuration file" },
        .{ .width = 20, .from = .{ 3, 4 }, .to = .{ 5, 16 }, .text = "configuration file\nRun zig build" },
    };
    for (cases) |case| for ([_]bool{ false, true }) |quote| {
        var height: u16 = 0;
        for (window.layoutEntriesWith(.{ .width = case.width, .method = .unicode }, view.presentation())) |entry| for (entry.lines) |rows| {
            height += @intCast(rows);
        };
        const initial = try testFrame(&view, alloc, case.width, height);
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = alloc, .cmds = .empty };
        input.init();
        const press: u8 = if (quote) 8 else 0;
        var report: [32]u8 = undefined;
        try quoteReport(&view, &ctx, try std.fmt.bufPrint(&report, "\x1b[<{d};{d};{d}M", .{ press, case.from[1] + 1, case.from[0] + 1 }));
        try quoteReport(&view, &ctx, try std.fmt.bufPrint(&report, "\x1b[<{d};{d};{d}M", .{ press + 32, case.to[1] + 1, case.to[0] + 1 }));
        const selected = try testFrame(&view, alloc, case.width, height);
        for (0..height) |row| for (0..case.width) |col| {
            const before = initial.readCell(@intCast(col), @intCast(row));
            const after = selected.readCell(@intCast(col), @intCast(row));
            const inside = (row > case.from[0] or (row == case.from[0] and col >= case.from[1])) and (row < case.to[0] or (row == case.to[0] and col <= case.to[1]));
            const offset = window.document.cellOffset(before) orelse {
                if (row == 1 or (row == case.from[0] and col < 4)) try std.testing.expectEqual(before.style.reverse, after.style.reverse);
                continue;
            };
            if (window.document.selectable(offset)) try std.testing.expectEqual(inside, after.style.reverse != before.style.reverse);
        };
        try quoteReport(&view, &ctx, try std.fmt.bufPrint(&report, "\x1b[<{d};{d};{d}m", .{ press, case.to[1] + 1, case.to[0] + 1 }));
        if (quote) {
            var expected: std.ArrayList(u8) = .empty;
            var lines = std.mem.splitScalar(u8, case.text, '\n');
            while (lines.next()) |line| try expected.print(alloc, "> {s}\n", .{line});
            try std.testing.expectEqualStrings(expected.items, input.composition().bytes);
            try std.testing.expectEqual(@as(usize, 0), clipboardCommands(&ctx));
        } else {
            try std.testing.expectEqual(@as(usize, 1), clipboardCommands(&ctx));
            for (ctx.cmds.items) |command| if (command == .copy_to_clipboard) {
                try std.testing.expectEqualStrings(case.text, command.copy_to_clipboard);
            };
        }
    };

    anchor.anchor = .{ .at = .{ .key = .{ .position = 30 }, .line = 1 } };
    const open = try testFrame(&view, alloc, 48, 2);
    try std.testing.expectEqualStrings(" ", testCell(open, 0, 0));
    try std.testing.expectEqualStrings("b", testCell(open, 0, 6));
    try window.toggleGroup(.{ .position = 20 });
    const closed = try testFrame(&view, alloc, 48, 2);
    try std.testing.expectEqualStrings("✓", testCell(closed, 0, 0));
    try std.testing.expectEqualStrings("a", testCell(closed, 1, 0));
}

test "SUI-189 FeedView underlines a complete visible Session link" {
    try feedHoverWitness(.peer);
}

test "SUI-190 FeedView hovers actionable Message summaries" {
    try feedHoverWitness(.summary);
}

fn expectSui233Colour(depth: Caps.Depth, actual: vaxis.Color, night_rgb: [3]u8) !void {
    switch (depth) {
        .none => try std.testing.expectEqual(vaxis.Color.default, actual),
        .indexed => try std.testing.expect(std.meta.activeTag(actual) == .index),
        .direct => try std.testing.expectEqualDeep(vaxis.Color{ .rgb = night_rgb }, actual),
    }
}

test "SUI-233 FeedView and DocumentView derive styles from caps at every depth and unicode setting" {
    const DocumentView = @import("DocumentView.zig");
    for ([_]Caps.Depth{ .none, .indexed, .direct }) |depth| for ([_]bool{ true, false }) |unicode| {
        const caps: Caps = .{ .unicode = unicode, .width = .unicode, .depth = depth };
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        const empty = try testWindow();
        defer std.testing.allocator.destroy(empty);
        var empty_anchor: Feed = .{};
        var welcome: Self = .{ .window = empty, .anchor = &empty_anchor };
        welcome.present(.{ .caps = caps, .welcome = true });
        const welcome_frame = try testFrame(&welcome, alloc, 40, 9);
        try std.testing.expectEqualStrings("r", testCell(welcome_frame, 3, 18));
        try std.testing.expectEqualStrings("i", testCell(welcome_frame, 3, 20));
        try std.testing.expectEqualStrings("c", testCell(welcome_frame, 4, 3));
        try std.testing.expectEqualStrings(if (unicode) "·" else "-", testCell(welcome_frame, 4, 10));
        try expectSui233Colour(depth, welcome_frame.readCell(18, 3).style.fg, .{ 0xdd, 0xd5, 0xc3 });
        try expectSui233Colour(depth, welcome_frame.readCell(3, 4).style.fg, .{ 0xa8, 0x9f, 0x8c });

        const message_window = try testWindow();
        defer std.testing.allocator.destroy(message_window);
        var document: viewport.Sized(128, true) = .{};
        try document.append(PendingText.user_message_on ++ "hello\n" ++ PendingText.user_message_off);
        try document.prepare();
        try message_window.append(&.{.{ .key = .{ .position = 1 }, .text = resident.Text.fromDocument(&document) }});
        var message_anchor: Feed = .{};
        var entry: Self = .{ .window = message_window, .anchor = &message_anchor };
        entry.present(.{ .caps = caps });
        const entry_frame = try testFrame(&entry, alloc, 40, 6);
        var hello: ?struct { col: usize, row: usize } = null;
        for (0..entry_frame.size.height) |row| for (0..entry_frame.size.width) |col| {
            if (hello == null and std.mem.eql(u8, testCell(entry_frame, row, col), "h")) hello = .{ .col = col, .row = row };
        };
        const at = hello orelse return error.MessageNotDrawn;
        try expectSui233Colour(depth, entry_frame.readCell(@intCast(at.col), @intCast(at.row)).style.bg, .{ 0x1f, 0x26, 0x3d });

        const text = try std.testing.allocator.create(viewport.Document);
        defer std.testing.allocator.destroy(text);
        text.* = .{};
        try text.append("first\nsecond\nthird\nfourth");
        text.top = .{ .offset = 6 };
        var page: DocumentView = .{};
        page.present(.{ .caps = caps, .document = text });
        const scrolled = try page.widget().draw(.{ .arena = alloc, .cell_arena = alloc, .min = .{}, .max = .{ .width = 8, .height = 2 }, .cell_size = .{} });
        try std.testing.expectEqualStrings("s", testCell(scrolled, 0, 0));
        try expectSui233Colour(depth, scrolled.readCell(0, 0).style.fg, .{ 0xdd, 0xd5, 0xc3 });
        text.top = .{ .offset = 0 };
        const unscrolled = try page.widget().draw(.{ .arena = alloc, .cell_arena = alloc, .min = .{}, .max = .{ .width = 8, .height = 2 }, .cell_size = .{} });
        try std.testing.expectEqualStrings("f", testCell(unscrolled, 0, 0));
        try expectSui233Colour(depth, unscrolled.readCell(0, 0).style.fg, .{ 0xdd, 0xd5, 0xc3 });
    };
}

fn feedHoverWitness(comptime kind: enum { peer, summary }) !void {
    const Actions = struct {
        messages: usize = 0,
        opened: usize = 0,
        fn click(raw: *anyopaque, _: *vxfw.EventContext, _: Action) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.messages += 1;
        }
        fn open(raw: *anyopaque, _: *vxfw.EventContext, id: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try std.testing.expectEqualStrings("k7m2qx", id);
            self.opened += 1;
        }
    };
    const window = try testWindow();
    defer std.testing.allocator.destroy(window);
    const Text = @import("TerminalText.zig");
    var prepared: viewport.Sized(1024, true) = .{};
    const summary_label = "┄ 9 more lines";
    try prepared.append(View.Mark.summary ++ summary_label ++ View.Mark.reset ++ "\n" ++ View.Mark.summary ++ "┄ 4 more summaries" ++ View.Mark.reset ++ "\nplain " ++ Text.link_open ++ Text.session_link ++ "k7m2qx" ++ Text.link_end ++ "Review this plan" ++ Text.link_close ++ " end\n");
    try prepared.prepare();
    const message: View.Collapsed = .{ .position = 44, .ordinal = 3, .content = .{ .text = .{ .length = 10, .digest = @splat(2) } } };
    try window.append(&.{.{ .key = .{ .position = 50 }, .text = resident.Text.fromDocument(&prepared), .messages = &.{.{ .offset = 0, .target = message }} }});
    var anchor: Feed = .{};
    var actions: Actions = .{};
    var view: Self = .{ .window = window, .anchor = &anchor, .handler = .{ .userdata = &actions, .on_action = Actions.click, .on_open = Actions.open, .on_notice = RetryClicks.notice, .on_scroll = RetryClicks.scroll } };
    view.present(.{ .caps = .{ .width = .unicode } });
    const hover: vaxis.Color = .{ .rgb = .{ 0x2a, 0x31, 0x4a } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    for ([_]u16{ 14, 80 }) |width| {
        const initial = try testFrame(&view, arena.allocator(), width, 12);
        var label: [2]Hover.Rect = undefined;
        var label_count: usize = 0;
        var aggregate: ?Hover.Rect = null;
        var prose: ?Hover.Rect = null;
        for (0..initial.size.height) |row| {
            const position = view.rowPosition(@intCast(row)) orelse continue;
            if (position.offset == prepared.lineEnd(0) + 1) aggregate = .{ .row = @intCast(row), .width = width };
            for (0..width) |col| {
                const glyph = initial.readCell(col, row).char.grapheme;
                const fragment: []const u8 = if (std.mem.eql(u8, glyph, "R"))
                    (if (width == 14) "Review " else "Review this plan")
                else if (width == 14 and col == 0 and std.mem.eql(u8, glyph, "t"))
                    "this plan"
                else
                    continue;
                try std.testing.expect(col + fragment.len <= width);
                for (fragment, 0..) |_, index| try std.testing.expectEqualStrings(fragment[index..][0..1], initial.readCell(col + index, row).char.grapheme);
                try std.testing.expect(label_count < label.len);
                label[label_count] = .{ .row = @intCast(row), .col = @intCast(col), .width = @intCast(fragment.len) };
                label_count += 1;
                if (fragment[0] == 'R') prose = .{ .row = @intCast(row), .width = @intCast(col) };
            }
        }
        try std.testing.expectEqual(@as(usize, if (width == 14) 2 else 1), label_count);
        if (kind == .summary) {
            var summary: ?Hover.Rect = null;
            for (0..initial.size.height) |row| {
                if (std.mem.eql(u8, testCell(initial, row, 0), "┄")) {
                    summary = .{ .row = @intCast(row), .width = @intCast(display_text.width(summary_label, .{ .viewport = .unicode })) };
                    break;
                }
            }
            const target = summary orelse return error.MissingMessageSummary;
            for ([_]Hover.Rect{ target, aggregate orelse return error.MissingAggregateSummary, prose orelse return error.MissingProse }, 0..) |rect, index| {
                try view.widget().handleEvent(&ctx, .{ .mouse = .{ .row = @intCast(rect.row), .col = @intCast(rect.col), .button = .none, .mods = .{}, .type = .motion } });
                const hovered = try testFrame(&view, arena.allocator(), width, 12);
                for (0..width) |col| {
                    const expected = if (index == 0 and col < target.width) hover else initial.readCell(col, @intCast(rect.row)).style.bg;
                    try std.testing.expectEqual(expected, hovered.readCell(col, @intCast(rect.row)).style.bg);
                }
                try std.testing.expectEqual(index == 0, view.hover.pointing);
                try std.testing.expect(view.selection == null and actions.messages == 0 and actions.opened == 0);
            }
        } else {
            for (label[0..label_count]) |rect| {
                try view.widget().handleEvent(&ctx, .{ .mouse = .{ .row = @intCast(rect.row), .col = @intCast(rect.col), .button = .none, .mods = .{}, .type = .motion } });
                const hovered = try testFrame(&view, arena.allocator(), width, 12);
                for (hovered.buffer, 0..) |cell, index| {
                    const col: i17 = @intCast(index % width);
                    const row: i17 = @intCast(index / width);
                    const expected = for (label[0..label_count]) |fragment| {
                        if (fragment.contains(col, row)) break true;
                    } else false;
                    try std.testing.expectEqual(expected, cell.style.ul_style == .single);
                }
                try std.testing.expect(view.hover.pointing and view.selection == null and actions.messages == 0 and actions.opened == 0);
            }
            try retryMouse(&view, &ctx, .{ .row = label[0].row, .col = label[0].col }, .press);
            try retryMouse(&view, &ctx, .{ .row = label[0].row, .col = label[0].col }, .release);
            try std.testing.expectEqual(@as(usize, 1), actions.opened);
            try std.testing.expectEqual(@as(usize, 0), actions.messages);
            actions.opened = 0;
        }
        try view.widget().handleEvent(&ctx, .mouse_leave);
        try std.testing.expect(!view.hover.pointing);
        const left = try testFrame(&view, arena.allocator(), width, 12);
        for (initial.buffer, left.buffer) |before, after| try std.testing.expectEqual(before.style, after.style);
    }
}

test "FeedView hover and drag highlight measure each visible line a bounded number of times" {
    const Actions = struct {
        fn click(_: *anyopaque, _: *vxfw.EventContext, _: Action) !void {}
        fn open(_: *anyopaque, _: *vxfw.EventContext, _: []const u8) !void {}
    };
    var unused: u8 = 0;
    var measured: [2]usize = undefined;
    const heights = [_]u16{ 64, 2048 };
    for (heights, &measured) |height, *count| {
        const window = try testWindow();
        defer std.testing.allocator.destroy(window);
        const text = try std.testing.allocator.alloc(u8, 2 * @as(usize, height));
        defer std.testing.allocator.free(text);
        for (0..height) |line| @memcpy(text[2 * line ..][0..2], "x\n");
        try window.append(&.{.{ .key = .{ .position = 10 }, .text = .{ .bytes = text } }});
        var anchor: Feed = .{};
        var view: Self = .{ .window = window, .anchor = &anchor, .handler = .{ .userdata = &unused, .on_action = Actions.click, .on_open = Actions.open, .on_retry = RetryClicks.retry, .on_notice = RetryClicks.notice, .on_scroll = RetryClicks.scroll } };
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        _ = try testFrame(&view, arena.allocator(), 8, height);
        const start = (try view.spotAt(arena.allocator(), .{ .row = 0, .col = 0 })).?;
        view.selection = .{ .press = .{ .row = 0, .col = 0 }, .pointer = .{ .row = 0, .col = 0 }, .size = view.size, .anchor = start, .head = start, .phase = .dragging };
        viewport.measured_lines = 0;
        const frame = try testFrame(&view, arena.allocator(), 8, height);
        try std.testing.expect(frame.buffer[0].style.reverse);
        count.* = viewport.measured_lines;
    }
    try std.testing.expect(measured[1] <= 32 * measured[0]);
}

const QuoteFixture = struct {
    input: *SessionInput,
    inserted: usize = 0,
    clicked: usize = 0,
    fn begin(raw: *anyopaque) ?SessionInput.Insertion {
        const self: *@This() = @ptrCast(@alignCast(raw));
        return self.input.insertionTarget();
    }
    fn insert(raw: *anyopaque, ctx: *vxfw.EventContext, target: SessionInput.Insertion, body: []const u8) !void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if ((try self.input.insertQuote(ctx.alloc, target, body)) == .redraw) self.inserted += 1;
    }
    fn click(raw: *anyopaque, _: *vxfw.EventContext, _: Action) !void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.clicked += 1;
    }
    fn handler(self: *@This()) Handler {
        return .{ .userdata = self, .on_notice = RetryClicks.notice, .on_scroll = RetryClicks.scroll, .on_action = click, .quote = .{ .begin = begin, .insert = insert } };
    }
};

fn quoteReport(view: *Self, ctx: *vxfw.EventContext, bytes: []const u8) !void {
    var parser: vaxis.Parser = .{};
    const result = try parser.parse(bytes, null);
    try std.testing.expectEqual(bytes.len, result.n);
    const report = result.event.?.mouse;
    try view.widget().handleEvent(ctx, .{ .mouse = report });
}

fn clipboardCommands(ctx: *const vxfw.EventContext) usize {
    var count: usize = 0;
    for (ctx.cmds.items) |command| if (command == .copy_to_clipboard) {
        count += 1;
    };
    return count;
}

test "SUI-111 FeedView drag excludes message chrome from highlight and clipboard" {
    const gpa = std.testing.allocator;
    const Document = viewport.Sized(8192, true);
    const Sink = struct {
        document: *Document,
        pub fn feed(sink: @This(), bytes: []const u8) !void {
            try sink.document.append(bytes);
        }
    };
    for ([_]struct { width: u16, text_x: u16 }{
        .{ .width = 39, .text_x = 30 },
        .{ .width = 46, .text_x = 37 },
        .{ .width = 140, .text_x = 131 },
    }) |case| for ([_]bool{ false, true }) |colour| {
        const width = case.width;
        const base = case.text_x;
        const window = try testWindow();
        defer gpa.destroy(window);
        var document: Document = .{};
        try document.append(PendingText.user_message_on);
        try View.userPrefix(Sink{ .document = &document }, 1);
        try document.append("  › 雪e\u{301}\n" ++ PendingText.user_message_off);
        try document.prepare();
        try window.append(&.{.{ .key = .{ .position = 1 }, .text = resident.Text.fromDocument(&document) }});
        document.clear();
        try document.append(View.Mark.body ++ "next\n" ++ View.Mark.reset);
        try document.prepare();
        try window.append(&.{.{ .key = .{ .position = 2 }, .text = resident.Text.fromDocument(&document) }});
        var anchor: Feed = .{};
        var fixture: RetryClicks = .{};
        var view: Self = .{ .window = window, .anchor = &anchor, .handler = fixture.handler() };
        view.present(.{ .caps = .{ .width = .unicode, .depth = if (colour) .direct else .none }, .colour = colour });
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const alloc = arena.allocator();
        const initial = try testFrame(&view, alloc, width, 10);
        var message_row: ?u16 = null;
        var next_row: ?u16 = null;
        for (0..initial.size.height) |row| {
            if (std.mem.eql(u8, testCell(initial, row, base + 2), "›")) message_row = @intCast(row);
            if (std.mem.eql(u8, testCell(initial, row, 0), "n")) next_row = @intCast(row);
        }
        const row = message_row orelse return error.TestUnexpectedResult;
        const next = next_row orelse return error.TestUnexpectedResult;
        for (0..width) |col| try std.testing.expect(!std.mem.eql(u8, testCell(initial, row, col), ":"));
        for ([_]bool{ false, true }) |backwards| {
            var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = alloc, .cmds = .empty };
            const marker: [2]u16 = .{ base - 1, row + 1 };
            const answer: [2]u16 = .{ 5, next + 1 };
            const start = if (backwards) answer else marker;
            const end = if (backwards) marker else answer;
            var report: [32]u8 = undefined;
            try quoteReport(&view, &ctx, try std.fmt.bufPrint(&report, "\x1b[<0;{d};{d}M", .{ start[0], start[1] }));
            try quoteReport(&view, &ctx, try std.fmt.bufPrint(&report, "\x1b[<32;{d};{d}M", .{ end[0], end[1] }));
            const selected = try testFrame(&view, alloc, width, 10);
            for ([_]u16{ base - 2, base - 1 }) |col| try std.testing.expectEqualDeep(initial.readCell(col, row), selected.readCell(col, row));
            for (base..base + 7) |column| {
                const col: u16 = @intCast(column);
                try std.testing.expectEqual(!initial.readCell(col, row).style.reverse, selected.readCell(col, row).style.reverse);
            }
            try quoteReport(&view, &ctx, try std.fmt.bufPrint(&report, "\x1b[<0;{d};{d}m", .{ end[0], end[1] }));
            try std.testing.expectEqual(@as(usize, 1), clipboardCommands(&ctx));
            for (ctx.cmds.items) |command| if (command == .copy_to_clipboard) {
                try std.testing.expectEqualStrings("  › 雪e\u{301}\nnext", command.copy_to_clipboard);
            };
            const released = try testFrame(&view, alloc, width, 10);
            try std.testing.expectEqualDeep(initial.buffer, released.buffer);
        }
    };
}

const Shown = struct { row: u16, col: u16, text: []const u8 };
const Check = struct {
    fn frame(before: vxfw.Surface, after: vxfw.Surface, shown: ?Shown, quiet: vaxis.Style) !void {
        const w = before.size.width;
        for (0..before.size.height) |row| {
            const reveal = if (shown) |s| s.row == row else false;
            if (!reveal) {
                for (0..w) |col| try std.testing.expectEqualDeep(before.readCell(@intCast(col), @intCast(row)), after.readCell(@intCast(col), @intCast(row)));
                continue;
            }
            var col: u16 = 0;
            var graphemes = std.unicode.Utf8View.initUnchecked(shown.?.text).iterator();
            while (col < w) : (col += 1) {
                const cell = after.readCell(col, @intCast(row));
                if (col >= shown.?.col) if (graphemes.nextCodepointSlice()) |expected| {
                    try std.testing.expectEqualStrings(expected, cell.char.grapheme);
                    try std.testing.expectEqual(quiet.fg, cell.style.fg);
                    continue;
                };
                try std.testing.expectEqualDeep(before.readCell(col, @intCast(row)), cell);
            }
        }
    }
};

fn clickCell(view: *Self, ctx: *vxfw.EventContext, buffer: *[32]u8, col: u16, row: u16) !void {
    try quoteReport(view, ctx, try std.fmt.bufPrint(buffer, "\x1b[<0;{d};{d}M", .{ col + 1, row + 1 }));
    try quoteReport(view, ctx, try std.fmt.bufPrint(buffer, "\x1b[<0;{d};{d}m", .{ col + 1, row + 1 }));
}

const CopyFixture = struct {
    view: ?*Self = null,
    last: ?resident.MessageCopy = null,
    count: usize = 0,

    fn handler(self: *@This()) Handler {
        return .{ .userdata = self, .on_copy = take, .on_notice = RetryClicks.notice, .on_scroll = RetryClicks.scroll };
    }

    fn take(raw: *anyopaque, ctx: *vxfw.EventContext, message: resident.MessageCopy) !void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.last = message;
        self.count += 1;
        if (self.view) |view| view.copiedMessage(message, ctx.io);
    }
};

fn codeMessage(sent: bool, lines: []const ?u64) !viewport.Sized(512, true) {
    const T = PendingText;
    var buffer: [512]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    if (sent) try out.writeAll(T.user_message_on ++ View.Mark.sidenote ++ "09:05" ++ View.Mark.reset);
    try out.writeAll(T.body_on);
    for (lines, 0..) |line, i| {
        const prefix: []const u8 = if (i == 0) "" else T.quote_leader;
        try out.writeAll(T.full_width_on);
        try out.writeAll(prefix);
        try (T.CodeHeader{ .line = line, .language = "zig" }).write(&out);
        try out.writeAll(prefix);
        try out.writeAll(T.CodeTone.plain.code());
        try out.writeAll("return 1;\n" ++ View.Mark.reset ++ T.full_width_off);
    }
    try out.writeAll(T.body_off);
    if (sent) try out.writeAll(T.user_message_off);
    var doc: viewport.Sized(512, true) = .{};
    try doc.append(out.buffered());
    try doc.prepare();
    return doc;
}

test "FeedView code copy confirms only the requested header after success across a resize" {
    const Clock = struct {
        fn now(_: ?*anyopaque, _: std.Io.Clock) std.Io.Timestamp {
            return .fromNanoseconds(0);
        }
    };
    var vtable = std.testing.io.vtable.*;
    vtable.now = Clock.now;
    const t = std.testing;
    for ([_]bool{ false, true }) |sent| {
        const window = try testWindow();
        defer t.allocator.destroy(window);
        defer window.deinit();
        const key: resident.Key = .{ .position = 7, .ordinal = 2 };
        const doc = try codeMessage(sent, &.{ 0, 3 });
        try window.append(&.{.{ .key = key, .has_source = true, .text = resident.Text.fromDocument(&doc) }});
        var anchor: Feed = .{};
        var fixture: CopyFixture = .{};
        var view: Self = .{ .window = window, .anchor = &anchor, .handler = fixture.handler() };
        view.present(.{ .caps = .{ .width = .unicode, .depth = .direct } });
        var arena: std.heap.ArenaAllocator = .init(t.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        var ctx: vxfw.EventContext = .{ .io = t.io, .alloc = alloc, .cmds = .empty };
        ctx.io.vtable = &vtable;
        var report: [32]u8 = undefined;
        const initial = try testFrame(&view, alloc, 32, 12);
        const end: u16 = if (sent) 30 else 32;
        const first: u16 = for (0..initial.size.height) |row| {
            if (std.mem.eql(u8, testCell(initial, row, end - 2), "⧉")) break @intCast(row);
        } else return error.MissingCodeAction;
        const second = first + 2;
        try t.expectEqualStrings("⧉", testCell(initial, second, end - 2));
        try t.expectEqual(view.look.quiet.fg, initial.readCell(end - 2, first).style.fg);
        try t.expectEqual(initial.readCell(end - 1, first).style.bg, initial.readCell(end - 2, first).style.bg);
        try clickCell(&view, &ctx, &report, end - 7, first);
        const shown = try testFrame(&view, alloc, 32, 12);
        const whole_col: u16 = if (sent) end - 1 else 0;
        try t.expectEqualStrings("⧉", testCell(shown, 11, whole_col));
        try t.expectEqual(0, fixture.count);
        try clickCell(&view, &ctx, &report, end - 6, first);
        try t.expectEqualDeep(resident.MessageCopy{ .key = key, .code_line = 0, .tiles = false }, fixture.last.?);
        try t.expectEqualStrings("⧉", testCell(try testFrame(&view, alloc, 32, 12), first, end - 2));
        try clickCell(&view, &ctx, &report, end - 1, second);
        try t.expectEqualDeep(resident.MessageCopy{ .key = key, .code_line = 3, .tiles = false }, fixture.last.?);
        view.copiedMessage(fixture.last.?, ctx.io);
        const due = @import("message_reveal.zig").copied_ms;
        try view.expireReveal(&ctx, due - 1);
        const wider = try testFrame(&view, alloc, 46, 12);
        const mark = wider.size.width - (initial.size.width - end) - 2;
        try t.expectEqualStrings("⧉", testCell(wider, first, mark));
        try t.expectEqualStrings("✓", testCell(wider, second, mark));
        const whole: u16 = if (sent) mark + 1 else 0;
        try t.expectEqualStrings("⧉", testCell(wider, 11, whole));
        try view.expireReveal(&ctx, due);
        try t.expectEqualStrings("⧉", testCell(try testFrame(&view, alloc, 46, 12), second, mark));
        try clickCell(&view, &ctx, &report, whole, 11);
        try t.expectEqualDeep(resident.MessageCopy{ .key = key, .tiles = false }, fixture.last.?);
        try t.expectEqual(3, fixture.count);
    }
}

test "FeedView code copy needs six cells and a fresh plain click on a complete header" {
    const t = std.testing;
    const window = try testWindow();
    defer t.allocator.destroy(window);
    defer window.deinit();
    const key: resident.Key = .{ .position = 4 };
    const doc = try codeMessage(false, &.{ 3, null });
    try window.append(&.{.{ .key = key, .has_source = true, .text = resident.Text.fromDocument(&doc) }});
    var anchor: Feed = .{};
    var fixture: CopyFixture = .{};
    var view: Self = .{ .window = window, .anchor = &anchor, .handler = fixture.handler() };
    fixture.view = &view;
    view.present(.{ .caps = .{ .width = .unicode, .unicode = false, .depth = .none }, .colour = false });
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var ctx: vxfw.EventContext = .{ .io = t.io, .alloc = alloc, .cmds = .empty };
    const narrow = try testFrame(&view, alloc, 5, 20);
    for (0..20) |row| for (0..2) |col| {
        try t.expect(!std.mem.eql(u8, testCell(narrow, row, col), "c"));
    };
    const frame = try testFrame(&view, alloc, 6, 20);
    var copy_row: ?u16 = null;
    for (0..20) |row| {
        if (!std.mem.eql(u8, testCell(frame, row, 1), "c")) continue;
        try t.expect(copy_row == null);
        try expectTextAt(frame, row, 1, "copy");
        copy_row = @intCast(row);
    }
    const row = copy_row orelse return error.MissingCodeAction;
    const at: Cell = .{ .row = row, .col = 1 };
    for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| try view.widget().handleEvent(&ctx, .{ .mouse = .{ .col = 1, .row = @intCast(row), .button = .left, .mods = .{ .ctrl = true }, .type = kind } });
    try retryMouse(&view, &ctx, at, .press);
    _ = try testFrame(&view, alloc, 7, 20);
    try retryMouse(&view, &ctx, at, .release);
    _ = try testFrame(&view, alloc, 6, 20);
    try retryMouse(&view, &ctx, at, .press);
    const updated = try codeMessage(false, &.{ 9, null });
    try window.replace(key, resident.Text.fromDocument(&updated));
    _ = try testFrame(&view, alloc, 6, 20);
    try retryMouse(&view, &ctx, at, .release);
    const end: Cell = for (0..frame.size.width) |col| {
        if (std.mem.eql(u8, testCell(frame, row + 1, col), "t")) break .{ .row = row + 1, .col = @intCast(col) };
    } else return error.MissingCodeBody;
    try retryMouse(&view, &ctx, at, .press);
    try retryMouse(&view, &ctx, end, .drag);
    try retryMouse(&view, &ctx, end, .release);
    try t.expectEqual(1, clipboardCommands(&ctx));
    for (ctx.cmds.items) |command| if (command == .copy_to_clipboard) {
        try t.expectEqualStrings("ret", command.copy_to_clipboard);
    };
    try t.expectEqual(0, fixture.count);
    try retryMouse(&view, &ctx, at, .press);
    try retryMouse(&view, &ctx, at, .release);
    try t.expectEqual(1, fixture.count);
    try t.expectEqual(9, fixture.last.?.code_line.?);
    try expectTextAt(try testFrame(&view, alloc, 6, 20), row, 1, "sent");
}

const ClickClock = struct {
    threadlocal var ms: u64 = 0;
    fn now(_: ?*anyopaque, _: std.Io.Clock) std.Io.Timestamp {
        return .fromNanoseconds(@as(i96, ms) * std.time.ns_per_ms);
    }
};

test "FeedView only uninterrupted message clicks request the source, even across a redraw" {
    const t = std.testing;
    const Contact = enum { uninterrupted, stale_release, moved_release, replaced_press, lost_release };
    var vtable = t.io.vtable.*;
    vtable.now = ClickClock.now;
    for (std.enums.values(Contact)) |contact| {
        errdefer std.debug.print("contact={s}\n", .{@tagName(contact)});
        const window = try testWindow();
        defer t.allocator.destroy(window);
        defer window.deinit();
        const alpha: resident.Key = .{ .position = 1 };
        try window.append(&.{
            .{ .key = alpha, .has_source = true, .text = .{ .bytes = "Alpha\n" } },
            .{ .key = .{ .position = 2 }, .has_source = true, .text = .{ .bytes = "Bravo\n" } },
        });
        var anchor: Feed = .{};
        var fixture: CopyFixture = .{};
        var view: Self = .{ .window = window, .anchor = &anchor, .handler = fixture.handler() };
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = t.io, .alloc = arena.allocator(), .cmds = .empty };
        ctx.io.vtable = &vtable;
        var report: [32]u8 = undefined;
        ClickClock.ms = 1000;
        try expectTextAt(try testFrame(&view, ctx.alloc, 16, 5), 2, 0, "Alpha");
        try clickCell(&view, &ctx, &report, 0, 2);
        try expectTextAt(try testFrame(&view, ctx.alloc, 16, 5), 4, 0, "Bravo");
        ClickClock.ms = 1100;
        if (contact != .uninterrupted) try quoteReport(&view, &ctx, "\x1b[<0;1;5M");
        try window.append(&.{.{ .key = .{ .position = 3 }, .text = .{ .bytes = "Extra\n" } }});
        switch (contact) {
            .uninterrupted, .replaced_press => {},
            .stale_release => try quoteReport(&view, &ctx, "\x1b[<0;1;5m"),
            .moved_release => try quoteReport(&view, &ctx, "\x1b[<0;4;5m"),
            .lost_release => try quoteReport(&view, &ctx, "\x1b[<35;1;5M"),
        }
        try t.expectEqual(0, fixture.count);
        try expectTextAt(try testFrame(&view, ctx.alloc, 16, 5), 0, 0, "Alpha");
        ClickClock.ms = 1200;
        try clickCell(&view, &ctx, &report, 0, 0);
        try t.expectEqual(@as(usize, @intFromBool(contact == .uninterrupted)), fixture.count);
        _ = try testFrame(&view, ctx.alloc, 16, 5);
        ClickClock.ms = 1300;
        try clickCell(&view, &ctx, &report, 0, 0);
        try t.expectEqual(1, fixture.count);
        try t.expectEqualDeep(alpha, fixture.last.?.key);
        try t.expect(fixture.last.?.code_line == null);
        try t.expectEqual(0, clipboardCommands(&ctx));
    }
}

test "FeedView reveals a clicked message's time and copy mark in the blank row below it without moving any row" {
    const T = @import("TerminalText.zig");
    var vtable = std.testing.io.vtable.*;
    vtable.now = ClickClock.now;
    var io = std.testing.io;
    io.vtable = &vtable;
    const stamp: u64 = 1_800_000_000;
    var clock_buffer: [5]u8 = undefined;
    const answer_time = View.clock(stamp, &clock_buffer).?;
    for ([_]u16{ 46, 140 }) |width| for ([_]bool{ false, true }) |colour| {
        const window = try testWindow();
        defer std.testing.allocator.destroy(window);
        var sent: viewport.Sized(256, true) = .{};
        try sent.append(T.user_message_on ++ View.Mark.sidenote ++ "14:20" ++ View.Mark.reset ++ T.body_on ++ "hello there" ++ T.body_off ++ "\n" ++ T.user_message_off);
        try sent.prepare();
        var answer: viewport.Sized(256, true) = .{};
        try answer.append(T.body_on ++ "answer words\n" ++ T.body_off);
        try answer.prepare();
        var next: viewport.Sized(256, true) = .{};
        try next.append("next\n");
        try next.prepare();
        try window.append(&.{
            .{ .key = .{ .position = 1 }, .has_source = true, .text = resident.Text.fromDocument(&sent) },
            .{ .key = .{ .position = 2 }, .has_source = true, .text = resident.Text.fromDocument(&answer), .at = stamp },
            .{ .key = .{ .position = 3 }, .text = resident.Text.fromDocument(&next) },
        });
        var anchor: Feed = .{};
        var fixture: CopyFixture = .{};
        var view: Self = .{ .window = window, .anchor = &anchor, .handler = fixture.handler() };
        fixture.view = &view;
        view.present(.{ .caps = .{ .width = .unicode, .depth = if (colour) .direct else .none }, .colour = colour });
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        const initial = try testFrame(&view, alloc, width, 12);
        const text_end: u16 = width - 2;
        const text_x: u16 = text_end - 11;
        var bubble_row: ?u16 = null;
        var answer_row: ?u16 = null;
        var next_row: ?u16 = null;
        for (0..initial.size.height) |row| {
            if (std.mem.eql(u8, testCell(initial, row, text_x), "h")) bubble_row = @intCast(row);
            if (std.mem.eql(u8, testCell(initial, row, 0), "a")) answer_row = @intCast(row);
            if (std.mem.eql(u8, testCell(initial, row, 0), "n")) next_row = @intCast(row);
        }
        const bubble_gap = bubble_row.? + 2;
        const answer_gap = answer_row.? + 1;
        try std.testing.expectEqual(bubble_gap + 1, answer_row.?);
        try std.testing.expectEqual(answer_gap + 1, next_row.?);
        var ctx: vxfw.EventContext = .{ .io = io, .alloc = alloc, .cmds = .empty };
        var report: [32]u8 = undefined;

        try clickCell(&view, &ctx, &report, text_x + 3, bubble_row.?);
        const mark_col = text_end - 1;
        try Check.frame(initial, try testFrame(&view, alloc, width, 12), .{ .row = bubble_gap, .col = text_end - 8, .text = "14:20  ⧉" }, view.look.quiet);
        try std.testing.expectEqual(@as(usize, 0), clipboardCommands(&ctx));

        try clickCell(&view, &ctx, &report, mark_col, bubble_gap);
        try std.testing.expectEqual(@as(usize, 1), fixture.count);
        try std.testing.expectEqual(1, fixture.last.?.key.position);
        for (ctx.cmds.items) |command| try std.testing.expect(command != .tick);
        try Check.frame(initial, try testFrame(&view, alloc, width, 12), .{ .row = bubble_gap, .col = text_end - 8, .text = "14:20  ✓" }, view.look.quiet);
        const due = Reveal.deadline(view.reveal).?;
        try view.expireReveal(&ctx, due - 1);
        try Check.frame(initial, try testFrame(&view, alloc, width, 12), .{ .row = bubble_gap, .col = text_end - 8, .text = "14:20  ✓" }, view.look.quiet);
        try view.expireReveal(&ctx, due);
        try Check.frame(initial, try testFrame(&view, alloc, width, 12), .{ .row = bubble_gap, .col = text_end - 8, .text = "14:20  ⧉" }, view.look.quiet);

        try clickCell(&view, &ctx, &report, text_x, bubble_row.?);
        try Check.frame(initial, try testFrame(&view, alloc, width, 12), null, view.look.quiet);

        try clickCell(&view, &ctx, &report, text_x, bubble_row.?);
        try clickCell(&view, &ctx, &report, 2, answer_row.?);
        var answer_text: [16]u8 = undefined;
        const answer_reveal = try std.fmt.bufPrint(&answer_text, "{s}  ⧉", .{answer_time});
        try Check.frame(initial, try testFrame(&view, alloc, width, 12), .{ .row = answer_gap, .col = 0, .text = answer_reveal }, view.look.quiet);
        ctx.cmds.clearRetainingCapacity();
        fixture.count = 0;
        try clickCell(&view, &ctx, &report, 7, answer_gap);
        try std.testing.expectEqual(@as(usize, 1), fixture.count);
        try std.testing.expectEqual(2, fixture.last.?.key.position);

        try clickCell(&view, &ctx, &report, 0, next_row.?);
        try Check.frame(initial, try testFrame(&view, alloc, width, 12), null, view.look.quiet);
        try clickCell(&view, &ctx, &report, 2, answer_row.?);
        try clickCell(&view, &ctx, &report, 2, answer_gap);
        try Check.frame(initial, try testFrame(&view, alloc, width, 12), null, view.look.quiet);

        for ([_]struct { col: u16, row: u16, gap: u16, confirm_col: u16, confirmation: []const u8, position: u64 }{
            .{ .col = text_x, .row = bubble_row.?, .gap = bubble_gap, .confirm_col = text_end - 8, .confirmation = "14:20  ✓", .position = 1 },
            .{ .col = 2, .row = answer_row.?, .gap = answer_gap, .confirm_col = 0, .confirmation = try std.fmt.allocPrint(alloc, "{s}  ✓", .{answer_time}), .position = 2 },
        }) |message| {
            ctx.cmds.clearRetainingCapacity();
            fixture.count = 0;
            ClickClock.ms += 2000;
            try clickCell(&view, &ctx, &report, message.col, message.row);
            try std.testing.expectEqual(@as(usize, 0), clipboardCommands(&ctx));
            _ = try testFrame(&view, alloc, width, 12);
            if (message.row == bubble_row.?) try window.replace(.{ .position = 3 }, .{ .bytes = "more\n" });
            view.present(view.props);
            const updated = try testFrame(&view, alloc, width, 12);
            ClickClock.ms += 300;
            const at: Cell = .{ .row = message.row, .col = message.col };
            try retryMouse(&view, &ctx, at, .press);
            try retryMouse(&view, &ctx, at, .drag);
            try retryMouse(&view, &ctx, at, .release);
            try Check.frame(updated, try testFrame(&view, alloc, width, 12), .{ .row = message.gap, .col = message.confirm_col, .text = message.confirmation }, view.look.quiet);
            ClickClock.ms += 1;
            try clickCell(&view, &ctx, &report, message.col, message.row);
            try std.testing.expectEqual(@as(usize, 1), fixture.count);
            try std.testing.expectEqual(message.position, fixture.last.?.key.position);
        }
    };
}

test "FeedView whole message source mark requests the original instead of displayed table spacing" {
    const T = @import("TerminalText.zig");
    const col = comptime T.TableMark.left.code();
    const row = comptime T.TableMark.row.code();
    const gpa = std.testing.allocator;
    const window = try testWindow();
    defer gpa.destroy(window);
    defer window.deinit();
    try appendQuoteTestRow(window, 1, "\n\n  answer\n" ++ T.gutter ++ "  code\n" ++ T.quoted_leader_on ++ "│" ++ T.leader_off ++ " note\n" ++ col ++ "A" ++ col ++ "B" ++ row ++ "x" ++ col ++ "y\n\n\n");
    var anchor: Feed = .{};
    var capture: CopyFixture = .{};
    window.entries[0].has_source = true;
    var view: Self = .{ .window = window, .anchor = &anchor, .handler = capture.handler() };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = alloc, .cmds = .empty };
    var report: [32]u8 = undefined;
    _ = try testFrame(&view, alloc, 20, 13);
    try clickCell(&view, &ctx, &report, 2, 2);
    _ = try testFrame(&view, alloc, 20, 13);
    try clickCell(&view, &ctx, &report, 0, 12);
    try std.testing.expectEqual(0, clipboardCommands(&ctx));
    const queued = capture.last orelse return error.MissingMessageCopy;
    try std.testing.expectEqualDeep(window.entries[0].key, queued.key);
    try std.testing.expect(!view.reveal.done());
    view.copiedMessage(.{ .key = .{ .position = 2 }, .tiles = false }, ctx.io);
    try std.testing.expect(!view.reveal.done());
    view.copiedMessage(queued, ctx.io);
    try std.testing.expect(view.reveal.done());
}

test "FeedView double-click never sends a collapsed message or its neighbor" {
    const window = try testWindow();
    defer std.testing.allocator.destroy(window);
    var sent: viewport.Sized(256, true) = .{};
    try sent.append(PendingText.user_message_on ++ View.Mark.sidenote ++ "09:05" ++ View.Mark.reset ++ PendingText.body_on ++ "hello" ++ PendingText.body_off ++ "\n" ++ View.Mark.summary ++ "┄ 4 more lines" ++ View.Mark.reset ++ PendingText.user_message_off ++ "\n");
    try sent.prepare();
    try window.append(&.{
        .{ .key = .{ .position = 1 }, .has_source = true, .text = resident.Text.fromDocument(&sent) },
        .{ .key = .{ .position = 2 }, .text = .{ .bytes = "unrelated answer\n" } },
    });
    var anchor: Feed = .{};
    var fixture: RetryClicks = .{};
    var view: Self = .{ .window = window, .anchor = &anchor, .handler = fixture.handler() };
    view.present(.{ .caps = .{ .width = .unicode } });
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = alloc, .cmds = .empty };
    var report: [32]u8 = undefined;
    const frame = try testFrame(&view, alloc, 46, 12);
    for (0..frame.size.height) |row| for (0..frame.size.width) |col| {
        if (!std.mem.eql(u8, testCell(frame, row, col), "h")) continue;
        for (0..2) |_| {
            try clickCell(&view, &ctx, &report, @intCast(col), @intCast(row));
            _ = try testFrame(&view, alloc, 46, 12);
        }
        try std.testing.expectEqual(0, clipboardCommands(&ctx));
        return;
    };
    return error.MissingMessage;
}

test "FeedView reveal draws in the blank row under the last message, with or without an activity tail" {
    const T = @import("TerminalText.zig");
    for ([_]bool{ false, true }) |working| {
        const window = try testWindow();
        defer std.testing.allocator.destroy(window);
        var sent: viewport.Sized(256, true) = .{};
        try sent.append(T.user_message_on ++ View.Mark.sidenote ++ "09:05" ++ View.Mark.reset ++ T.body_on ++ "hello" ++ T.body_off ++ "\n" ++ T.user_message_off);
        try sent.prepare();
        try window.append(&.{.{ .key = .{ .position = 1 }, .has_source = true, .text = resident.Text.fromDocument(&sent) }});
        const activity: vxfw.Text = .{ .text = "Thinking" };
        var anchor: Feed = .{};
        var fixture: RetryClicks = .{};
        var view: Self = .{ .window = window, .anchor = &anchor, .handler = fixture.handler() };
        view.present(.{ .caps = .{ .width = .unicode }, .tail = if (working) activity.widget() else null });
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        const initial = try testFrame(&view, alloc, 46, 8);
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = alloc, .cmds = .empty };
        var row: u16 = 0;
        while (!std.mem.eql(u8, testCell(initial, row, 39), "h")) row += 1;
        var report: [32]u8 = undefined;
        try clickCell(&view, &ctx, &report, 39, row);
        try std.testing.expect(view.reveal.revealed() != null and !view.reveal.done());
        const frame = try testFrame(&view, alloc, 46, 8);
        for (0..frame.size.height) |r| for (0..46) |col| {
            if (r == row + 2 and col >= 44 - 8) continue;
            try std.testing.expectEqualDeep(initial.readCell(@intCast(col), @intCast(r)), frame.readCell(@intCast(col), @intCast(r)));
        };
        for ("09:05  ", 36..) |byte, col| try std.testing.expectEqual(byte, testCell(frame, row + 2, col)[0]);
        try std.testing.expectEqualStrings("⧉", testCell(frame, row + 2, 43));
        try std.testing.expectEqual(@as(usize, if (working) 1 else 0), frame.children.len);
        if (working) try std.testing.expectEqual(@as(i17, row) + 3, frame.children[0].origin.row);
        try std.testing.expect(view.drawn.reveal != null);
    }
}

test "FeedView reveals the latest answer or sent message in the blank row under it, with or without an activity tail" {
    const T = @import("TerminalText.zig");
    const stamp: u64 = 1_800_000_000;
    var clock_buffer: [5]u8 = undefined;
    const answer_time = View.clock(stamp, &clock_buffer).?;
    for ([_]bool{ true, false }) |latest_answer| {
        for ([_]bool{ false, true }) |working| {
            const window = try testWindow();
            defer std.testing.allocator.destroy(window);
            var sent: viewport.Sized(256, true) = .{};
            try sent.append(T.user_message_on ++ View.Mark.sidenote ++ "14:20" ++ View.Mark.reset ++ T.body_on ++ "hello there" ++ T.body_off ++ "\n" ++ T.user_message_off);
            try sent.prepare();
            var answer: viewport.Sized(256, true) = .{};
            try answer.append(T.body_on ++ "answer words\n" ++ T.body_off);
            try answer.prepare();
            if (latest_answer) try window.append(&.{
                .{ .key = .{ .position = 1 }, .has_source = true, .text = resident.Text.fromDocument(&sent) },
                .{ .key = .{ .position = 2 }, .has_source = true, .text = resident.Text.fromDocument(&answer), .at = stamp },
            }) else try window.append(&.{
                .{ .key = .{ .position = 1 }, .has_source = true, .text = resident.Text.fromDocument(&answer), .at = stamp },
                .{ .key = .{ .position = 2 }, .has_source = true, .text = resident.Text.fromDocument(&sent) },
            });
            const activity: vxfw.Text = .{ .text = "Thinking" };
            var anchor: Feed = .{};
            var fixture: RetryClicks = .{};
            var view: Self = .{ .window = window, .anchor = &anchor, .handler = fixture.handler() };
            view.present(.{ .caps = .{ .width = .unicode }, .tail = if (working) activity.widget() else null });
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const alloc = arena.allocator();
            const initial = try testFrame(&view, alloc, 46, 12);
            var text_row: u16 = 0;
            if (latest_answer) {
                while (!std.mem.eql(u8, testCell(initial, text_row, 0), "a")) text_row += 1;
            } else {
                while (!std.mem.eql(u8, testCell(initial, text_row, 33), "h")) text_row += 1;
            }
            const gap_row: u16 = if (latest_answer) text_row + 1 else text_row + 2;
            for (0..46) |col| try std.testing.expectEqualStrings(" ", testCell(initial, gap_row, col));
            try std.testing.expectEqual(@as(usize, if (working) 1 else 0), initial.children.len);
            if (working) try std.testing.expectEqual(@as(i17, gap_row) + 1, initial.children[0].origin.row);
            var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = alloc, .cmds = .empty };
            var report: [32]u8 = undefined;
            var answer_text: [16]u8 = undefined;
            if (latest_answer) {
                try clickCell(&view, &ctx, &report, 2, text_row);
                const shown: Shown = .{ .row = gap_row, .col = 0, .text = try std.fmt.bufPrint(&answer_text, "{s}  ⧉", .{answer_time}) };
                try Check.frame(initial, try testFrame(&view, alloc, 46, 12), shown, view.look.quiet);
            } else {
                try clickCell(&view, &ctx, &report, 36, text_row);
                try Check.frame(initial, try testFrame(&view, alloc, 46, 12), .{ .row = gap_row, .col = 36, .text = "14:20  ⧉" }, view.look.quiet);
            }
            try std.testing.expect(view.drawn.reveal != null);
        }
    }
}

test "FeedView edge drag scrolls one step per interval whatever reveal ticks arrive" {
    const T = @import("TerminalText.zig");
    const Scrolls = struct {
        count: usize = 0,
        copies: CopyFixture = .{},
        fn take(raw: *anyopaque, ctx: *vxfw.EventContext, message: resident.MessageCopy) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try CopyFixture.take(&self.copies, ctx, message);
        }
        fn notice(_: *anyopaque, _: *vxfw.EventContext, _: []const u8) !void {}
        fn scroll(raw: *anyopaque, _: *vxfw.EventContext, up: bool) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try std.testing.expect(up);
            self.count += 1;
        }
    };
    const span_ms = 2000;
    for ([_]bool{ false, true }) |copied_twice| {
        const window = try testWindow();
        defer std.testing.allocator.destroy(window);
        var sent: viewport.Sized(256, true) = .{};
        try sent.append(T.user_message_on ++ View.Mark.sidenote ++ "09:05" ++ View.Mark.reset ++ T.body_on ++ "hello" ++ T.body_off ++ "\n" ++ T.user_message_off);
        try sent.prepare();
        var next: viewport.Sized(256, true) = .{};
        try next.append("next\n");
        try next.prepare();
        try window.append(&.{
            .{ .key = .{ .position = 1 }, .has_source = true, .text = resident.Text.fromDocument(&sent) },
            .{ .key = .{ .position = 2 }, .text = resident.Text.fromDocument(&next) },
        });
        var anchor: Feed = .{};
        var scrolls: Scrolls = .{};
        var view: Self = .{ .window = window, .anchor = &anchor, .handler = .{ .userdata = &scrolls, .on_notice = Scrolls.notice, .on_scroll = Scrolls.scroll, .on_copy = Scrolls.take } };
        scrolls.copies.view = &view;
        view.present(.{ .caps = .{ .width = .unicode } });
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        const frame = try testFrame(&view, alloc, 46, 8);
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = alloc, .cmds = .empty };
        var report: [32]u8 = undefined;
        var row: u16 = 0;
        while (!std.mem.eql(u8, testCell(frame, row, 39), "h")) row += 1;
        if (copied_twice) {
            for ([_][2]u16{ .{ 40, row }, .{ 43, row + 2 }, .{ 43, row + 2 } }) |cell| {
                try quoteReport(&view, &ctx, try std.fmt.bufPrint(&report, "\x1b[<0;{d};{d}M", .{ cell[0] + 1, cell[1] + 1 }));
                try quoteReport(&view, &ctx, try std.fmt.bufPrint(&report, "\x1b[<0;{d};{d}m", .{ cell[0] + 1, cell[1] + 1 }));
                _ = try testFrame(&view, alloc, 46, 8);
            }
            try std.testing.expectEqual(@as(usize, 2), scrolls.copies.count);
        }
        try quoteReport(&view, &ctx, try std.fmt.bufPrint(&report, "\x1b[<0;1;{d}M", .{row + 4}));
        try quoteReport(&view, &ctx, "\x1b[<32;1;1M");
        const first = view.selection.?.edge_scroll.scroll_at.?;
        const end = first + span_ms;
        var now = first - 16;
        while (now <= end + 15) : (now += 16) {
            try view.expireReveal(&ctx, now);
            try view.advanceDrag(&ctx, now);
            try view.advanceDrag(&ctx, now);
        }
        try std.testing.expectEqual(@as(usize, span_ms / text_drag.edge_scroll_ms + 1), scrolls.count);
        try std.testing.expect(!view.reveal.done());
        for (ctx.cmds.items) |command| try std.testing.expect(command != .tick);
    }
}

test "SUI-198 FeedView quote gesture latches press intent and preserves selected text" {
    try quoteIntentWitness();
    try wrappedQuoteWitness();
}

fn quoteIntentWitness() !void {
    const gpa = std.testing.allocator;
    const window = try testWindow();
    defer gpa.destroy(window);
    try appendQuoteTestRow(window, 1, "雪e\u{301}\n\nlast\n");
    const input = try gpa.create(SessionInput);
    defer gpa.destroy(input);
    var anchor: Feed = .{};
    var fixture: QuoteFixture = .{ .input = input };
    var view: Self = .{ .window = window, .anchor = &anchor, .handler = fixture.handler() };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    for ([_]bool{ false, true }) |backwards| {
        input.init();
        _ = input.append("leftRIGHT");
        input.editor().setCursor(4);
        _ = try testFrame(&view, arena.allocator(), 16, 4);
        try quoteReport(&view, &ctx, if (backwards) "\x1b[<8;4;3M" else "\x1b[<8;1;1M");
        try std.testing.expect(view.selection.?.purpose == .quote);
        try quoteReport(&view, &ctx, if (backwards) "\x1b[<32;1;1M" else "\x1b[<32;4;3M");
        if (backwards) try quoteReport(&view, &ctx, "\x1b[<64;1;1M");
        _ = try testFrame(&view, arena.allocator(), 16, 4);
        try quoteReport(&view, &ctx, if (backwards) "\x1b[<0;1;1m" else "\x1b[<0;4;3m");
        try std.testing.expectEqualStrings("left\n\n> 雪e\u{301}\n>\n> last\nRIGHT", input.composition().bytes);
        try std.testing.expect(!input.lent());
        try std.testing.expectEqual(@as(usize, 0), clipboardCommands(&ctx));
        const revision = input.revision;
        try quoteReport(&view, &ctx, "\x1b[<0;4;3m");
        try std.testing.expectEqual(revision, input.revision);
    }
    try std.testing.expectEqual(@as(usize, 2), fixture.inserted);
    input.init();
    _ = input.append("draft");
    try quoteReport(&view, &ctx, "\x1b[<0;1;1M");
    try quoteReport(&view, &ctx, "\x1b[<40;4;3M");
    try quoteReport(&view, &ctx, "\x1b[<8;4;3m");
    try std.testing.expectEqual(@as(usize, 1), clipboardCommands(&ctx));
    try std.testing.expectEqualStrings("draft", input.composition().bytes);
    try std.testing.expectEqual(@as(usize, 2), fixture.inserted);
}

test "SUI-199 FeedView quote gesture discards invalid releases without side effects" {
    const gpa = std.testing.allocator;
    const window = try testWindow();
    defer gpa.destroy(window);
    const input = try gpa.create(SessionInput);
    defer gpa.destroy(input);
    var anchor: Feed = .{};
    var fixture: QuoteFixture = .{ .input = input };
    var view: Self = .{ .window = window, .anchor = &anchor, .handler = fixture.handler() };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    const Case = enum { focus, resize, replace, append, evict, draft, caret };
    for (std.enums.values(Case)) |case| {
        input.init();
        _ = input.append("leftRIGHT");
        input.editor().setCursor(4);
        window.trim(window.count, 0);
        try appendQuoteTestRow(window, 1, "first\nsecond\nthird\n");
        anchor.follow();
        _ = try testFrame(&view, arena.allocator(), 16, 3);
        try quoteReport(&view, &ctx, "\x1b[<8;1;1M");
        try quoteReport(&view, &ctx, "\x1b[<40;4;2M");
        switch (case) {
            .focus => try view.widget().handleEvent(&ctx, .focus_out),
            .resize => {
                _ = try testFrame(&view, arena.allocator(), 8, 3);
            },
            .replace => try window.replace(.{ .position = 1 }, .{ .bytes = "unrelated\n" }),
            .append => try appendQuoteTestRow(window, 2, "stream\n"),
            .evict => window.trim(window.count, 0),
            .draft => {
                _ = input.append("!");
            },
            .caret => input.editor().setCursor(0),
        }
        const draft = try arena.allocator().dupe(u8, input.composition().bytes);
        const caret = input.composition().cursor;
        try quoteReport(&view, &ctx, "\x1b[<8;4;2m");
        try std.testing.expectEqualStrings(draft, input.composition().bytes);
        try std.testing.expectEqual(caret, input.composition().cursor);
        try std.testing.expect(!input.lent());
        try std.testing.expectEqual(@as(usize, 0), clipboardCommands(&ctx));
        try std.testing.expectEqual(@as(usize, 0), fixture.inserted);
        try std.testing.expectEqual(@as(usize, 0), fixture.clicked);
    }
}

fn wrappedQuoteWitness() !void {
    const gpa = std.testing.allocator;
    const window = try testWindow();
    defer gpa.destroy(window);
    const words = "👩🏽‍💻 王秀英 e\u{301}\n\nbartholomew.fitzgerald@northwind-industries-holdings.example.com\n";
    try appendQuoteTestRow(window, 1, words);
    const input = try gpa.create(SessionInput);
    defer gpa.destroy(input);
    var anchor: Feed = .{};
    var fixture: QuoteFixture = .{ .input = input };
    var view: Self = .{ .window = window, .anchor = &anchor, .handler = fixture.handler() };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    for ([_]u16{ 4, 8, 16, 46, 140 }) |width| {
        input.init();
        var height: u16 = 1;
        for (window.heights(.{ .width = width, .method = .unicode })) |entry| for (entry.lines) |rows| {
            height += @intCast(rows);
        };
        _ = try testFrame(&view, arena.allocator(), width, height);
        try view.widget().handleEvent(&ctx, .{ .mouse = .{ .row = 0, .col = 0, .type = .press, .button = .left, .mods = .{ .alt = true } } });
        try view.widget().handleEvent(&ctx, .{ .mouse = .{ .row = @intCast(height - 1), .col = @intCast(width - 1), .type = .drag, .button = .left, .mods = .{ .alt = true } } });
        try view.widget().handleEvent(&ctx, .{ .mouse = .{ .row = @intCast(height - 1), .col = @intCast(width - 1), .type = .release, .button = .left, .mods = .{ .alt = true } } });
        try std.testing.expectEqualStrings("> 👩🏽‍💻 王秀英 e\u{301}\n>\n> bartholomew.fitzgerald@northwind-industries-holdings.example.com\n", input.composition().bytes);
        try std.testing.expectEqual(@as(usize, 0), clipboardCommands(&ctx));
    }
}

fn appendQuoteTestRow(window: *Window, position: u64, bytes: []const u8) !void {
    var document: viewport.Sized(1024, true) = .{};
    try document.append(@import("TerminalText.zig").body_on);
    try document.append(bytes);
    try document.append(@import("TerminalText.zig").body_off);
    try document.prepare();
    try window.append(&.{.{ .key = .{ .position = position }, .text = resident.Text.fromDocument(&document) }});
}

test "FeedView canonical failure annotation is exact-key frame decoration rather than a second Message" {
    for ([_]struct { width: u16, text_x: u16 }{ .{ .width = 46, .text_x = 36 }, .{ .width = 140, .text_x = 130 } }) |case| {
        const width = case.width;
        const x = case.text_x;
        const window = try testWindow();
        defer std.testing.allocator.destroy(window);
        var prepared: viewport.Sized(256, true) = .{};
        try prepared.append(PendingText.user_message_on ++ "original\n" ++ PendingText.user_message_off);
        try prepared.prepare();
        try window.append(&.{.{ .key = .{ .position = 20 }, .text = resident.Text.fromDocument(&prepared), .message_key = @splat('A') }});
        const original = try std.testing.allocator.dupe(u8, window.document.text());
        defer std.testing.allocator.free(original);
        var anchor: Feed = .{};
        var view: Self = .{ .window = window, .anchor = &anchor };
        var note: resident.MessageNote = .{ .key = @splat('A'), .say = .quiet("Not confirmed · ctrl+r retries original") };
        view.present(.{ .caps = .{ .width = .unicode }, .message_note = note });
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const first = try testFrame(&view, arena.allocator(), width, 7);
        try std.testing.expectEqualStrings("o", testCell(first, 3, x));
        try std.testing.expectEqualStrings("N", testCell(first, 5, 2));
        try std.testing.expectEqual(@as(usize, 1), window.count);
        try std.testing.expectEqual(@as(u32, 1), window.tail_rows);
        try std.testing.expectEqualStrings(original, window.document.text());
        const repeated = try testFrame(&view, arena.allocator(), width, 7);
        try std.testing.expectEqualDeep(first.buffer, repeated.buffer);
        note.key = @splat('B');
        view.present(.{ .caps = .{ .width = .unicode }, .message_note = note });
        const other = try testFrame(&view, arena.allocator(), width, 7);
        try std.testing.expectEqualStrings("o", testCell(other, 4, x));
        try std.testing.expectEqualStrings(original, window.document.text());
    }
}

test "SUI-38 FeedView separates consecutive message bands on the chat ground" {
    const Bubble = struct { text_x: u16, band_x: u16, band_w: u16 };
    for ([_]struct { width: u16, short: Bubble, long: Bubble }{
        .{ .width = 46, .short = .{ .text_x = 39, .band_x = 37, .band_w = 9 }, .long = .{ .text_x = 2, .band_x = 0, .band_w = 46 } },
        .{ .width = 140, .short = .{ .text_x = 133, .band_x = 131, .band_w = 9 }, .long = .{ .text_x = 82, .band_x = 80, .band_w = 60 } },
    }) |case| for ([_]bool{ false, true }) |colour| {
        const width = case.width;
        const window = try testWindow();
        defer std.testing.allocator.destroy(window);
        var short: viewport.Sized(512, true) = .{};
        try short.append(PendingText.user_message_on ++ "short\n" ++ PendingText.user_message_off);
        try short.prepare();
        var long: viewport.Sized(512, true) = .{};
        try long.append(PendingText.user_message_on ++ "");
        const count: usize = if (width == 46) 75 else 265;
        for (0..count) |_| try long.append("x");
        try long.append("\n" ++ PendingText.user_message_off);
        try long.prepare();
        try window.append(&.{
            .{ .key = .{ .position = 1 }, .text = resident.Text.fromDocument(&short) },
            .{ .key = .{ .position = 2 }, .text = resident.Text.fromDocument(&long) },
        });
        var anchor: Feed = .{};
        var view: Self = .{ .window = window, .anchor = &anchor };
        view.present(.{ .caps = .{ .width = .unicode, .depth = if (colour) .direct else .none }, .colour = colour });
        const ground: vaxis.Color = if (colour) .{ .rgb = .{ 0x1b, 0x21, 0x36 } } else .default;
        const user_band: vaxis.Color = .{ .rgb = .{ 0x1f, 0x26, 0x3d } };
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const frame = try testFrame(&view, arena.allocator(), width, 12);
        var first: ?u16 = null;
        var second: ?u16 = null;
        for (0..frame.size.height) |row| {
            if (std.mem.eql(u8, testCell(frame, row, case.short.text_x), "s")) {
                if (first == null) first = @intCast(row) else return error.TestUnexpectedResult;
            }
            if (second == null and std.mem.eql(u8, testCell(frame, row, case.long.text_x), "x")) second = @intCast(row);
        }
        const first_row = first orelse return error.TestUnexpectedResult;
        const second_row = second orelse return error.TestUnexpectedResult;
        try std.testing.expect(second_row >= first_row + 4);
        const gap_row = second_row - 2;
        for (0..width) |column| {
            const gap = frame.readCell(@intCast(column), gap_row);
            try std.testing.expectEqualStrings(" ", gap.char.grapheme);
            try std.testing.expectEqual(ground, gap.style.bg);
            try std.testing.expect(!gap.style.reverse);
            for ([_]struct { row: u16, bubble: Bubble }{ .{ .row = gap_row - 1, .bubble = case.short }, .{ .row = gap_row + 1, .bubble = case.long } }) |pad| {
                const padding = frame.readCell(@intCast(column), pad.row);
                try std.testing.expectEqualStrings(" ", padding.char.grapheme);
                const in_band = column >= pad.bubble.band_x and column < pad.bubble.band_x + pad.bubble.band_w;
                if (!in_band) {
                    try std.testing.expectEqual(ground, padding.style.bg);
                    try std.testing.expect(!padding.style.reverse);
                } else if (colour) try std.testing.expectEqual(user_band, padding.style.bg) else try std.testing.expect(padding.style.reverse);
            }
        }
    };
}

fn testFrameCell(self: *Self, arena: std.mem.Allocator, width: u16, height: u16, cell: vxfw.Size) !vxfw.Surface {
    vxfw.DrawContext.init(.unicode);
    return self.widget().draw(.{ .arena = arena, .cell_arena = arena, .min = .{}, .max = .{ .width = width, .height = height }, .cell_size = cell });
}

const TestThumbnails = struct {
    fn at(_: *anyopaque, _: [32]u8) ?vaxis.Image {
        return vaxis.Image.init(7, 4, 3);
    }
};

test "tiles draw only when the whole band is on screen" {
    var document: viewport.Sized(512, true) = .{};
    try document.append(PendingText.tiles_on ++ PendingText.user_message_on ++ "short\n" ++ PendingText.user_message_off);
    try document.prepare();
    const window = try testWindow();
    defer std.testing.allocator.destroy(window);
    var images: resident.Images = .{};
    images.add(.{ .digest = @splat(1), .media = .{ .format = .png, .width = 4, .height = 3 } });
    images.total = 1;
    try window.append(&.{.{ .key = .{ .position = 1 }, .text = resident.Text.fromDocument(&document), .images = images }});
    var anchor: Feed = .{};
    var none: u8 = 0;
    var view: Self = .{ .window = window, .anchor = &anchor };
    view.present(.{ .caps = .{ .width = .unicode, .depth = .none }, .thumbnails = .{ .userdata = &none, .at = TestThumbnails.at } });
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for (1..12) |height| {
        const frame = try testFrameCell(&view, arena.allocator(), 80, @intCast(height), .{ .width = 10, .height = 20 });
        if (height < 7) {
            try std.testing.expectEqual(@as(usize, 0), frame.children.len);
            continue;
        }
        try std.testing.expectEqual(@as(usize, 1), frame.children.len);
        const tile = frame.children[0];
        try std.testing.expectEqual(@as(u16, @intCast(height - 7)), tile.origin.row);
        try std.testing.expectEqual(@as(u16, 22), tile.origin.col);
        try std.testing.expectEqual(@as(u16, 8), tile.surface.size.width);
        try std.testing.expectEqual(@as(u16, 3), tile.surface.size.height);
        try std.testing.expectEqual(@as(u32, 7), tile.surface.buffer[0].image.?.img_id);
    }
}

test "feed tiles reflow with the terminal and keep clicks, selection and scrolling aligned" {
    var document: viewport.Sized(512, true) = .{};
    try document.append(PendingText.tiles_on ++ "short\n");
    try document.prepare();
    const window = try testWindow();
    defer std.testing.allocator.destroy(window);
    var images: resident.Images = .{};
    images.add(.{ .digest = @splat(1), .media = .{ .format = .png, .width = 8, .height = 1 } });
    images.add(.{ .digest = @splat(2), .media = .{ .format = .png, .width = 100, .height = 400 } });
    images.total = 2;
    try window.append(&.{.{ .key = .{ .position = 1 }, .text = resident.Text.fromDocument(&document), .images = images }});
    var anchor: Feed = .{};
    var none: u8 = 0;
    var view: Self = .{ .window = window, .anchor = &anchor };
    view.present(.{ .caps = .{ .width = .unicode, .depth = .none }, .thumbnails = .{ .userdata = &none, .at = TestThumbnails.at } });
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const cell: vxfw.Size = .{ .width = 10, .height = 20 };
    const mixed = try testFrameCell(&view, alloc, 21, 5, cell);
    try std.testing.expectEqual(2, mixed.children.len);
    const wide = mixed.children[0];
    try std.testing.expectEqual(1, wide.origin.row);
    try std.testing.expectEqual(1, wide.surface.size.height);
    const size = wide.surface.buffer[0].image.?.options.size.?;
    try std.testing.expectEqual(16, size.cols.?);
    try std.testing.expect(size.rows == null);
    const tall = mixed.children[1];
    try std.testing.expectEqual(18, tall.origin.col);
    try std.testing.expectEqual(0, tall.origin.row);
    try std.testing.expectEqual(200, tall.surface.buffer[0].image.?.options.clip_region.?.height.?);
    try std.testing.expect(view.tileAt(.{ .row = 0, .col = 0 }) == null);
    try std.testing.expectEqual(1, view.tileAt(.{ .row = 2, .col = 20 }).?.at);
    try expectTextAt(mixed, 4, 0, "short");

    const compact = try testFrameCell(&view, alloc, 20, 5, cell);
    try std.testing.expectEqual(1, compact.children.len);
    try std.testing.expectEqual(2, compact.children[0].origin.row);
    try expectTextAt(compact, 2, 18, "+1");
    try std.testing.expect(view.tileAt(.{ .row = 2, .col = 18 }) == null);
    try std.testing.expectEqual(0, view.tileAt(.{ .row = 2, .col = 15 }).?.at);
    try expectTextAt(compact, 4, 0, "short");
    const selected = (try view.spotAt(alloc, .{ .row = 4, .col = 2 })).?;
    try std.testing.expectEqual(2, selected.start.offset);
    const square = try testFrameCell(&view, alloc, 20, 5, .{ .width = 10, .height = 10 });
    try std.testing.expectEqual(2, square.children[0].surface.size.height);
    try std.testing.expectEqual(1, square.children[0].origin.row);
    const narrow = try testFrameCell(&view, alloc, 10, 3, cell);
    try std.testing.expectEqual(0, narrow.children.len);
    try expectTextAt(narrow, 0, 0, "+2");
    try expectTextAt(narrow, 2, 0, "short");

    const clipped = try testFrameCell(&view, alloc, 21, 4, cell);
    try std.testing.expectEqual(0, clipped.children.len);
    try std.testing.expectEqual(2, view.tileImages().len);
    try std.testing.expect(view.tileAt(.{ .row = 0, .col = 18 }) == null);
    try expectTextAt(clipped, 3, 0, "short");
    view.scroll(-1);
    const scrolled = try testFrameCell(&view, alloc, 21, 4, cell);
    try std.testing.expectEqual(2, scrolled.children.len);
    view.scroll(1);
    const restored = try testFrameCell(&view, alloc, 21, 4, cell);
    try std.testing.expectEqual(0, restored.children.len);
    try std.testing.expectEqualDeep(clipped.buffer, restored.buffer);
}

test "tiles past the room show whole tiles and a +N in the row beside them" {
    var document: viewport.Sized(512, true) = .{};
    try document.append(PendingText.tiles_on ++ PendingText.user_message_on ++ "short\n" ++ PendingText.user_message_off);
    try document.prepare();
    const window = try testWindow();
    defer std.testing.allocator.destroy(window);
    var images: resident.Images = .{};
    for (0..6) |index| images.add(.{ .digest = @splat(@intCast(index + 1)), .media = .{ .format = .png, .width = 4, .height = 3 } });
    images.total = 6;
    try window.append(&.{.{ .key = .{ .position = 1 }, .text = resident.Text.fromDocument(&document), .images = images }});
    var anchor: Feed = .{};
    var none: u8 = 0;
    var view: Self = .{ .window = window, .anchor = &anchor };
    view.present(.{ .caps = .{ .width = .unicode, .depth = .none }, .thumbnails = .{ .userdata = &none, .at = TestThumbnails.at } });
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const frame = try testFrameCell(&view, arena.allocator(), 80, 8, .{ .width = 10, .height = 20 });
    try std.testing.expectEqual(@as(usize, 5), frame.children.len);
    for (frame.children, [_]u16{ 22, 32, 42, 52, 62 }) |tile, col| {
        try std.testing.expectEqual(@as(u16, 1), tile.origin.row);
        try std.testing.expectEqual(col, tile.origin.col);
    }
    try std.testing.expectEqualStrings("+", testCell(frame, 2, 72));
    try std.testing.expectEqualStrings("1", testCell(frame, 2, 73));
    try std.testing.expectEqualStrings(" ", testCell(frame, 2, 71));
}

test "a draw keeps the images whose tiles it showed until the next draw, and a draw without thumbnails keeps none" {
    var document: viewport.Sized(512, true) = .{};
    try document.append(PendingText.tiles_on ++ PendingText.user_message_on ++ "short\n" ++ PendingText.user_message_off);
    try document.prepare();
    const window = try testWindow();
    defer std.testing.allocator.destroy(window);
    var images: resident.Images = .{};
    for (0..6) |index| images.add(.{ .digest = @splat(@intCast(index + 1)), .media = .{ .format = .png, .width = 4, .height = 3 } });
    images.total = 6;
    try window.append(&.{.{ .key = .{ .position = 1 }, .text = resident.Text.fromDocument(&document), .images = images }});
    var anchor: Feed = .{};
    var none: u8 = 0;
    var view: Self = .{ .window = window, .anchor = &anchor };
    view.present(.{ .caps = .{ .width = .unicode, .depth = .none }, .thumbnails = .{ .userdata = &none, .at = TestThumbnails.at } });
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    _ = try testFrameCell(&view, arena.allocator(), 80, 8, .{ .width = 10, .height = 20 });
    const kept = view.tileImages();
    try std.testing.expectEqual(@as(usize, 5), kept.len);
    for (kept, 1..6) |image, digest| try std.testing.expectEqual(@as(u8, @intCast(digest)), image.digest[0]);

    view.present(.{ .caps = .{ .width = .unicode, .depth = .none } });
    try std.testing.expectEqual(@as(usize, 5), view.tileImages().len);
    _ = try testFrameCell(&view, arena.allocator(), 80, 8, .{ .width = 10, .height = 20 });
    try std.testing.expectEqual(@as(usize, 0), view.tileImages().len);
}

const TileClicks = struct {
    count: usize = 0,
    first: u8 = 0,
    at: usize = 0,
    total: usize = 0,
    fn open(raw: *anyopaque, _: *vxfw.EventContext, opened: Opened) !void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.count += 1;
        self.first = opened.digest[0];
        self.at = opened.at;
        self.total = opened.count;
    }
    fn handler(self: *@This()) Handler {
        return .{ .userdata = self, .on_image = open, .on_notice = RetryClicks.notice, .on_scroll = RetryClicks.scroll };
    }
};

test "a click on a drawn tile opens its image once, on release on the same cell, and a drag or a miss opens nothing" {
    var document: viewport.Sized(512, true) = .{};
    try document.append(PendingText.tiles_on ++ PendingText.user_message_on ++ "short\n" ++ PendingText.user_message_off);
    try document.prepare();
    const window = try testWindow();
    defer std.testing.allocator.destroy(window);
    var images: resident.Images = .{};
    for (0..6) |index| images.add(.{ .digest = @splat(@intCast(index + 1)), .media = .{ .format = .png, .width = 4, .height = 3 } });
    images.total = 6;
    try window.append(&.{.{ .key = .{ .position = 1 }, .text = resident.Text.fromDocument(&document), .images = images }});
    var anchor: Feed = .{};
    var clicks: TileClicks = .{};
    var view: Self = .{ .window = window, .anchor = &anchor, .handler = clicks.handler() };
    var none: u8 = 0;
    view.present(.{ .caps = .{ .width = .unicode, .depth = .none }, .thumbnails = .{ .userdata = &none, .at = TestThumbnails.at } });
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    _ = try testFrameCell(&view, arena.allocator(), 80, 8, .{ .width = 10, .height = 20 });
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = std.testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(std.testing.allocator);

    const miss = Cell{ .row = 2, .col = 72 };
    try retryMouse(&view, &ctx, .{ .row = 2, .col = 45 }, .motion);
    try std.testing.expect(view.hover.pointing);
    try retryMouse(&view, &ctx, miss, .motion);
    try std.testing.expect(!view.hover.pointing);
    try retryMouse(&view, &ctx, .{ .row = 2, .col = 45 }, .press);
    _ = try testFrameCell(&view, arena.allocator(), 80, 8, .{ .width = 10, .height = 20 });
    try retryMouse(&view, &ctx, .{ .row = 2, .col = 45 }, .release);
    try std.testing.expectEqual(@as(usize, 1), clicks.count);
    try std.testing.expectEqual(@as(u8, 3), clicks.first);
    try std.testing.expectEqual(@as(usize, 2), clicks.at);
    try std.testing.expectEqual(@as(usize, 6), clicks.total);

    try retryMouse(&view, &ctx, .{ .row = 2, .col = 45 }, .press);
    try std.testing.expect(!view.capturePointerLifecycle(&ctx, .{ .row = 0, .col = 0, .button = .wheel_down, .type = .press, .mods = .{} }));
    try retryMouse(&view, &ctx, .{ .row = 2, .col = 45 }, .release);
    try std.testing.expectEqual(@as(usize, 1), clicks.count);

    try retryMouse(&view, &ctx, .{ .row = 2, .col = 23 }, .press);
    try retryMouse(&view, &ctx, .{ .row = 2, .col = 34 }, .drag);
    try retryMouse(&view, &ctx, .{ .row = 2, .col = 34 }, .release);
    try retryMouse(&view, &ctx, .{ .row = 2, .col = 23 }, .press);
    try retryMouse(&view, &ctx, .{ .row = 2, .col = 34 }, .release);
    try std.testing.expectEqual(@as(usize, 1), clicks.count);

    try retryMouse(&view, &ctx, miss, .press);
    try retryMouse(&view, &ctx, miss, .release);
    try std.testing.expectEqual(@as(usize, 1), clicks.count);

    const cell = Cell{ .row = 2, .col = 45 };
    try retryMouse(&view, &ctx, cell, .press);
    window.trim(1, 0);
    images.shown[2].digest = @splat(42);
    try window.append(&.{.{ .key = .{ .position = 2 }, .text = resident.Text.fromDocument(&document), .images = images }});
    _ = try testFrameCell(&view, arena.allocator(), 80, 8, .{ .width = 10, .height = 20 });
    try retryMouse(&view, &ctx, cell, .release);
    try std.testing.expectEqual(@as(usize, 1), clicks.count);

    try retryMouse(&view, &ctx, cell, .press);
    window.trim(1, 0);
    _ = try testFrameCell(&view, arena.allocator(), 80, 8, .{ .width = 10, .height = 20 });
    try retryMouse(&view, &ctx, cell, .release);
    try std.testing.expectEqual(@as(usize, 1), clicks.count);
}

const FirstThumbnailOnly = struct {
    fn at(_: *anyopaque, digest: [32]u8) ?vaxis.Image {
        return if (digest[0] == 1) vaxis.Image.init(7, 4, 3) else null;
    }
};

const SlotLabel = struct { col: u16, number: u8 };

const SlotCase = struct {
    listed: []const resident.Image,
    total: u32,
    tiles: []const u16 = &.{},
    labels: []const SlotLabel = &.{},
    kept: usize,
};

fn expectTextAt(surface: vxfw.Surface, row: usize, col: usize, text: []const u8) !void {
    for (text, 0..) |byte, index| try std.testing.expectEqualStrings(&[_]u8{byte}, testCell(surface, row, col + index));
}

test "a history slot shows its tile, or its [Image N] label where no thumbnail is known, and only a tile opens" {
    const cases = [_]SlotCase{
        .{ .listed = &.{.{ .digest = @splat(1), .media = .{ .format = .png, .width = 4, .height = 3 } }}, .total = 1, .tiles = &.{22}, .kept = 1 },
        .{ .listed = &.{.{ .digest = @splat(2), .media = .{ .format = .jpeg, .width = 4, .height = 3 } }}, .total = 1, .labels = &.{.{ .col = 22, .number = 1 }}, .kept = 1 },
        .{ .listed = &.{.{ .digest = @splat(2), .media = .{ .format = .png, .width = 4, .height = 3 } }}, .total = 1, .labels = &.{.{ .col = 22, .number = 1 }}, .kept = 1 },
        .{
            .listed = &.{
                .{ .digest = @splat(1), .media = .{ .format = .png, .width = 4, .height = 3 } },
                .{ .digest = @splat(2), .media = .{ .format = .jpeg, .width = 4, .height = 3 } },
            },
            .total = 2,
            .tiles = &.{22},
            .labels = &.{.{ .col = 32, .number = 2 }},
            .kept = 2,
        },
        .{ .listed = &.{}, .total = 3, .labels = &.{ .{ .col = 22, .number = 1 }, .{ .col = 33, .number = 2 }, .{ .col = 44, .number = 3 } }, .kept = 0 },
        .{ .listed = &.{}, .total = 0, .labels = &.{.{ .col = 22, .number = 1 }}, .kept = 0 },
    };
    for (cases) |case| {
        var document: viewport.Sized(512, true) = .{};
        try document.append(PendingText.tiles_on ++ PendingText.user_message_on ++ "short\n" ++ PendingText.user_message_off);
        try document.prepare();
        const window = try testWindow();
        defer std.testing.allocator.destroy(window);
        var images: resident.Images = .{};
        for (case.listed) |image| images.add(image);
        images.total = case.total;
        try window.append(&.{.{ .key = .{ .position = 1 }, .text = resident.Text.fromDocument(&document), .images = images }});
        var anchor: Feed = .{};
        var none: u8 = 0;
        var view: Self = .{ .window = window, .anchor = &anchor };
        view.present(.{ .caps = .{ .width = .unicode, .depth = .none }, .thumbnails = .{ .userdata = &none, .at = FirstThumbnailOnly.at } });
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const frame = try testFrameCell(&view, arena.allocator(), 80, 8, .{ .width = 10, .height = 20 });
        try std.testing.expectEqual(case.tiles.len, frame.children.len);
        for (frame.children, case.tiles) |tile, col| {
            try std.testing.expectEqual(@as(u16, 1), tile.origin.row);
            try std.testing.expectEqual(col, tile.origin.col);
        }
        for (case.labels) |label| {
            var text: [part_text.max_compact_label_bytes]u8 = undefined;
            try expectTextAt(frame, if (case.tiles.len == 0) 3 else 2, label.col, part_text.compactLabel(label.number, &text));
        }
        try std.testing.expectEqual(case.kept, view.tileImages().len);
    }
}

test "an opened tool output draws its tile over the band at its left edge and a click opens it, or its [Image 1] label where no thumbnail is known" {
    var document: viewport.Sized(512, true) = .{};
    try document.append(PendingText.tiles_on ++ "first output line\n");
    try document.prepare();
    const window = try testWindow();
    defer std.testing.allocator.destroy(window);
    var images: resident.Images = .{};
    images.add(.{ .digest = @splat(1), .media = .{ .format = .png, .width = 4, .height = 3 } });
    images.total = 1;
    try window.append(&.{.{ .key = .{ .position = 1 }, .text = resident.Text.fromDocument(&document), .images = images }});
    var anchor: Feed = .{};
    var clicks: TileClicks = .{};
    var none: u8 = 0;
    var view: Self = .{ .window = window, .anchor = &anchor, .handler = clicks.handler() };
    view.present(.{ .caps = .{ .width = .unicode, .depth = .none }, .thumbnails = .{ .userdata = &none, .at = TestThumbnails.at } });
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const frame = try testFrameCell(&view, arena.allocator(), 80, 5, .{ .width = 10, .height = 20 });
    try std.testing.expectEqual(@as(usize, 1), frame.children.len);
    const tile = frame.children[0];
    try std.testing.expectEqual(@as(u16, 0), tile.origin.row);
    try std.testing.expectEqual(@as(u16, 0), tile.origin.col);
    try std.testing.expectEqual(@as(u16, 8), tile.surface.size.width);
    try std.testing.expectEqual(@as(u16, 3), tile.surface.size.height);
    try std.testing.expectEqual(@as(u32, 7), tile.surface.buffer[0].image.?.img_id);

    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = std.testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(std.testing.allocator);
    try retryMouse(&view, &ctx, .{ .row = 1, .col = 2 }, .press);
    try retryMouse(&view, &ctx, .{ .row = 1, .col = 2 }, .release);
    try std.testing.expectEqual(@as(usize, 1), clicks.count);
    try std.testing.expectEqual(@as(u8, 1), clicks.first);
    try std.testing.expectEqual(@as(usize, 0), clicks.at);
    try std.testing.expectEqual(@as(usize, 1), clicks.total);

    var labelled: Self = .{ .window = window, .anchor = &anchor };
    labelled.present(.{ .caps = .{ .width = .unicode, .depth = .none } });
    const label_frame = try testFrameCell(&labelled, arena.allocator(), 80, 5, .{ .width = 10, .height = 20 });
    try std.testing.expectEqual(@as(usize, 0), label_frame.children.len);
    try std.testing.expectEqualStrings("[", testCell(label_frame, 2, 0));
    try std.testing.expectEqualStrings("1", testCell(label_frame, 2, 7));
    try std.testing.expectEqualStrings("]", testCell(label_frame, 2, 8));
}

test "on a mixed row a label opens nothing, and the known tile opens once" {
    var document: viewport.Sized(512, true) = .{};
    try document.append(PendingText.tiles_on ++ PendingText.user_message_on ++ "short\n" ++ PendingText.user_message_off);
    try document.prepare();
    const window = try testWindow();
    defer std.testing.allocator.destroy(window);
    var images: resident.Images = .{};
    images.add(.{ .digest = @splat(1), .media = .{ .format = .png, .width = 4, .height = 3 } });
    images.add(.{ .digest = @splat(2), .media = .{ .format = .jpeg, .width = 4, .height = 3 } });
    images.total = 2;
    try window.append(&.{.{ .key = .{ .position = 1 }, .text = resident.Text.fromDocument(&document), .images = images }});
    var anchor: Feed = .{};
    var clicks: TileClicks = .{};
    var view: Self = .{ .window = window, .anchor = &anchor, .handler = clicks.handler() };
    var none: u8 = 0;
    view.present(.{ .caps = .{ .width = .unicode, .depth = .none }, .thumbnails = .{ .userdata = &none, .at = FirstThumbnailOnly.at } });
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    _ = try testFrameCell(&view, arena.allocator(), 80, 8, .{ .width = 10, .height = 20 });
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = std.testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(std.testing.allocator);

    try retryMouse(&view, &ctx, .{ .row = 2, .col = 35 }, .press);
    try retryMouse(&view, &ctx, .{ .row = 2, .col = 35 }, .release);
    try std.testing.expectEqual(@as(usize, 0), clicks.count);

    try retryMouse(&view, &ctx, .{ .row = 2, .col = 25 }, .press);
    try retryMouse(&view, &ctx, .{ .row = 2, .col = 25 }, .release);
    try std.testing.expectEqual(@as(usize, 1), clicks.count);
    try std.testing.expectEqual(@as(u8, 1), clicks.first);
    try std.testing.expectEqual(@as(usize, 0), clicks.at);
    try std.testing.expectEqual(@as(usize, 2), clicks.total);
}

test "a drawn tile is a child with no event handler, so a click reaches the feed once" {
    var document: viewport.Sized(512, true) = .{};
    try document.append(PendingText.tiles_on ++ PendingText.user_message_on ++ "short\n" ++ PendingText.user_message_off);
    try document.prepare();
    const window = try testWindow();
    defer std.testing.allocator.destroy(window);
    var images: resident.Images = .{};
    images.add(.{ .digest = @splat(1), .media = .{ .format = .png, .width = 4, .height = 3 } });
    images.total = 1;
    try window.append(&.{.{ .key = .{ .position = 1 }, .text = resident.Text.fromDocument(&document), .images = images }});
    var anchor: Feed = .{};
    var none: u8 = 0;
    var view: Self = .{ .window = window, .anchor = &anchor };
    view.present(.{ .caps = .{ .width = .unicode, .depth = .none }, .thumbnails = .{ .userdata = &none, .at = TestThumbnails.at } });
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const frame = try testFrameCell(&view, arena.allocator(), 80, 7, .{ .width = 10, .height = 20 });
    try std.testing.expectEqual(@as(usize, 1), frame.children.len);
    const tile_widget = frame.children[0].surface.widget;
    try std.testing.expect(tile_widget.eventHandler == null);
    try std.testing.expect(tile_widget.captureHandler == null);
}

fn activityGap() !void {
    for ([_]u16{ 46, 140 }) |width| for ([_]bool{ false, true }) |colour| for ([_]u8{ 0, 1, 2, 3 }) |kind| {
        const window = try testWindow();
        defer std.testing.allocator.destroy(window);
        if (kind != 3) {
            var document: viewport.Sized(128, true) = .{};
            try document.append(if (kind == 0 or kind == 2) PendingText.user_message_on ++ "hello\n" ++ PendingText.user_message_off else "assistant\n");
            try document.prepare();
            try window.append(&.{.{ .key = .{ .position = 1 }, .text = resident.Text.fromDocument(&document) }});
        }
        const activity: vxfw.Text = .{ .text = "Thinking" };
        var anchor: Feed = .{};
        var view: Self = .{ .window = window, .anchor = &anchor };
        view.present(.{ .caps = .{ .width = .unicode, .depth = if (colour) .direct else .none }, .tail = if (kind == 2) null else activity.widget() });
        const ground: vaxis.Color = if (colour) .{ .rgb = .{ 0x1b, 0x21, 0x36 } } else .default;
        const user_band: vaxis.Color = .{ .rgb = .{ 0x1f, 0x26, 0x3d } };
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const frame = try testFrame(&view, arena.allocator(), width, 8);
        const gap: u32 = if (kind == 0) 1 else 0;
        const end_gap: u32 = if (kind == 0 or kind == 2) 1 else 0;
        try std.testing.expectEqual(end_gap + @as(u32, if (kind == 2) 0 else 1), window.tail_rows);
        if (gap != 0) {
            try std.testing.expectEqual(@as(usize, 1), frame.children.len);
            const row: usize = @intCast(frame.children[0].origin.row - 1);
            const cap = frame.readCell(if (width == 140) 131 else 37, row - 1);
            if (colour) try std.testing.expectEqual(user_band, cap.style.bg) else try std.testing.expect(cap.style.reverse);
            for (0..width) |column| {
                const cell = frame.readCell(column, row);
                try std.testing.expectEqualStrings(" ", cell.char.grapheme);
                try std.testing.expectEqual(ground, cell.style.bg);
                try std.testing.expect(!cell.style.reverse);
            }
        }
        _ = try testFrame(&view, arena.allocator(), width, 2);
    };
}

pub fn testActivityTail() !void {
    try activityScrollRoundTrip();
    try activityGap();
}

pub fn testMessageLayout() !void {
    try viewport.testMessageLayout();
}

test "SUI-112 painted message links open on plain clicks while drags select" {
    const T = @import("TerminalText.zig");
    const Actions = struct {
        count: usize = 0,
        uri: [128]u8 = undefined,
        len: usize = 0,
        clicks: usize = 0,
        fn external(raw: *anyopaque, _: *vxfw.EventContext, uri: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.count += 1;
            @memcpy(self.uri[0..uri.len], uri);
            self.len = uri.len;
        }
        fn click(raw: *anyopaque, ctx: *vxfw.EventContext, _: Action) !void {
            try focus(raw, ctx);
        }
        fn focus(raw: *anyopaque, _: *vxfw.EventContext) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.clicks += 1;
        }
        fn notice(_: *anyopaque, _: *vxfw.EventContext, _: []const u8) !void {}
        fn scroll(_: *anyopaque, _: *vxfw.EventContext, _: bool) !void {}
    };
    const gpa = std.testing.allocator;
    const window = try testWindow();
    defer gpa.destroy(window);
    const url = "https://example.com/path";
    const link = T.link_open ++ url ++ T.link_end ++ "web page" ++ T.link_close;
    const local = T.link_open ++ "file:///tmp/file" ++ T.link_end ++ "local" ++ T.link_close;
    const peer = T.link_open ++ "rui-session:abcdef" ++ T.link_end ++ "peer" ++ T.link_close;
    var document: viewport.Sized(1024, true) = .{};
    try document.append(T.body_on ++ "x " ++ link ++ " " ++ local ++ " " ++ peer ++ T.body_off ++ "\n" ++ T.user_message_on ++ T.body_on ++ link ++ T.body_off ++ T.user_message_off ++ "\n");
    try document.prepare();
    try window.append(&.{.{ .key = .{ .position = 1 }, .text = resident.Text.fromDocument(&document) }});
    var anchor: Feed = .{};
    var actions: Actions = .{};
    var view: Self = .{ .window = window, .anchor = &anchor, .handler = .{ .userdata = &actions, .on_external = Actions.external, .on_action = Actions.click, .on_focus = Actions.focus, .on_notice = Actions.notice, .on_scroll = Actions.scroll } };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = gpa, .cmds = .empty };
    defer {
        for (ctx.cmds.items) |command| if (command == .copy_to_clipboard) {
            gpa.free(command.copy_to_clipboard);
        };
        ctx.cmds.deinit(gpa);
    }
    const frame = try testFrame(&view, arena.allocator(), 60, 5);
    var web: ?Cell = null;
    var adjacent: ?Cell = null;
    var other: ?Cell = null;
    var user: ?Cell = null;
    for (frame.buffer, 0..) |cell, i| {
        const at: Cell = .{ .row = @intCast(i / 60), .col = @intCast(i % 60) };
        if (std.mem.eql(u8, cell.char.grapheme, "x")) adjacent = at;
        if (std.mem.eql(u8, cell.link.uri, url)) {
            if (web == null) web = at else if (at.row != web.?.row) user = at;
        }
        if (std.mem.eql(u8, cell.link.uri, "file:///tmp/file")) other = at;
    }
    const at = web orelse return error.MissingWebLink;
    viewport.measured_lines = 0;
    try retryMouse(&view, &ctx, at, .motion);
    try std.testing.expect(view.hover.pointing);
    try std.testing.expectEqual(vaxis.Mouse.Shape.pointer, ctx.cmds.items[ctx.cmds.items.len - 1].set_mouse_shape);
    try std.testing.expectEqual(@as(usize, 0), viewport.measured_lines);
    for ([_]bool{ false, true }, 1..) |same_cell_motion, opened| {
        try retryMouse(&view, &ctx, at, .press);
        if (same_cell_motion) try retryMouse(&view, &ctx, at, .drag);
        try retryMouse(&view, &ctx, at, .release);
        try std.testing.expectEqual(opened, actions.count);
        try std.testing.expectEqualStrings(url, actions.uri[0..actions.len]);
        try std.testing.expectEqual(@as(usize, 0), clipboardCommands(&ctx));
    }
    try retryMouse(&view, &ctx, at, .press);
    try quoteReport(&view, &ctx, "\x1b[<64;3;1M");
    try retryMouse(&view, &ctx, at, .release);
    try std.testing.expectEqual(@as(usize, 2), actions.count);
    try std.testing.expectEqual(@as(usize, 0), clipboardCommands(&ctx));
    const link_space: Cell = .{ .row = at.row, .col = at.col + 3 };
    for ([_]Cell{ link_space, adjacent orelse return error.MissingAdjacent, other orelse return error.MissingLocal }) |inert| {
        try retryMouse(&view, &ctx, inert, .motion);
        try std.testing.expect(!view.hover.pointing);
        try retryMouse(&view, &ctx, inert, .press);
        try retryMouse(&view, &ctx, inert, .release);
        try std.testing.expectEqual(@as(usize, 2), actions.count);
    }
    const sent = user orelse return error.MissingUser;
    try retryMouse(&view, &ctx, sent, .motion);
    try std.testing.expect(view.hover.pointing);
    try retryMouse(&view, &ctx, sent, .press);
    try retryMouse(&view, &ctx, sent, .release);
    try std.testing.expectEqual(@as(usize, 3), actions.count);
    try std.testing.expectEqualStrings(url, actions.uri[0..actions.len]);
    try std.testing.expect(actions.clicks > 0);
    try retryMouse(&view, &ctx, at, .press);
    try retryMouse(&view, &ctx, .{ .row = at.row, .col = at.col + 1 }, .drag);
    try retryMouse(&view, &ctx, at, .release);
    try std.testing.expectEqual(@as(usize, 3), actions.count);
    var copied: ?[]const u8 = null;
    for (ctx.cmds.items) |command| if (command == .copy_to_clipboard) {
        copied = command.copy_to_clipboard;
    };
    try std.testing.expectEqualStrings("w", copied orelse return error.MissingClipboardCopy);
    try retryMouse(&view, &ctx, at, .press);
    try view.widget().handleEvent(&ctx, .{ .mouse = .{ .row = @intCast(at.row), .col = @intCast(at.col), .button = .left, .mods = .{ .ctrl = true }, .type = .release } });
    try std.testing.expectEqual(@as(usize, 3), actions.count);
    try retryMouse(&view, &ctx, at, .press);
    window.revision += 1;
    try retryMouse(&view, &ctx, at, .motion);
    try std.testing.expect(!view.hover.pointing);
    try std.testing.expectEqual(vaxis.Mouse.Shape.default, ctx.cmds.items[ctx.cmds.items.len - 1].set_mouse_shape);
    try retryMouse(&view, &ctx, at, .release);
    try std.testing.expectEqual(@as(usize, 3), actions.count);
    _ = try testFrame(&view, arena.allocator(), 60, 5);
    try retryMouse(&view, &ctx, at, .press);
    try retryMouse(&view, &ctx, .{ .row = at.row, .col = at.col + 1 }, .release);
    try std.testing.expectEqual(@as(usize, 3), actions.count);
    try retryMouse(&view, &ctx, at, .press);
    _ = try testFrame(&view, arena.allocator(), 59, 5);
    try retryMouse(&view, &ctx, at, .release);
    try std.testing.expectEqual(@as(usize, 3), actions.count);
    try retryMouse(&view, &ctx, at, .motion);
    try std.testing.expect(view.hover.pointing);
    _ = try testFrame(&view, arena.allocator(), 59, 6);
    try retryMouse(&view, &ctx, at, .motion);
    try std.testing.expect(!view.hover.pointing);
    try wideWrappedLinks();
    try decoratedRows();
}

test "SUI-112 FeedView long web and file links survive wrapping reflow and scrolling" {
    const T = @import("TerminalText.zig");
    const path = "dir/" ++ @as([180]u8, @splat('a')) ++ "%20name.X";
    const web = "https://example.com/" ++ path;
    const file = "file:///tmp/" ++ path;
    const Actions = struct {
        count: usize = 0,
        fn open(raw: *anyopaque, _: *vxfw.EventContext, uri: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try std.testing.expectEqualStrings(web, uri);
            self.count += 1;
        }
        fn notice(_: *anyopaque, _: *vxfw.EventContext, _: []const u8) !void {}
        fn scroll(_: *anyopaque, _: *vxfw.EventContext, _: bool) !void {}
    };
    const gpa = std.testing.allocator;
    inline for (.{ web, file }) |uri| for ([_]bool{ false, true }) |bare| {
        const window = try testWindow();
        defer gpa.destroy(window);
        var document: viewport.Sized(1024, true) = .{};
        const label = @as([103]u8, @splat('L')) ++ "Z";
        const visible_text: []const u8 = if (bare) uri else label;
        const last_glyph = visible_text[visible_text.len - 1 ..];
        var output = std.Io.Writer.Allocating.init(gpa);
        defer output.deinit();
        var renderer: @import("AnswerRenderer.zig") = .{ .out = &output.writer, .destination = .{ .viewport = .unicode } };
        try renderer.feed(if (bare) uri else "[" ++ label ++ "](" ++ uri ++ ")");
        try renderer.finish();
        try document.append(T.body_on);
        try document.append(output.written());
        try document.append(T.body_off ++ "\n");
        try document.prepare();
        try window.append(&.{.{ .key = .{ .position = 1 }, .text = resident.Text.fromDocument(&document) }});
        var anchor: Feed = .{};
        var actions: Actions = .{};
        var view: Self = .{ .window = window, .anchor = &anchor, .handler = .{ .userdata = &actions, .on_external = Actions.open, .on_notice = Actions.notice, .on_scroll = Actions.scroll } };
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = gpa, .cmds = .empty };
        defer ctx.cmds.deinit(gpa);
        const actionable = comptime std.mem.eql(u8, uri, web);
        for ([_]u16{ 17, 11, 11 }, 0..) |width, pass| {
            if (pass == 2) view.scroll(-2);
            const frame = try testFrame(&view, arena.allocator(), width, 4);
            var saw_end = false;
            var rows: usize = 0;
            for (0..frame.size.height) |row| {
                var linked = false;
                for (0..width) |col| {
                    const cell = frame.readCell(col, row);
                    const glyph = cell.char.grapheme;
                    if (std.mem.eql(u8, glyph, " ")) continue;
                    if (std.mem.eql(u8, glyph, last_glyph)) saw_end = true;
                    linked = true;
                    errdefer std.debug.print("bare={} pass={} row={} col={} glyph={s}\n", .{ bare, pass, row, col, glyph });
                    try std.testing.expectEqualStrings(uri, cell.link.uri);
                    const at: Cell = .{ .row = @intCast(row), .col = @intCast(col) };
                    try retryMouse(&view, &ctx, at, .motion);
                    try std.testing.expectEqual(actionable, view.hover.pointing);
                    const before = actions.count;
                    try retryMouse(&view, &ctx, at, .press);
                    try retryMouse(&view, &ctx, at, .release);
                    view.reveal = .{};
                    try std.testing.expectEqual(before + @intFromBool(actionable), actions.count);
                }
                rows += @intFromBool(linked);
            }
            try std.testing.expect(rows >= 2);
            try std.testing.expectEqual(pass != 2, saw_end);
        }
    };
}

fn wideWrappedLinks() !void {
    const T = @import("TerminalText.zig");
    const Actions = struct {
        count: usize = 0,
        fn open(raw: *anyopaque, _: *vxfw.EventContext, uri: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try std.testing.expectEqualStrings("https://example.com/wide", uri);
            self.count += 1;
        }
        fn notice(_: *anyopaque, _: *vxfw.EventContext, _: []const u8) !void {}
        fn scroll(_: *anyopaque, _: *vxfw.EventContext, _: bool) !void {}
    };
    const gpa = std.testing.allocator;
    const window = try testWindow();
    defer gpa.destroy(window);
    var document: viewport.Sized(512, true) = .{};
    try document.append(T.body_on ++ T.link_open ++ "https://example.com/wide" ++ T.link_end ++ "界界界界界" ++ T.link_close ++ T.body_off ++ "\n");
    try document.prepare();
    try window.append(&.{.{ .key = .{ .position = 1 }, .text = resident.Text.fromDocument(&document) }});
    var anchor: Feed = .{};
    var actions: Actions = .{};
    var view: Self = .{ .window = window, .anchor = &anchor, .handler = .{ .userdata = &actions, .on_external = Actions.open, .on_notice = Actions.notice, .on_scroll = Actions.scroll } };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = gpa, .cmds = .empty };
    defer ctx.cmds.deinit(gpa);
    const frame = try testFrame(&view, arena.allocator(), 6, 6);
    var first_row: ?usize = null;
    var wrapped = false;
    for (frame.buffer, 0..) |cell, i| {
        if (!std.mem.eql(u8, cell.link.uri, "https://example.com/wide")) continue;
        const row = i / 6;
        if (first_row == null) first_row = row else if (row != first_row.?) wrapped = true;
        const col = i % 6;
        for (0..cell.char.width) |column| {
            const at: Cell = .{ .row = @intCast(row), .col = @intCast(col + column) };
            const before = actions.count;
            try retryMouse(&view, &ctx, at, .motion);
            const pointed = view.hover.pointing;
            try retryMouse(&view, &ctx, at, .press);
            try retryMouse(&view, &ctx, at, .release);
            try std.testing.expectEqual(before + 1, actions.count);
            try std.testing.expectEqual(actions.count != before, pointed);
        }
    }
    try std.testing.expect(wrapped);
    try std.testing.expect(actions.count >= 5);

    const glyph = "👩‍💻";
    const uri = "https://example.com/wide";
    var grid: viewport.Sized(512, true) = .{};
    try grid.append(comptime T.body_on ++ T.TableMark.right.code() ++ T.link_open ++ uri ++ T.link_end ++ glyph ++ T.link_close ++ "!" ++ T.TableMark.row.code() ++ glyph ++ T.body_off ++ "\n");
    try grid.prepare();
    try window.replace(.{ .position = 1 }, resident.Text.fromDocument(&grid));
    for ([_]viewport.Layout{
        .{ .width = 1, .method = .unicode },
        .{ .width = 3, .method = .wcwidth },
        .{ .width = 8, .method = .unicode },
        .{ .width = 1, .method = .wcwidth },
    }) |shape| {
        const width = shape.width;
        view.present(.{ .caps = .{ .width = shape.method } });
        const shown = try testFrame(&view, arena.allocator(), width, 8);
        const visible = if (width < vaxis.gwidth.gwidth(glyph, shape.method)) "�" else glyph;
        var found: usize = 0;
        for (shown.buffer, 0..) |cell, i| {
            if (!std.mem.eql(u8, cell.char.grapheme, visible)) continue;
            const at: Cell = .{ .row = @intCast(i / width), .col = @intCast(i % width) };
            const spot = view.resolved((try view.spotAt(gpa, at)).?).?;
            const copied = (try selecting.copy(gpa, &window.document, .of(spot, spot))).text.bytes;
            defer gpa.free(copied);
            try std.testing.expectEqualStrings(glyph, copied);
            const linked = found == 0;
            if (width == 3) {
                try std.testing.expectEqual(if (linked) @as(i32, 1) else 2, at.col);
                if (linked) try std.testing.expectEqualStrings("!", shown.buffer[i + 1].char.grapheme);
            }
            try std.testing.expectEqual(linked, cell.style.bold);
            try std.testing.expectEqualStrings(if (linked) uri else "", cell.link.uri);
            const before = actions.count;
            try retryMouse(&view, &ctx, at, .press);
            try retryMouse(&view, &ctx, at, .release);
            try std.testing.expectEqual(before + @intFromBool(linked), actions.count);
            found += 1;
        }
        try std.testing.expectEqual(@as(usize, 2), found);
    }
}

fn decoratedRows() !void {
    const T = @import("TerminalText.zig");
    const Actions = struct {
        count: usize = 0,
        fn open(raw: *anyopaque, _: *vxfw.EventContext, _: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.count += 1;
        }
        fn notice(_: *anyopaque, _: *vxfw.EventContext, _: []const u8) !void {}
        fn scroll(_: *anyopaque, _: *vxfw.EventContext, _: bool) !void {}
    };
    const gpa = std.testing.allocator;
    const window = try testWindow();
    defer gpa.destroy(window);
    var user: viewport.Sized(256, true) = .{};
    try user.append(T.user_message_on ++ "original\n" ++ T.user_message_off);
    try user.prepare();
    var assistant: viewport.Sized(256, true) = .{};
    try assistant.append(T.body_on ++ T.link_open ++ "https://example.com" ++ T.link_end ++ "linked words" ++ T.link_close ++ T.body_off ++ "\n");
    try assistant.prepare();
    try window.append(&.{
        .{ .key = .{ .position = 1 }, .text = resident.Text.fromDocument(&user), .message_key = @splat('A') },
        .{ .key = .{ .position = 2 }, .text = resident.Text.fromDocument(&assistant) },
    });
    var anchor: Feed = .{};
    var actions: Actions = .{};
    var view: Self = .{ .window = window, .anchor = &anchor, .handler = .{ .userdata = &actions, .on_external = Actions.open, .on_notice = Actions.notice, .on_scroll = Actions.scroll } };
    view.present(.{ .caps = .{ .width = .unicode }, .message_note = .{ .key = @splat('A'), .say = .quiet("Not confirmed") } });
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = gpa, .cmds = .empty };
    defer ctx.cmds.deinit(gpa);
    const frame = try testFrame(&view, arena.allocator(), 30, 10);
    var note_row: ?usize = null;
    var link_row: ?usize = null;
    for (frame.buffer, 0..) |cell, i| {
        if (std.mem.eql(u8, cell.char.grapheme, "N")) note_row = i / 30;
        if (std.mem.eql(u8, cell.link.uri, "https://example.com")) link_row = i / 30;
    }
    const note = note_row orelse return error.MissingNote;
    const link = link_row orelse return error.MissingWebLink;
    try std.testing.expect(note + 1 < link);
    try std.testing.expectEqualStrings(" ", frame.readCell(29, link).char.grapheme);
    for (0..30) |col| {
        for ([_]usize{ note, note + 1 }) |row| {
            if (row >= link) continue;
            const at: Cell = .{ .row = @intCast(row), .col = @intCast(col) };
            try retryMouse(&view, &ctx, at, .press);
            try retryMouse(&view, &ctx, at, .release);
            try std.testing.expectEqual(@as(usize, 0), actions.count);
        }
    }
    const padding: Cell = .{ .row = @intCast(link), .col = 29 };
    try retryMouse(&view, &ctx, padding, .press);
    try retryMouse(&view, &ctx, padding, .release);
    try std.testing.expectEqual(@as(usize, 0), actions.count);
}

const SelectionWitness = struct {
    const Point = struct { x: u16, y: u16 };
    const Expectation = struct {
        from: Point,
        to: Point,
        text: []const u8,
        draft: []const u8,
        highlight: []const []const u8,
        scroll: i32 = 0,
        reverse_highlight: ?[]const []const u8 = null,
        via: []const Point = &.{},
    };

    fn report(view: *Self, ctx: *vxfw.EventContext, code: u8, point: Point, end: u8) !void {
        var bytes: [48]u8 = undefined;
        try quoteReport(view, ctx, try std.fmt.bufPrint(&bytes, "\x1b[<{d};{d};{d}{c}", .{ code, point.x + 1, point.y + 1, end }));
    }

    fn check(bytes: []const u8, width: u16, expected: Expectation) !void {
        const gpa = std.testing.allocator;
        const window = try testWindow();
        defer gpa.destroy(window);
        defer window.deinit();
        try appendQuoteTestRow(window, 1, bytes);
        try checkWindow(window, .end, width, @intCast(expected.highlight.len + 1), expected);
    }

    fn checkWindow(window: *Window, at: Feed.Anchor, width: u16, height: u16, expected: Expectation) !void {
        const gpa = std.testing.allocator;
        const input = try gpa.create(SessionInput);
        defer gpa.destroy(input);
        var anchor: Feed = .{ .anchor = at };
        var fixture: QuoteFixture = .{ .input = input };
        var view: Self = .{ .window = window, .anchor = &anchor, .handler = fixture.handler() };
        view.present(.{ .caps = .{ .width = .unicode } });
        for ([_]bool{ true, false }) |reverse| for ([_]bool{ true, false }) |quote| {
            errdefer std.debug.print("width={d} reverse={} quote={}\n", .{ width, reverse, quote });
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const alloc = arena.allocator();
            var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = alloc, .cmds = .empty };
            input.init();
            anchor = .{ .anchor = at };
            var initial = try testFrame(&view, alloc, width, height);
            if (reverse and expected.scroll != 0) {
                view.scroll(expected.scroll);
                _ = try testFrame(&view, alloc, width, height);
            }
            const start = if (reverse) expected.to else expected.from;
            const end = if (reverse) expected.from else expected.to;
            try report(&view, &ctx, if (quote) 8 else 0, start, 'M');
            for (expected.via) |point| {
                try report(&view, &ctx, 32, point, 'M');
                _ = try testFrame(&view, alloc, width, height);
            }
            try report(&view, &ctx, 32, end, 'M');
            if (expected.scroll != 0) {
                _ = try testFrame(&view, alloc, width, height);
                if (reverse) anchor.apply(.{ .pin = at.at }) else view.scroll(expected.scroll);
                var baseline = view;
                baseline.selection = null;
                initial = try testFrame(&baseline, alloc, width, height);
                if (expected.scroll < 0) {
                    _ = try testFrame(&view, alloc, width, height);
                    try report(&view, &ctx, 32, end, 'M');
                }
            }
            const held = try testFrame(&view, alloc, width, height);
            const masks = if (reverse) expected.reverse_highlight orelse expected.highlight else expected.highlight;
            for (masks, 0..) |mask, y| {
                const actual = try alloc.alloc(u8, width);
                for (actual, 0..) |*char, x| {
                    const index = y * width + x;
                    char.* = if (initial.buffer[index].style.reverse != held.buffer[index].style.reverse) '#' else '.';
                }
                try std.testing.expectEqualStrings(mask, std.mem.trimEnd(u8, actual, "."));
            }
            try report(&view, &ctx, 0, end, 'm');
            try std.testing.expectEqualStrings(if (quote) expected.draft else "", input.composition().bytes);
            try std.testing.expectEqual(@as(usize, @intFromBool(!quote and expected.text.len != 0)), clipboardCommands(&ctx));
            for (ctx.cmds.items) |command| if (command == .copy_to_clipboard) try std.testing.expectEqualStrings(expected.text, command.copy_to_clipboard);
        };
    }
};

test "FeedView semantic selection follows a line end across padding and back into text" {
    const bytes = "\x1b[1mshort line\x1b[0m\n\nnext\n";
    for ([_]u16{ 10, 16, 84 }) |width| {
        const full: [84]u8 = @splat('#');
        const start: SelectionWitness.Point = .{ .x = 0, .y = 0 };
        for ([_]SelectionWitness.Expectation{
            .{ .from = start, .to = .{ .x = 5, .y = 0 }, .text = "short ", .draft = "> short \n", .highlight = &.{ "######", "", "" } },
            .{ .from = start, .to = .{ .x = 7, .y = 1 }, .text = "short line", .draft = "> short line\n", .highlight = &.{ "##########", "", "" } },
            .{ .from = start, .via = &.{ .{ .x = width - 1, .y = 0 }, .{ .x = 7, .y = 1 } }, .to = .{ .x = 8, .y = 0 }, .text = "short lin", .draft = "> short lin\n", .highlight = &.{ "#########", "", "" } },
            .{ .from = start, .to = .{ .x = width - 1, .y = 0 }, .text = "short line", .draft = "> short line\n", .highlight = &.{ "##########", "", "" } },
            .{ .from = start, .to = .{ .x = 1, .y = 2 }, .text = "short line\n\nne", .draft = "> short line\n>\n> ne\n", .highlight = &.{ "##########", full[0..width], "##" } },
        }) |expected| try SelectionWitness.check(bytes, width, expected);
    }
}

test "FeedView semantic selection keeps authored spaces and tab spans across soft and hard breaks" {
    try SelectionWitness.check("  one twofold\n", 10, .{
        .from = .{ .x = 1, .y = 0 },
        .to = .{ .x = 3, .y = 1 },
        .text = " one tw",
        .draft = ">  one tw\n",
        .highlight = &.{ ".#####", "..##" },
    });
    try SelectionWitness.check("a\tb  \n  \n end\n", 16, .{
        .from = .{ .x = 6, .y = 0 },
        .to = .{ .x = 0, .y = 2 },
        .text = " b  \n  \n ",
        .draft = ">  b  \n>   \n>  \n",
        .highlight = &.{ ".###########", "##", "#" },
    });
}

test "FeedView semantic selection joins content only across interior breaks" {
    for ([_]u16{ 16, 46 }) |width| {
        const full: [46]u8 = @splat('#');
        const bytes = "above\n\n  雪e\u{301}\n\n  next\n\nbelow\n";
        try SelectionWitness.check(bytes, width, .{
            .from = .{ .x = 2, .y = 1 },
            .to = .{ .x = 5, .y = 4 },
            .text = "  雪e\u{301}\n\n  next",
            .draft = ">   雪e\u{301}\n>\n>   next\n",
            .highlight = &.{ "", "", "#####", full[0..width], "######", "", "" },
        });
        try SelectionWitness.check(bytes, width, .{
            .from = .{ .x = 0, .y = 4 },
            .to = .{ .x = 6, .y = 5 },
            .text = "  next",
            .draft = ">   next\n",
            .highlight = &.{ "", "", "", "", "######", "", "" },
        });
        try SelectionWitness.check(bytes, width, .{
            .from = .{ .x = 6, .y = 0 },
            .to = .{ .x = 1, .y = 1 },
            .text = "",
            .draft = "",
            .highlight = &.{ "", "", "", "", "", "", "" },
        });
    }
}

test "FeedView semantic selection preserves nested markers, link labels and code in either colour mode" {
    for ([_]bool{ true, false }) |colour| {
        var output = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer output.deinit();
        var renderer: @import("AnswerRenderer.zig") = .{ .out = &output.writer, .destination = .{ .viewport = .unicode }, .colour = colour };
        try renderer.feed("- [docs](https://example.test)\n  - child\n\n```zig\n  hi\n```\n");
        try renderer.finish();
        const full: [18]u8 = @splat('#');
        try SelectionWitness.check(output.written(), full.len, .{
            .from = .{ .x = 0, .y = 0 },
            .to = .{ .x = 8, .y = 4 },
            .text = "- docs\n  - child\n\n  hi",
            .draft = "> - docs\n>   - child\n>\n>   hi\n",
            .highlight = &.{ "######", "#########", &full, "", ".####" },
        });
    }
}

test "FeedView semantic selection follows logical field coordinates and border handles in both directions" {
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var renderer: @import("AnswerRenderer.zig") = .{ .out = &output.writer, .destination = .{ .viewport = .unicode } };
    try renderer.feed("| L | M | R |\n|---|---|---|\n| AA | BB | CC |\n| DD | | EE |\n");
    try renderer.finish();
    const all = ".######.######.######";
    const middle = "........######";
    const right = "........######.######";
    const text = output.written();
    for ([_]SelectionWitness.Expectation{
        .{ .from = .{ .x = 9, .y = 3 }, .to = .{ .x = 10, .y = 3 }, .highlight = &.{ "", "", "", ".........##", "", "", "" }, .text = "BB", .draft = "> BB\n" },
        .{ .from = .{ .x = 9, .y = 3 }, .to = .{ .x = 12, .y = 5 }, .highlight = &.{ "", "", "", middle, "", middle, "" }, .text = "BB\n", .draft = "> | BB |\n> |  |\n" },
        .{ .from = .{ .x = 2, .y = 3 }, .to = .{ .x = 16, .y = 3 }, .highlight = &.{ "", "", "", all, "", "", "" }, .text = "AA\tBB\tCC", .draft = "> | AA | BB | CC |\n" },
        .{ .from = .{ .x = 16, .y = 3 }, .to = .{ .x = 10, .y = 5 }, .highlight = &.{ "", "", "", right, "", right, "" }, .text = "BB\tCC\n\tEE", .draft = "> | BB | CC |\n> |  | EE |\n" },
        .{ .from = .{ .x = 0, .y = 3 }, .to = .{ .x = 0, .y = 5 }, .highlight = &.{ "", "", "", all, "", all, "" }, .text = "AA\tBB\tCC\nDD\t\tEE", .draft = "> | AA | BB | CC |\n> | DD |  | EE |\n" },
        .{ .from = .{ .x = 9, .y = 0 }, .to = .{ .x = 16, .y = 0 }, .highlight = &.{ "", right, "", right, "", right, "" }, .text = "M\tR\nBB\tCC\n\tEE", .draft = "> | M | R |\n> | --- | --- |\n> | BB | CC |\n> |  | EE |\n" },
        .{ .from = .{ .x = 2, .y = 1 }, .to = .{ .x = 10, .y = 5 }, .highlight = &.{ "", ".######.######", "", ".######.######", "", ".######.######", "" }, .text = "L\tM\nAA\tBB\nDD\t", .draft = "> | L | M |\n> | --- | --- |\n> | AA | BB |\n> | DD |  |\n" },
    }) |expected| try SelectionWitness.check(text, 22, expected);
}

test "FeedView semantic selection keeps ragged trailing cells, escaped values and wrapped labels" {
    const T = @import("TerminalText.zig");
    const col = comptime T.TableMark.left.code();
    const row = comptime T.TableMark.row.code();
    const text = col ++ "A" ++ col ++ "B" ++ row ++ T.link_open ++ "https://example.test" ++ T.link_end ++ "a|b\\cd" ++ T.link_close ++ col ++ "雪" ++ row ++ "x\n";
    const full = ".######.####";
    try SelectionWitness.check(text, 13, .{
        .from = .{ .x = 2, .y = 1 },
        .to = .{ .x = 9, .y = 6 },
        .text = "A\tB\na|b\\cd\t雪\nx\t",
        .draft = "> | A | B |\n> | --- | --- |\n> | a\\|b\\\\cd | 雪 |\n> | x |  |\n",
        .highlight = &.{ "", full, "", full, full, "", full, "" },
    });
    try SelectionWitness.check(text, 13, .{
        .from = .{ .x = 3, .y = 3 },
        .to = .{ .x = 2, .y = 4 },
        .text = "|b\\c",
        .draft = "> |b\\c\n",
        .highlight = &.{ "", "", "", "...###", "..#", "", "", "" },
    });
}

test "FeedView semantic selection keeps empty single-column rows and trailing gaps in mixed content" {
    const T = @import("TerminalText.zig");
    const col = comptime T.TableMark.left.code();
    const row = comptime T.TableMark.row.code();
    try SelectionWitness.check(col ++ "A" ++ row ++ row ++ "\n", 9, .{
        .from = .{ .x = 1, .y = 3 },
        .to = .{ .x = 5, .y = 5 },
        .text = "\n",
        .draft = "> |  |\n> |  |\n",
        .highlight = &.{ "", "", "", ".#######", "", ".#######", "" },
    });
    try SelectionWitness.check(col ++ "A" ++ col ++ "B" ++ row ++ col ++ T.link_open ++ "https://example.test" ++ T.link_end ++ "label" ++ T.link_close ++ "\npost\n", 17, .{
        .from = .{ .x = 2, .y = 3 },
        .to = .{ .x = 0, .y = 5 },
        .text = "\tlabel\np",
        .draft = "> \tlabel\n> p\n",
        .highlight = &.{ "", "", "", "........#####", "", "#" },
    });
    for ([_][]const u8{ col, "" }) |tail| {
        const text = try std.mem.concat(std.testing.allocator, u8, &.{ "pre\n", col, "A", col, "B", row, "x", tail, "\npost\n" });
        defer std.testing.allocator.free(text);
        try SelectionWitness.check(text, 13, .{
            .from = .{ .x = 0, .y = 0 },
            .to = .{ .x = 12, .y = 5 },
            .text = "pre\nA\tB\nx\t",
            .draft = "> pre\n> | A | B |\n> | --- | --- |\n> | x |  |\n",
            .highlight = &.{ "###", "", "..#.....#", "", "..#", "", "" },
        });
    }
}

test "FeedView semantic selection crosses tables in document order including partial cells" {
    const T = @import("TerminalText.zig");
    const col = comptime T.TableMark.left.code();
    const row = comptime T.TableMark.row.code();
    const text = "pre\n" ++ col ++ "A" ++ col ++ "B" ++ row ++ "12" ++ col ++ "34\npost\n";
    try SelectionWitness.check(text, 13, .{
        .from = .{ .x = 1, .y = 0 },
        .to = .{ .x = 2, .y = 6 },
        .text = "re\nA\tB\n12\t34\npos",
        .draft = "> re\n> | A | B |\n> | --- | --- |\n> | 12 | 34 |\n> pos\n",
        .highlight = &.{ ".##", "", "..#.....#", "", "..##....##", "", "###" },
    });
    try SelectionWitness.check(text, 13, .{
        .from = .{ .x = 3, .y = 4 },
        .to = .{ .x = 0, .y = 6 },
        .text = "2\t34\np",
        .draft = "> 2\t34\n> p\n",
        .highlight = &.{ "", "", "", "", "...#....##", "", "#" },
    });
}

test "FeedView a table above a backfilled pin keeps its drawn selection coordinates" {
    const T = @import("TerminalText.zig");
    const col = comptime T.TableMark.left.code();
    const row = comptime T.TableMark.row.code();
    const window = try testWindow();
    defer std.testing.allocator.destroy(window);
    defer window.deinit();
    try appendQuoteTestRow(window, 10, col ++ "L" ++ col ++ "R" ++ row ++ "aa" ++ col ++ "bb" ++ row ++ "cc" ++ col ++ "dd\n");
    try appendQuoteTestRow(window, 20, "last\n");
    try SelectionWitness.checkWindow(window, .{ .at = .{ .key = .{ .position = 20 } } }, 15, 9, .{
        .from = .{ .x = 9, .y = 2 },
        .to = .{ .x = 10, .y = 4 },
        .text = "bb\ndd",
        .draft = "> | bb |\n> | dd |\n",
        .highlight = &.{ "", "", "........######", "", "........######", "", "", "", "" },
    });
}

test "FeedView samples copy and quote presses only on a current frame" {
    const t = std.testing;
    const key: resident.Key = .{ .position = 2 };
    for ([_]bool{ false, true }) |scrolled| {
        const window = try testWindow();
        defer t.allocator.destroy(window);
        defer window.deinit();
        try window.append(&.{.{ .key = key, .text = .{ .bytes = "earlier\nvisible\n" } }});
        const input = try t.allocator.create(SessionInput);
        defer t.allocator.destroy(input);
        input.init();
        var anchor: Feed = .{};
        var fixture: QuoteFixture = .{ .input = input };
        var view: Self = .{ .window = window, .anchor = &anchor, .handler = fixture.handler() };
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        try expectTextAt(try testFrame(&view, alloc, 16, 1), 0, 0, "visible");
        if (scrolled) view.scroll(-1) else try window.replace(key, .{ .bytes = "changed\n" });
        const expected = if (scrolled) "earlier" else "changed";
        for ([_]bool{ false, true }) |fresh| {
            if (fresh) try expectTextAt(try testFrame(&view, alloc, 16, 1), 0, 0, expected);
            var ctx: vxfw.EventContext = .{ .io = t.io, .alloc = alloc, .cmds = .empty };
            try quoteReport(&view, &ctx, "\x1b[<0;1;1M");
            const held = view.selectionHeld();
            try quoteReport(&view, &ctx, "\x1b[<32;7;1M");
            try quoteReport(&view, &ctx, "\x1b[<0;7;1m");
            try t.expectEqual(@as(usize, @intFromBool(fresh)), clipboardCommands(&ctx));
            try t.expectEqual(fresh, held);
            for (ctx.cmds.items) |command| if (command == .copy_to_clipboard) try t.expectEqualStrings(expected, command.copy_to_clipboard);
            try quoteReport(&view, &ctx, "\x1b[<8;1;1M");
            try quoteReport(&view, &ctx, "\x1b[<40;7;1M");
            try quoteReport(&view, &ctx, "\x1b[<8;7;1m");
            try t.expectEqualStrings(if (!fresh) "" else if (scrolled) "> earlier\n" else "> changed\n", input.composition().bytes);
        }
    }
}

test "FeedView samples a moved endpoint again and keeps only displayed text at a stationary release" {
    const t = std.testing;
    const Case = enum { before_drag, moved_release, stationary_release, replaced, shortened, interior, redrawn };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("case={s}\n", .{@tagName(case)});
        const window = try testWindow();
        defer t.allocator.destroy(window);
        defer window.deinit();
        try window.append(&.{
            .{ .key = .{ .position = 2 }, .text = .{ .bytes = "first\n" }, .tight = true },
            .{ .key = .{ .position = 3 }, .text = .{ .bytes = "middle\n" }, .tight = true },
            .{ .key = .{ .position = 4 }, .text = .{ .bytes = "last\n" }, .tight = true },
        });
        var anchor: Feed = .{};
        var fixture: RetryClicks = .{};
        var view: Self = .{ .window = window, .anchor = &anchor, .handler = fixture.handler() };
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = t.io, .alloc = arena.allocator(), .cmds = .empty };
        const frame = try testFrame(&view, ctx.alloc, 16, 3);
        try expectTextAt(frame, 0, 0, "first");
        try expectTextAt(frame, 1, 0, "middle");
        try expectTextAt(frame, 2, 0, "last");
        try quoteReport(&view, &ctx, if (case == .shortened) "\x1b[<0;4;1M" else "\x1b[<0;1;1M");
        const older: resident.Entry = .{ .key = .{ .position = 1 }, .text = .{ .bytes = "older\n" } };
        if (case == .before_drag) try window.prepend(&.{older});
        try quoteReport(&view, &ctx, if (case == .moved_release) "\x1b[<32;2;3M" else "\x1b[<32;4;3M");
        switch (case) {
            .before_drag => {},
            .moved_release, .stationary_release => try window.prepend(&.{older}),
            .replaced => try window.replace(.{ .position = 4 }, .{ .bytes = "next\n" }),
            .shortened => try window.replace(.{ .position = 2 }, .{ .bytes = "x\n" }),
            .interior, .redrawn => try window.replace(.{ .position = 3 }, .{ .bytes = "edited\n" }),
        }
        if (case == .redrawn) try expectTextAt(try testFrame(&view, ctx.alloc, 16, 3), 1, 0, "edited");
        try quoteReport(&view, &ctx, "\x1b[<0;4;3m");
        const expected: ?[]const u8 = switch (case) {
            .before_drag, .moved_release, .replaced, .shortened, .interior => null,
            .stationary_release => "first\nmiddle\nlast",
            .redrawn => "first\nedited\nlast",
        };
        try t.expectEqual(@as(usize, @intFromBool(expected != null)), clipboardCommands(&ctx));
        for (ctx.cmds.items) |command| if (command == .copy_to_clipboard) try t.expectEqualStrings(expected.?, command.copy_to_clipboard);
    }
}

test "FeedView drag release keeps the highlighted endpoint across a live append until the pointer moves" {
    for ([_]bool{ false, true }) |append| for ([_]bool{ false, true }) |moved| {
        const window = try testWindow();
        defer std.testing.allocator.destroy(window);
        defer window.deinit();
        try window.append(&.{.{ .key = .{ .position = 1 }, .text = .{ .bytes = "first\nsecond\nabcde\n12345\nlast\n" }, .tight = true }});
        var anchor: Feed = .{ .anchor = .end };
        var fixture: RetryClicks = .{};
        var view: Self = .{ .window = window, .anchor = &anchor, .handler = fixture.handler() };
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        _ = try testFrame(&view, ctx.alloc, 10, 5);
        try quoteReport(&view, &ctx, "\x1b[<0;1;3M");
        try quoteReport(&view, &ctx, "\x1b[<32;2;3M");
        if (append) try window.append(&.{.{ .key = .{ .position = 2 }, .text = .{ .bytes = "new\n" }, .tight = true }});
        const held = try testFrame(&view, ctx.alloc, 10, 5);
        const row: usize = if (append) 1 else 2;
        try std.testing.expectEqualStrings("a", testCell(held, row, 0));
        for (held.buffer, 0..) |cell, index| try std.testing.expectEqual(index / 10 == row and index % 10 < 2, cell.style.reverse);
        try quoteReport(&view, &ctx, if (moved) "\x1b[<0;4;3m" else "\x1b[<0;2;3m");
        try std.testing.expectEqual(@as(usize, 1), clipboardCommands(&ctx));
        const expected = if (!moved) "ab" else if (append) "abcde\n1234" else "abcd";
        for (ctx.cmds.items) |command| if (command == .copy_to_clipboard) try std.testing.expectEqualStrings(expected, command.copy_to_clipboard);
    };
}

test "FeedView semantic selection follows a column through scrolling and prepend, and cancels changed tables" {
    const gpa = std.testing.allocator;
    const T = @import("TerminalText.zig");
    const col = comptime T.TableMark.left.code();
    const row = comptime T.TableMark.row.code();
    const grid = col ++ "A" ++ col ++ "B" ++ row ++ "a" ++ col ++ "b" ++ row ++ "c" ++ col ++ "d" ++ row ++ "e" ++ col ++ "f\n";
    const Case = enum { scroll, prepend, edit, evict, resize, unchanged_pointer, moved_pointer };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("case={s}\n", .{@tagName(case)});
        const window = try testWindow();
        defer gpa.destroy(window);
        defer window.deinit();
        try appendQuoteTestRow(window, 20, grid);
        var anchor: Feed = .{};
        var fixture: RetryClicks = .{};
        var view: Self = .{ .window = window, .anchor = &anchor, .handler = fixture.handler() };
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const alloc = arena.allocator();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = alloc, .cmds = .empty };
        _ = try testFrame(&view, alloc, 13, 5);
        view.scroll(-3);
        _ = try testFrame(&view, alloc, 13, 5);
        try quoteReport(&view, &ctx, "\x1b[<0;9;2M");
        try quoteReport(&view, &ctx, "\x1b[<32;9;7M");
        switch (case) {
            .scroll => {
                try quoteReport(&view, &ctx, "\x1b[<65;9;3M");
                view.scroll(1);
            },
            .unchanged_pointer, .moved_pointer => {
                try window.prepend(&.{.{ .key = .{ .position = 10 }, .text = .{ .bytes = "older\n" } }});
                try quoteReport(&view, &ctx, if (case == .unchanged_pointer) "\x1b[<0;9;7m" else "\x1b[<0;3;2m");
                try std.testing.expectEqual(@as(usize, @intFromBool(case == .unchanged_pointer)), clipboardCommands(&ctx));
                for (ctx.cmds.items) |command| if (command == .copy_to_clipboard) try std.testing.expectEqualStrings("b\nd\nf", command.copy_to_clipboard);
                continue;
            },
            .prepend => try window.prepend(&.{.{ .key = .{ .position = 10 }, .text = .{ .bytes = "older\n" } }}),
            .edit => try window.replace(.{ .position = 20 }, .{ .bytes = "other\n" }),
            .evict => window.trim(1, 0),
            .resize => {},
        }
        const held = try testFrame(&view, alloc, if (case == .resize) 20 else 13, 5);
        const active = case == .scroll or case == .prepend;
        try std.testing.expectEqual(active, view.dragging());
        if (case == .scroll) {
            for (0..5) |y| for (0..13) |x| {
                try std.testing.expectEqual(y % 2 == 0 and x >= 7 and x < 12, held.buffer[y * 13 + x].style.reverse);
            };
        }
        try quoteReport(&view, &ctx, "\x1b[<0;9;7m");
        try std.testing.expectEqual(@as(usize, @intFromBool(active)), clipboardCommands(&ctx));
        for (ctx.cmds.items) |command| if (command == .copy_to_clipboard) try std.testing.expectEqualStrings("b\nd\nf", command.copy_to_clipboard);
    }
}

test "FeedView semantic selection sends all oversized ragged TSV fields and refuses an oversized quote atomically" {
    const gpa = std.testing.allocator;
    const T = @import("TerminalText.zig");
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(gpa);
    try body.appendSlice(gpa, "pre\n");
    try expected.appendSlice(gpa, "pre\n");
    for (0..4) |_| {
        for (0..100) |column| {
            try body.appendSlice(gpa, comptime T.TableMark.left.code() ++ "h");
            if (column > 0) try expected.append(gpa, '\t');
            try expected.append(gpa, 'h');
        }
        for (0..200) |_| {
            try body.appendSlice(gpa, comptime T.TableMark.row.code() ++ "v");
            try expected.appendSlice(gpa, "\nv");
            try expected.appendNTimes(gpa, '\t', 99);
        }
        try body.append(gpa, '\n');
        try expected.append(gpa, '\n');
    }
    try body.appendSlice(gpa, "end\n");
    try expected.appendSlice(gpa, "end");
    var doc: viewport.Sized(4096, true) = .{};
    try doc.append(T.body_on);
    try doc.append(body.items);
    try doc.prepare();
    try std.testing.expectEqual(0, doc.origin);
    const window = try testWindow();
    defer gpa.destroy(window);
    defer window.deinit();
    try window.append(&.{.{ .key = .{ .position = 1 }, .text = resident.Text.fromDocument(&doc) }});
    const input = try gpa.create(SessionInput);
    defer gpa.destroy(input);
    var output = std.Io.Writer.Allocating.init(gpa);
    defer output.deinit();
    var fixture: QuoteFixture = .{ .input = input };
    var anchor: Feed = .{};
    var view: Self = .{ .window = window, .anchor = &anchor, .handler = fixture.handler(), .clipboard = &.{ .out = &output.writer } };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    for ([_]bool{ true, false }) |quote| {
        input.init();
        _ = input.append("draft");
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = alloc, .cmds = .empty };
        _ = try testFrame(&view, alloc, 401, 5);
        view.scroll(-2000);
        _ = try testFrame(&view, alloc, 401, 5);
        try quoteReport(&view, &ctx, if (quote) "\x1b[<8;1;1M" else "\x1b[<0;1;1M");
        try quoteReport(&view, &ctx, "\x1b[<32;3;5M");
        view.scroll(2000);
        _ = try testFrame(&view, alloc, 401, 5);
        try quoteReport(&view, &ctx, "\x1b[<0;3;5m");
        try std.testing.expectEqualStrings("draft", input.composition().bytes);
        if (quote) try std.testing.expectEqual(0, output.written().len);
    }
    const encoder = std.base64.standard.Encoder;
    const buffer = try alloc.alloc(u8, encoder.calcSize(expected.items.len));
    const frame = output.written();
    try std.testing.expectEqual(buffer.len + 9, frame.len);
    try std.testing.expectEqualStrings(encoder.encode(buffer, expected.items), frame[7 .. frame.len - 2]);
}

test "FeedView semantic selection excludes folded tool details and the generated step counter" {
    const gpa = std.testing.allocator;
    const window = try testWindow();
    defer gpa.destroy(window);
    defer window.deinit();
    try window.append(&.{
        .{ .key = .{ .position = 1 }, .text = .{ .bytes = "start\n" }, .tight = true },
        .{ .key = .{ .position = 2 }, .text = .{ .bytes = "hidden A\n" }, .tight = true, .joins_group = true },
        .{ .key = .{ .position = 3 }, .text = .{ .bytes = "hidden B\n" }, .tight = true, .joins_group = true },
        .{ .key = .{ .position = 4 }, .text = .{ .bytes = "finish\n" }, .tight = true },
    });
    try SelectionWitness.checkWindow(window, .end, 24, 3, .{
        .from = .{ .x = 0, .y = 0 },
        .to = .{ .x = 5, .y = 2 },
        .text = "start\nfinish",
        .draft = "> start\n> finish\n",
        .highlight = &.{ "#####", "", "######" },
    });
    try window.toggleGroup(.{ .position = 2 });
    try SelectionWitness.checkWindow(window, .end, 24, 5, .{
        .from = .{ .x = 0, .y = 0 },
        .to = .{ .x = 5, .y = 4 },
        .text = "start\nhidden A\nhidden B\nfinish",
        .draft = "> start\n> hidden A\n> hidden B\n> finish\n",
        .highlight = &.{ "#####", "", "....########", "....########", "######" },
    });
}

test "FeedView drag copy and Alt-drag quote skip a closed range spanning many pages" {
    const gpa = std.testing.allocator;
    const window = try testWindow();
    defer gpa.destroy(window);
    defer window.deinit();
    const range: resident.StepRange = .{ .first = .{ .position = 2, .ordinal = 0 }, .last = .{ .position = 10001, .ordinal = 0 }, .count = 10000, .first_at = 10, .last_at = 30 };
    try window.append(&.{
        .{ .key = .{ .position = 1 }, .text = .{ .bytes = "start\n" }, .tight = true },
        .summary(range),
        .{ .key = .{ .position = 10002 }, .text = .{ .bytes = "finish\n" }, .tight = true },
    });
    try SelectionWitness.checkWindow(window, .end, 32, 3, .{
        .from = .{ .x = 0, .y = 0 },
        .to = .{ .x = 5, .y = 2 },
        .text = "start\nfinish",
        .draft = "> start\n> finish\n",
        .highlight = &.{ "#####", "", "######" },
    });
}

test "FeedView semantic selection distinguishes message caps from empty body lines" {
    const text = "start\n" ++ PendingText.user_message_on ++ "\nbody\n\n" ++ PendingText.user_message_off ++ "next\n";
    try SelectionWitness.check(text, 16, .{
        .from = .{ .x = 0, .y = 0 },
        .to = .{ .x = 3, .y = 6 },
        .text = "start\n\nbody\n\nnext",
        .draft = "> start\n>\n> body\n>\n> next\n",
        .highlight = &.{ "#####", "", "################", "..........####", "################", "", "####" },
    });
}

test "FeedView semantic selection maps grouped tabs back to the correct entry" {
    for ([_][]const u8{ "start!\n", "start\t\n" }) |prefix| {
        const window = try testWindow();
        defer std.testing.allocator.destroy(window);
        defer window.deinit();
        try window.append(&.{
            .{ .key = .{ .position = 1 }, .text = .{ .bytes = prefix }, .tight = true },
            .{ .key = .{ .position = 2 }, .text = .{ .bytes = "a\tb\n" }, .tight = true, .joins_group = true },
            .{ .key = .{ .position = 3 }, .text = .{ .bytes = "last\n" }, .tight = true, .joins_group = true },
        });
        try window.toggleGroup(.{ .position = 2 });
        try SelectionWitness.checkWindow(window, .end, 24, 4, .{
            .from = .{ .x = 8, .y = 2 },
            .to = .{ .x = 13, .y = 2 },
            .text = " b",
            .draft = ">  b\n",
            .highlight = &.{ "", "", ".....#########", "" },
        });
    }
}

test "FeedView semantic selection orders pinned headings and the exposed body once in both directions" {
    const fold = @import("tool_fold.zig");
    const out = fold.output_marker;
    const reset = "\x1b[0m" ++ PendingText.body_off;
    const gpa = std.testing.allocator;
    for ([_]bool{ true, false }) |tool| for ([_]bool{ true, false }) |carried| {
        errdefer std.debug.print("tool={} carried={}\n", .{ tool, carried });
        const window = try testWindow();
        defer gpa.destroy(window);
        defer window.deinit();
        const key: resident.Key = .{ .position = 10, .piece = @intFromBool(carried) };
        var doc: viewport.Sized(512, true) = .{};
        const lead = if (tool) reset ++ fold.heading_marker ++ "Run tests\n" ++ out ++ "  Output\n" else reset ++ PendingText.user_message_resume ++ "first\n";
        if (!carried) try doc.append(lead);
        try doc.append(if (tool) out ++ "  hidden\n" ++ out ++ "  behind\n" ++ out ++ "  covered\n" ++ out ++ "  eight\n" ++ out ++ "  nine\n" ++ out ++ "  ten\n" ++ out ++ "  eleven\n" else PendingText.user_message_resume ++ "hidden\ncovered\nseven\n\nnine\nten\neleven\n");
        const text = try resident.Text.finishPiece(&doc, if (carried) lead else "");
        const lines: u2 = if (tool) 2 else 1;
        try window.append(&.{.{ .key = key, .text = text, .pieces = 3 }});
        try window.tools.set(key.item(), .{ .open = true });
        const at: Feed.Anchor = .{ .at = .{ .key = key, .line = if (carried) 1 else @as(u32, lines) + 1 } };
        if (tool) try SelectionWitness.checkWindow(window, at, 24, 4, .{
            .from = .{ .x = 4, .y = 0 },
            .to = .{ .x = 4, .y = 1 },
            .text = "tests\n  Out",
            .draft = "> tests\n>   Out\n",
            .highlight = &.{ "....#####", "#####", "", "" },
        });
        try SelectionWitness.checkWindow(window, at, 24, 4, .{
            .from = .{ .x = 0, .y = 0 },
            .to = .{ .x = 23, .y = 0 },
            .text = if (tool) "Run tests" else "first",
            .draft = if (tool) "> Run tests\n" else "> first\n",
            .highlight = if (tool) &.{ "#########", "", "", "" } else &.{ "...............#####", "", "", "" },
        });
        try SelectionWitness.checkWindow(window, at, 24, 4, .{
            .from = .{ .x = 0, .y = 0 },
            .to = .{ .x = 23, .y = lines },
            .text = if (tool) "Run tests\n  Output\n  eight" else "first\nseven",
            .draft = if (tool) "> Run tests\n>   Output\n>   eight\n" else "> first\n> seven\n",
            .highlight = if (tool) &.{ "#########", "########", "#######", "" } else &.{ "...............#####", "...............#####", "", "" },
        });
        if (!tool) try SelectionWitness.checkWindow(window, .{ .at = .{ .key = key, .line = at.at.line + 1 } }, 24, 4, .{
            .from = .{ .x = 15, .y = 0 },
            .to = .{ .x = 23, .y = 2 },
            .text = "first\n\nnine",
            .draft = "> first\n>\n> nine\n",
            .highlight = &.{ "...............#####", "########################", "...............####", "" },
        });
        try window.append(&.{.{ .key = .{ .position = 11 }, .text = .{ .bytes = "next\nmore\nlast\ndone\n" } }});
        const full = "########################";
        const original: []const []const u8 = if (tool) &.{ "#########", "########", "#######", "######" } else &.{ "...............#####", "...............#####", full, "...............####" };
        try SelectionWitness.checkWindow(window, at, 24, 4, .{
            .from = .{ .x = 0, .y = 0 },
            .to = .{ .x = 23, .y = 3 },
            .scroll = 1,
            .text = if (tool) "Run tests\n  Output\n  eight\n  nine\n  ten" else "first\nseven\n\nnine\nten",
            .draft = if (tool) "> Run tests\n>   Output\n>   eight\n>   nine\n>   ten\n" else "> first\n> seven\n>\n> nine\n> ten\n",
            .highlight = if (tool) &.{ "#########", "########", "######", "#####" } else &.{ "...............#####", full, "...............####", "...............###" },
            .reverse_highlight = original,
        });
        try SelectionWitness.checkWindow(window, at, 24, 4, .{
            .from = .{ .x = 0, .y = 0 },
            .to = .{ .x = 23, .y = 3 },
            .scroll = 100,
            .text = if (tool) "Run tests\n  Output\n  eight\n  nine\n  ten\n  eleven\nnext\nmore\nlast\ndone" else "first\nseven\n\nnine\nten\neleven\nnext\nmore\nlast\ndone",
            .draft = if (tool) "> Run tests\n>   Output\n>   eight\n>   nine\n>   ten\n>   eleven\n> next\n> more\n> last\n> done\n" else "> first\n> seven\n>\n> nine\n> ten\n> eleven\n> next\n> more\n> last\n> done\n",
            .highlight = &.{ "####", "####", "####", "####" },
            .reverse_highlight = original,
        });
        try window.prepend(&.{.{ .key = .{ .position = 9 }, .text = .{ .bytes = "alpha\nbravo\ncharlie\n\n" } }});
        try SelectionWitness.checkWindow(window, at, 24, 4, .{
            .from = .{ .x = if (tool) 2 else 17, .y = 0 },
            .to = .{ .x = 0, .y = 0 },
            .scroll = -100,
            .text = if (tool) "alpha\nbravo\ncharlie\n\nRun" else "alpha\nbravo\ncharlie\n\nfir",
            .draft = if (tool) "> alpha\n> bravo\n> charlie\n>\n> Run\n" else "> alpha\n> bravo\n> charlie\n>\n> fir\n",
            .highlight = &.{ "#####", "#####", "#######", full },
            .reverse_highlight = if (tool) &.{ "###", "", "", "" } else &.{ "...............###", "", "", "" },
        });
    };
}

test "Mermaid fallback, visible demand, fitted placement, viewer clicks and stale edits" {
    try testMermaid(null);
}

pub fn testMermaid(comptime pele: ?type) !void {
    const Probe = struct {
        pending: ?diagram_feed.Request = null,
        ready: ?[32]u8 = null,
        image: vaxis.Image = vaxis.Image.init(77, 120, 40),

        fn capture(raw: *anyopaque, body: []const u8) void {
            const batch: *diagram_feed.Batch = @ptrCast(@alignCast(raw));
            batch.add(.{ .position = 1 }, 1, body);
        }
        fn cancel(raw: *anyopaque, _: diagram_feed.Diagrams.Ticket) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.pending = null;
        }
        fn start(raw: *anyopaque, _: diagram_feed.Diagrams.Ticket, request: diagram_feed.Request) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.pending = request;
        }
        fn at(raw: *anyopaque, digest: [32]u8) ?vaxis.Image {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return if (std.mem.eql(u8, &(self.ready orelse return null), &digest)) self.image else null;
        }
    };
    var probe: Probe = .{};
    var diagrams: diagram_feed.Diagrams = .{ .context = &probe, .start = Probe.start, .cancel = Probe.cancel, .profile = .{ .renderer = "test", .backend = "direct", .options = "default", .fonts = "test", .metrics = "test" } };
    const a = std.testing.allocator;
    var output = std.Io.Writer.Allocating.init(a);
    defer output.deinit();
    var renderer: @import("AnswerRenderer.zig") = .{ .out = &output.writer, .destination = .{ .viewport = .unicode }, .diagrams = .{ .context = &diagrams.staging, .capture = Probe.capture } };
    const source = "flowchart LR\nLoad[Load · CSV] --> Save[Save • cloud ☁]\n";
    try renderer.feed("before\n```mermaid\n" ++ source ++ "```\nafter\n");
    try renderer.finish();
    var document: viewport.Sized(512, true) = .{};
    try document.append(output.written());
    try document.prepare();
    const window = try testWindow();
    defer a.destroy(window);
    const key: resident.Key = .{ .position = 1 };
    try window.append(&.{.{ .key = key, .text = resident.Text.fromDocument(&document) }});
    diagrams.install(window, key);
    var anchor: Feed = .{};
    var clicks: TileClicks = .{};
    var view: Self = .{ .window = window, .anchor = &anchor, .handler = clicks.handler() };
    view.present(.{ .caps = .{ .images = true }, .diagrams = &diagrams, .thumbnails = .{ .userdata = &probe, .at = Probe.at } });
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const cell: vxfw.Size = .{ .width = 10, .height = 20 };
    const fallback = try testFrameCell(&view, arena.allocator(), 80, 4, cell);
    try std.testing.expectEqual(0, fallback.children.len);
    const request = probe.pending orelse return error.MissingDemand;
    try std.testing.expectEqualStrings(source, request.source);
    try std.testing.expectEqual(2560, request.pixels.height);
    if (pele) |library| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const file = try tmp.dir.createFile(std.testing.io, "render", .{ .read = true });
        defer file.close(std.testing.io);
        var cache = @import("render_scratch.zig").Cache.init(std.testing.io, file, 1024 * 1024);
        const bytes = try request.png(library, diagrams.profile, a, a, .{ .cache = &cache });
        defer a.free(bytes);
        var scanner = try @import("input_media.zig").Scanner.init(bytes.len, .png, .{});
        var room = bytes.len;
        _ = try scanner.advance(bytes, &room);
        const metadata = try scanner.finish();
        probe.image = vaxis.Image.init(77, @intCast(metadata.width), @intCast(metadata.height));
        var empty = std.heap.FixedBufferAllocator.init(&.{});
        const cached = try request.png(library, diagrams.profile, empty.allocator(), a, .{ .cache = &cache });
        defer a.free(cached);
        try std.testing.expectEqualSlices(u8, bytes, cached);
    }
    anchor.anchor = .{ .at = .{ .key = key, .line = 2 } };
    const last_pending = try testFrameCell(&view, arena.allocator(), 80, 2, cell);
    try std.testing.expectEqualStrings("a", testCell(last_pending, 1, 0));
    try std.testing.expect(diagrams.settle(diagrams.running.?, .ready));
    probe.pending = null;
    probe.ready = request.digest(diagrams.profile);
    const ready_image = probe.image;
    probe.image = .init(77, 120, 360);
    const last_ready = try testFrameCell(&view, arena.allocator(), 80, 2, cell);
    try std.testing.expectEqualStrings("a", testCell(last_ready, 1, 0));
    try std.testing.expectEqual(340, last_ready.children[0].surface.buffer[0].image.?.options.clip_region.?.y.?);
    probe.image = ready_image;
    anchor.follow();
    if (pele != null) {
        const rows = std.math.divCeil(u32, probe.image.height, cell.height) catch unreachable;
        const rendered = try testFrameCell(&view, arena.allocator(), 80, @intCast(@max(2, rows) + 2), cell);
        try std.testing.expectEqual(1, rendered.children.len);
        const preview = rendered.children[0];
        try std.testing.expectEqual(rows, preview.surface.size.height);
        try std.testing.expectEqual(77, preview.surface.buffer[0].image.?.img_id);
        try std.testing.expect(preview.surface.buffer[0].image.?.options.clip_region == null);
        try std.testing.expectEqual(try std.math.divCeil(u16, probe.image.width, cell.width), preview.surface.size.width);
        probe.image = .init(77, 120, 40);
    }
    const frame = try testFrameCell(&view, arena.allocator(), 80, 4, cell);
    try std.testing.expectEqual(1, frame.children.len);
    const tile = frame.children[0];
    try std.testing.expectEqual(1, tile.origin.row);
    try std.testing.expectEqual(77, tile.surface.buffer[0].image.?.img_id);
    for (frame.buffer[80..240]) |cell_value| try std.testing.expectEqual(view.look.style.bg, cell_value.style.bg);
    try std.testing.expect(tile.surface.buffer[0].image.?.options.clip_region == null);
    try std.testing.expect(std.mem.indexOf(u8, window.document.text(), source) != null);
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = a, .cmds = .empty };
    defer ctx.cmds.deinit(a);
    const hit: Cell = .{ .row = tile.origin.row, .col = tile.origin.col };
    try retryMouse(&view, &ctx, hit, .press);
    try retryMouse(&view, &ctx, hit, .drag);
    try retryMouse(&view, &ctx, hit, .release);
    try std.testing.expectEqual(0, clicks.count);
    try retryMouse(&view, &ctx, hit, .press);
    try retryMouse(&view, &ctx, hit, .release);
    try std.testing.expectEqual(1, clicks.count);
    try std.testing.expectEqual(probe.ready.?[0], clicks.first);
    const lower = try testFrameCell(&view, arena.allocator(), 80, 2, cell);
    try std.testing.expect(probe.pending == null);
    try std.testing.expectEqual(1, lower.children.len);
    const bottom = lower.children[0];
    try std.testing.expectEqual(0, bottom.origin.row);
    try std.testing.expectEqual(1, bottom.surface.size.height);
    const lower_image = bottom.surface.buffer[0].image.?;
    try std.testing.expectEqual(77, lower_image.img_id);
    try std.testing.expectEqual(20, lower_image.options.clip_region.?.y.?);
    try std.testing.expectEqual(20, lower_image.options.clip_region.?.height.?);
    try std.testing.expectEqual(1, lower_image.options.size.?.rows.?);
    try std.testing.expect(view.tileAt(.{ .row = 1, .col = bottom.origin.col }) == null);
    const visible_hit: Cell = .{ .row = 0, .col = bottom.origin.col };
    try retryMouse(&view, &ctx, visible_hit, .press);
    try retryMouse(&view, &ctx, visible_hit, .release);
    try std.testing.expectEqual(2, clicks.count);
    try std.testing.expect(anchor.following());
    view.scroll(-1);
    const centered = try testFrameCell(&view, arena.allocator(), 80, 2, cell);
    try std.testing.expectEqual(2, centered.children[0].surface.size.height);
    try std.testing.expect(centered.children[0].surface.buffer[0].image.?.options.clip_region == null);
    view.scroll(-1);
    const pinned = anchor.anchor;
    const upper = try testFrameCell(&view, arena.allocator(), 80, 2, cell);
    try std.testing.expectEqualDeep(pinned, anchor.anchor);
    try std.testing.expectEqual(1, upper.children.len);
    const upper_tile = upper.children[0];
    try std.testing.expectEqual(1, upper_tile.origin.row);
    try std.testing.expectEqual(1, upper_tile.surface.size.height);
    const upper_image = upper_tile.surface.buffer[0].image.?;
    try std.testing.expectEqual(77, upper_image.img_id);
    try std.testing.expectEqual(0, upper_image.options.clip_region.?.y.?);
    try std.testing.expectEqual(20, upper_image.options.clip_region.?.height.?);
    try std.testing.expect(view.tileAt(.{ .row = 0, .col = upper_tile.origin.col }) == null);
    try std.testing.expectEqual(probe.ready.?, view.tileAt(.{ .row = 1, .col = upper_tile.origin.col }).?.digest);
    try std.testing.expect(probe.pending == null);
    {
        probe.ready = null;
        anchor.anchor = .{ .at = .{ .key = key, .line = 3 } };
        const waiting = try testFrameCell(&view, arena.allocator(), 80, 1, cell);
        try std.testing.expectEqualStrings("a", testCell(waiting, 0, 0));
        probe.ready = request.digest(diagrams.profile);
        probe.image = .init(78, 120, 360);
        const anchored = try testFrameCell(&view, arena.allocator(), 80, 1, cell);
        try std.testing.expectEqualStrings("a", testCell(anchored, 0, 0));
        try std.testing.expectEqual(0, anchored.children.len);
        anchor.anchor = pinned;
        const tall = try testFrameCell(&view, arena.allocator(), 80, 4, cell);
        const selected = window.selection(null, .point(0), null, .point(window.document.length)).?;
        const copy = try window.extractSelection(arena.allocator(), selected, view.layout(), view.presentation(), .clipboard);
        try std.testing.expect(std.mem.indexOf(u8, copy.text.bytes, source) != null);
        try std.testing.expectEqualDeep(pinned, anchor.anchor);
        try std.testing.expectEqualStrings("b", testCell(tall, 0, 0));
        try std.testing.expectEqual(1, tall.children[0].origin.row);
        try std.testing.expectEqual(12, tall.children[0].surface.size.width);
        try std.testing.expectEqual(3, tall.children[0].surface.size.height);
        try std.testing.expectEqual(0, tall.children[0].surface.buffer[0].image.?.options.clip_region.?.y.?);
        anchor.follow();
        const tail = try testFrameCell(&view, arena.allocator(), 80, 4, cell);
        try std.testing.expectEqualStrings("a", testCell(tail, 3, 0));
        try std.testing.expectEqual(300, tail.children[0].surface.buffer[0].image.?.options.clip_region.?.y.?);
        view.scroll(-7);
        const middle = try testFrameCell(&view, arena.allocator(), 80, 4, cell);
        const slice = middle.children[0];
        try std.testing.expectEqual(4, slice.surface.size.height);
        try std.testing.expectEqual(160, slice.surface.buffer[0].image.?.options.clip_region.?.y.?);
        try std.testing.expectEqual(80, slice.surface.buffer[0].image.?.options.clip_region.?.height.?);
        try std.testing.expectEqual(probe.ready.?, view.tileAt(.{ .row = 3, .col = slice.origin.col }).?.digest);
        try std.testing.expect(view.tileAt(.{ .row = 3, .col = slice.origin.col - 1 }) == null);
        try std.testing.expect(probe.pending == null);
        probe.image = .init(79, 20, 20);
        anchor.follow();
        const small = try testFrameCell(&view, arena.allocator(), 80, 4, cell);
        try std.testing.expectEqual(2, small.children[0].surface.size.width);
        try std.testing.expectEqual(1, small.children[0].surface.size.height);
    }
    anchor.follow();
    const narrow = try testFrameCell(&view, arena.allocator(), viewport.feedColumn(20, 0).width, 4, cell);
    try std.testing.expectEqual(0, narrow.children.len);
    try std.testing.expectEqual(narrow.size.width * cell.width, probe.pending.?.pixels.width);
    _ = try testFrameCell(&view, arena.allocator(), 80, 4, .{});
    try std.testing.expect(probe.pending == null);
    try std.testing.expect(!diagrams.settle(diagrams.running.?, .retry));
    _ = try testFrameCell(&view, arena.allocator(), 10, 3, cell);
    const wrapped = probe.pending.?;
    try std.testing.expectEqual(request.pixels.height, wrapped.pixels.height);
    const ticket = diagrams.running.?;
    const demand = diagrams.beginFrame(0);
    for (0..2) |_| {
        view.scroll(-1);
        _ = try testFrameCell(&view, arena.allocator(), 10, 3, cell);
        try std.testing.expectEqual(wrapped.digest(diagrams.profile), demand.requests()[0].digest(diagrams.profile));
        try std.testing.expectEqualDeep(ticket, diagrams.running.?);
        try std.testing.expect(!diagrams.cancelled);
    }
    _ = try testFrameCell(&view, arena.allocator(), 80, 4, .{});
    try window.replace(key, .{ .bytes = "before\nchanged\nchanged\nafter\n" });
    _ = try testFrameCell(&view, arena.allocator(), 80, 4, cell);
    try std.testing.expect(probe.pending == null);
}

test "Mermaid demand spans one screen either side and an invalid result restores only its own source" {
    const t = std.testing;
    const Probe = struct {
        fn at(_: *anyopaque, _: [32]u8) ?vaxis.Image {
            return null;
        }
        fn start(_: *anyopaque, _: diagram_feed.Diagrams.Ticket, _: diagram_feed.Request) void {}
        fn cancel(_: *anyopaque, _: diagram_feed.Diagrams.Ticket) void {}
    };
    const window = try testWindow();
    defer t.allocator.destroy(window);
    const key: resident.Key = .{ .position = 1 };
    const text = "far up\nnear up\n2\n3\n4\ninvalid\nvisible\n7\n8\n9\n10\n11\nnear down\nfar down\n";
    try window.append(&.{.{ .key = key, .text = .{ .bytes = text } }});
    var diagrams: diagram_feed.Diagrams = .{ .context = window, .start = Probe.start, .cancel = Probe.cancel, .profile = .{ .renderer = "test", .backend = "test", .options = "", .fonts = "", .metrics = "" } };
    const batch = diagrams.beginRead();
    for ([_]usize{ 0, 1, 5, 6, 12, 13 }, [_][]const u8{ "far up\n", "near up\n", "invalid\n", "visible\n", "near down\n", "far down\n" }) |line, body| batch.add(key, line, body);
    diagrams.install(window, key);
    var anchor: Feed = .{ .anchor = .{ .at = .{ .key = key, .line = 5 } } };
    var view: Self = .{ .window = window, .anchor = &anchor };
    view.present(.{ .caps = .{ .images = true }, .diagrams = &diagrams, .thumbnails = .{ .userdata = window, .at = Probe.at } });
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const cell: vxfw.Size = .{ .width = 10, .height = 20 };
    const loading = try testFrameCell(&view, arena.allocator(), 60, 4, cell);
    try t.expectEqual(0, loading.children.len);
    try t.expectEqual(0, view.tileImages().len);
    try t.expectEqual(2, diagrams.demand.visible);
    try t.expectEqual(4, diagrams.demand.count);
    for (diagrams.demand.requests()[2..]) |item| try t.expect(std.mem.startsWith(u8, item.source, "near"));
    try t.expectEqualStrings("7", testCell(loading, 2, 0));
    try t.expect(!diagrams.settle(diagrams.running.?, .invalid));
    const rejected = try testFrameCell(&view, arena.allocator(), 60, 4, cell);
    try t.expectEqualStrings("i", testCell(rejected, 0, 0));
    try t.expect(std.mem.trim(u8, testCell(rejected, 1, 0), " ").len == 0);
    try t.expectEqualStrings("7", testCell(rejected, 2, 0));
    try t.expectEqualStrings(text, window.document.text());
}

test "Mermaid placement respects leading and interior message text, caps, wraps and partial scrolling" {
    const t = std.testing;
    const Probe = struct {
        image: ?vaxis.Image = null,
        fn at(raw: *anyopaque, _: [32]u8) ?vaxis.Image {
            const probe: *@This() = @ptrCast(@alignCast(raw));
            return probe.image;
        }
        fn start(_: *anyopaque, _: diagram_feed.Diagrams.Ticket, _: diagram_feed.Request) void {}
        fn cancel(_: *anyopaque, _: diagram_feed.Diagrams.Ticket) void {}
    };
    const source = "graph TD\nAlpha --> Beta\n";
    const cell: vxfw.Size = .{ .width = 10, .height = 20 };
    for ([_]bool{ true, false }) |sent| for ([_]bool{ false, true }) |interior| for ([_]u16{ 40, 12 }) |width| {
        var document: viewport.Sized(512, true) = .{};
        if (sent) try document.append(PendingText.user_message_on);
        try document.append(PendingText.body_on);
        if (interior) try document.append("before\n");
        try document.append(source);
        if (interior) try document.append("after\n");
        try document.append(PendingText.body_off);
        if (sent) try document.append(PendingText.user_message_off);
        try document.prepare();
        const window = try testWindow();
        defer t.allocator.destroy(window);
        const key: resident.Key = .{ .position = 1 };
        try window.append(&.{.{ .key = key, .text = resident.Text.fromDocument(&document) }});
        var probe: Probe = .{};
        var diagrams: diagram_feed.Diagrams = .{ .context = &probe, .start = Probe.start, .cancel = Probe.cancel, .profile = .{ .renderer = "test", .backend = "test", .options = "", .fonts = "", .metrics = "" } };
        diagrams.beginRead().add(key, @intFromBool(interior), source);
        diagrams.install(window, key);
        var anchor: Feed = .{};
        var view: Self = .{ .window = window, .anchor = &anchor };
        view.present(.{ .caps = .{ .images = true, .width = .unicode, .depth = .direct }, .diagrams = &diagrams, .thumbnails = .{ .userdata = &probe, .at = Probe.at } });
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        const demand = diagrams.beginFrame(0);
        const fallback = try testFrameCell(&view, alloc, width, 10, .{});
        const waiting = try testFrameCell(&view, alloc, width, 10, cell);
        try t.expectEqual(0, fallback.children.len);
        const band = viewport.box(width, if (sent) 14 else null).text;
        const trailing = @as(u16, @intCast(window.tail_rows)) + @as(u16, @intFromBool(sent)) + @as(u16, @intFromBool(interior));
        const top: u16 = for (0..fallback.size.height) |row| {
            if (std.mem.eql(u8, "g", testCell(fallback, row, band.x))) break @intCast(row);
        } else return error.MissingSource;
        const height = fallback.size.height - top - trailing;
        for (top..top + height) |r| for (band.x..band.x + band.width) |col| {
            try t.expect(std.mem.trim(u8, testCell(waiting, r, col), " ").len == 0);
        };
        if (width == 40) try t.expectEqual(2, height) else try t.expect(height > 2);
        const request = demand.requests()[0];
        try t.expectEqual(band.width * cell.width, request.pixels.width);
        try t.expectEqual(cell.height, request.inline_cell_height.?);
        try t.expect(diagrams.settle(diagrams.running.?, .ready));
        probe.image = .init(77, request.pixels.width, height * cell.height);
        const frame = try testFrameCell(&view, alloc, width, 10, cell);
        try t.expectEqual(1, frame.children.len);
        const tile = frame.children[0];
        try t.expectEqual(top, tile.origin.row);
        try t.expectEqual(band.x, tile.origin.col);
        try t.expectEqual(height, tile.surface.size.height);
        for (0..10) |row| for (0..width) |col| {
            const inside = row >= top and row < top + height and col >= band.x and col < band.x + band.width;
            try t.expectEqual(inside, view.tileAt(.{ .row = @intCast(row), .col = @intCast(col) }) != null);
            if (!inside) try t.expectEqualDeep(fallback.readCell(col, row), frame.readCell(col, row));
        };
        try t.expectEqualStrings(document.text(), window.document.text());
        if (width == 40) {
            const partial = try testFrameCell(&view, alloc, width, trailing + 1, cell);
            try t.expectEqual(1, partial.children.len);
            try t.expectEqual(1, partial.children[0].surface.size.height);
            try t.expect(view.tileAt(.{ .row = 0, .col = band.x }) != null);
            try t.expect(view.tileAt(.{ .row = 1, .col = band.x }) == null);
        }
    };
}

test "error copy matches the drawn cell, rejects stale releases and preserves drag" {
    const Sink = struct {
        count: usize = 0,
        retries: usize = 0,
        fn retry(raw: *anyopaque, _: *vxfw.EventContext, offer: u64) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try std.testing.expectEqual(91, offer);
            self.retries += 1;
        }
        fn copy(raw: *anyopaque, _: *vxfw.EventContext, value: View.ErrorCopy) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try std.testing.expectEqualStrings("k7m2qx", &value.session);
            self.count += 1;
        }
    };
    const window = try testWindow();
    defer std.testing.allocator.destroy(window);
    defer window.deinit();
    const key: resident.Key = .{ .position = 7 };
    const failure: View.ErrorCopy = .{ .session = "k7m2qx".*, .explanation = @import("failure_presentation.zig").legacy(.{ .legacy_code = "retry_exhausted" }) };
    try window.append(&.{.{ .key = key, .ended_turn = 2, .error_copy = failure, .text = .{ .bytes = "× Retries ran out\n" } }});
    var anchor: Feed = .{};
    var sink: Sink = .{};
    var view: Self = .{ .window = window, .anchor = &anchor, .handler = .{ .userdata = &sink, .on_error_copy = Sink.copy, .on_retry = Sink.retry, .on_notice = RetryClicks.notice, .on_scroll = RetryClicks.scroll } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    for ([_]bool{ true, false }) |unicode| {
        var wrapped = false;
        for ([_]u16{ 7, 17, 18, 80 }) |width| {
            view.present(.{ .caps = .{ .unicode = unicode, .width = .unicode }, .retry = .{ .turn = 2, .offer = 91 } });
            const frame = try testFrame(&view, arena.allocator(), width, 12);
            try std.testing.expect(view.drawn.errors.len > 0);
            const rect = view.drawn.errors[0].rect;
            const at: Cell = .{ .col = rect.col, .row = rect.row };
            try std.testing.expectEqualStrings(if (unicode) "⧉" else "[", testCell(frame, @intCast(rect.row), @intCast(rect.col)));
            try retryMouse(&view, &ctx, at, .motion);
            try std.testing.expect(view.labelsError());
            const before = sink.count;
            const retries = sink.retries;
            const hint = for (view.drawn.retry_regions) |region| {
                if (!region.padding) break region.rect;
            } else return error.MissingRetryHint;
            const retry_at: Cell = .{ .col = hint.col, .row = hint.row };
            if (regionAt(view.drawn.retry_regions, at)) |region| wrapped = wrapped or region.padding;
            try retryMouse(&view, &ctx, at, .press);
            try retryMouse(&view, &ctx, retry_at, .release);
            try retryMouse(&view, &ctx, retry_at, .press);
            try retryMouse(&view, &ctx, at, .release);
            try std.testing.expectEqual(before, sink.count);
            try std.testing.expectEqual(retries, sink.retries);
            try retryMouse(&view, &ctx, at, .press);
            try retryMouse(&view, &ctx, at, .release);
            try std.testing.expectEqual(before + 1, sink.count);
            try retryMouse(&view, &ctx, at, .press);
            try retryMouse(&view, &ctx, .{ .row = at.row, .col = at.col + 1 }, .release);
            try retryMouse(&view, &ctx, at, .press);
            try view.widget().handleEvent(&ctx, .focus_out);
            try retryMouse(&view, &ctx, at, .release);
            try retryMouse(&view, &ctx, at, .press);
            try retryMouse(&view, &ctx, .{ .row = at.row - 1, .col = 0 }, .drag);
            try retryMouse(&view, &ctx, at, .release);
            try retryMouse(&view, &ctx, at, .press);
            try window.replace(key, .{ .bytes = "× Retries ran out\n" });
            _ = try testFrame(&view, arena.allocator(), width, 12);
            try retryMouse(&view, &ctx, at, .release);
            try std.testing.expectEqual(before + 1, sink.count);
            try std.testing.expectEqual(retries, sink.retries);
            try retryMouse(&view, &ctx, retry_at, .press);
            try retryMouse(&view, &ctx, retry_at, .release);
            try std.testing.expectEqual(retries + 1, sink.retries);
            try std.testing.expectEqual(before + 1, sink.count);
        }
        try std.testing.expect(wrapped);
    }
}

test "error copy follows each failed step through group expansion and collapse" {
    const Sink = struct {
        doc: viewport.Sized(4096, true) = .{},
        copies: usize = 0,
        pub fn feed(self: *@This(), bytes: []const u8) !void {
            try self.doc.append(bytes);
        }
        pub fn excluding(_: *@This(), _: u64) void {}
        fn copy(raw: *anyopaque, _: *vxfw.EventContext, value: View.ErrorCopy) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const action = value.explanation.row.?.subject.action;
            try std.testing.expectEqual(2 + self.copies % 2, action.id);
            try std.testing.expectEqual(1 + self.copies % 2, action.occurrence);
            self.copies += 1;
        }
    };
    const protocol = @import("protocol.zig");
    const item: protocol.ActivityItem = .{ .position = 10, .at = 1, .value = .{ .tool_result = .{
        .presentation = .{ .line = try protocol.ToolLine.plain("Fetch"), .code = .failed, .sign = .failed, .publication_position = 1 },
        .content = .unavailable,
        .input = .unavailable,
        .call = 1,
        .diagnostic = .{ .subject = .{ .action = .{ .id = 2, .occurrence = 1, .edge = .attempted } }, .observed_at = 86400, .evidence = .{ .primary = .{ .cause = .{ .transport = .timeout }, .effect = .possible } } },
    } } };
    var sink: Sink = .{};
    const rendered = try View.renderWith(@import("client.zig").SessionReads.selected(undefined, "unused", "k7m2qx"), undefined, null, item, false, &sink, false, "", .{ .viewport = .unicode }, .closed, false, null);
    try sink.doc.prepare();
    try std.testing.expect(rendered.joins_group);
    var other = rendered.error_copy.?;
    other.explanation.row.?.subject.action.id = 3;
    other.explanation.row.?.subject.action.occurrence = 2;
    const window = try testWindow();
    defer std.testing.allocator.destroy(window);
    defer window.deinit();
    const head: resident.Key = .{ .position = 9 };
    try window.append(&.{
        .{ .key = head, .text = .{ .bytes = "List files\n" }, .joins_group = true },
        .{ .key = .{ .position = 10 }, .text = resident.Text.fromDocument(&sink.doc), .joins_group = rendered.joins_group, .error_copy = rendered.error_copy },
        .{ .key = .{ .position = 11 }, .text = resident.Text.fromDocument(&sink.doc), .joins_group = rendered.joins_group, .error_copy = other },
    });
    var anchor: Feed = .{};
    var view: Self = .{ .window = window, .anchor = &anchor, .handler = .{ .userdata = &sink, .on_error_copy = Sink.copy, .on_notice = RetryClicks.notice, .on_scroll = RetryClicks.scroll } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    view.present(.{ .keys = true, .caps = .{ .unicode = true, .width = .unicode } });
    const closed = try testFrame(&view, arena.allocator(), 80, 1);
    try std.testing.expectEqualStrings("3", testCell(closed, 0, 2));
    try std.testing.expectEqual(0, view.drawn.errors.len);
    const group = window.spot(null, .newest).?;
    try std.testing.expect(group.group);
    try std.testing.expect(window.spot(group, .next) == null);
    try window.toggleGroup(head);
    const first = window.spot(group, .next).?;
    const tool = window.spot(first, .next).?;
    view.select(tool);
    _ = try testFrame(&view, arena.allocator(), 80, 8);
    try std.testing.expect(view.focusedError() == null);
    try std.testing.expectEqual(2, view.drawn.errors.len);
    try std.testing.expect(window.itemAct(tool.key).?.act == .tool);
    view.select(window.spot(tool, .next).?);
    _ = try testFrame(&view, arena.allocator(), 80, 8);
    const error_copy = view.focusedError() orelse return error.MissingCopyControl;
    var bytes: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    try error_copy.write(&writer);
    try std.testing.expect(std.mem.endsWith(u8, writer.buffered(), "--session k7m2qx --action 2 --occurrence 1 --edge attempted"));
    view.select(window.spot(view.selectedSpot(), .previous).?);
    try std.testing.expectEqualDeep(tool, view.selectedSpot().?);
    try std.testing.expect(view.focusedError() == null);
    const next_tool = window.spot(window.spot(tool, .next), .next).?;
    view.select(window.spot(next_tool, .next).?);
    _ = try testFrame(&view, arena.allocator(), 80, 8);
    try std.testing.expectEqualDeep(other, view.focusedError().?);
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    for ([_]bool{ true, false }) |unicode| {
        view.present(.{ .keys = true, .caps = .{ .unicode = unicode, .width = .unicode } });
        for ([_]u16{ 120, 32 }) |width| {
            const frame = try testFrame(&view, arena.allocator(), width, 18);
            try std.testing.expectEqual(2, view.drawn.errors.len);
            for (view.drawn.errors) |region| {
                const rect = region.rect;
                try std.testing.expectEqualStrings(if (unicode) "⧉" else "[", testCell(frame, @intCast(rect.row), @intCast(rect.col)));
                try std.testing.expectEqual(@as(u16, if (unicode) 1 else 6), rect.width);
                const at: Cell = .{ .col = rect.col, .row = rect.row };
                try retryMouse(&view, &ctx, at, .press);
                try retryMouse(&view, &ctx, at, .release);
            }
        }
        const rect = view.drawn.errors[1].rect;
        const at: Cell = .{ .col = rect.col, .row = rect.row };
        try retryMouse(&view, &ctx, at, .press);
        try window.toggleGroup(head);
        try std.testing.expect(view.focusedError() == null);
        _ = try testFrame(&view, arena.allocator(), 32, 18);
        try std.testing.expectEqual(0, view.drawn.errors.len);
        try retryMouse(&view, &ctx, at, .release);
        try window.toggleGroup(head);
    }
    try std.testing.expectEqual(8, sink.copies);
}
