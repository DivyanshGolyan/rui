const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const session_view = @import("session_view.zig");
const session_line = @import("session_line.zig");
const work_line = @import("work_line.zig");
const queued_line = @import("queued_line.zig");
const Chip = @import("Chip.zig");
const ConversationViewport = @import("ConversationViewport.zig");
const TerminalText = @import("TerminalText.zig");
const Say = @import("marks.zig").Say;
const Self = @This();

pub const Styles = struct {
    ink: vaxis.Style = .{},
    normal: vaxis.Style = .{},
    quiet: vaxis.Style = .{ .dim = true },
    attention: vaxis.Style = .{},
    failure: vaxis.Style = .{},
    /// How the feed draws a User-message band, which a Message the model has not read yet shares with its text faint (SGR 2).
    colour: bool = false,
    colours: ConversationViewport.Colours = .{},
};

/// A waiting Message draws as the User band it becomes once the model reads it, faded: a ground row, then a tinted row above and below its line.
/// Where the tail has no room for that, the bubble is its one tinted line.
const bubble_rows = 4;

/// A click on the tail call's row names its operation; the owner decides with `toggled` whether that group is open.
pub const Handler = struct {
    userdata: *anyopaque,
    on_group: *const fn (*anyopaque, *vxfw.EventContext, u64) anyerror!void,
};

pub const View = struct {
    live: session_view.Live = .{},
    work: ?work_line.Line = null,
    queued: ?queued_line.Waiting = null,
    local_queued: ?queued_line.Waiting = null,
    queued_note: ?Say = null,
    method: vaxis.gwidth.Method = .unicode,
    styles: Styles = .{},
    /// The operation whose batch group is open. The tail shows the group only while this names the tail call's operation.
    open_group: ?u64 = null,
    on_group: ?Handler = null,
};

/// The open batch group after a click on `clicked`: a click on the open group closes it, any other click opens its group.
pub fn toggled(open: ?u64, clicked: u64) ?u64 {
    return if (open == clicked) null else clicked;
}

/// The call rows the last draw showed at the top of the block, and the operation a click on them names.
const CallHit = struct { rows: usize, operation: u64 };

view: View = .{},
note_drawn: bool = false,
call_hit: ?CallHit = null,

pub fn present(self: *Self, view: View) void {
    self.view = view;
    self.note_drawn = false;
}

pub fn noteVisible(self: *const Self) bool {
    return self.note_drawn;
}

pub fn widget(self: *Self) vxfw.Widget {
    return .{ .userdata = self, .drawFn = draw, .eventHandler = event };
}

fn event(raw: *anyopaque, ctx: *vxfw.EventContext, input: vxfw.Event) anyerror!void {
    const self: *Self = @ptrCast(@alignCast(raw));
    const mouse = switch (input) {
        .mouse => |value| value,
        else => return,
    };
    if (mouse.type != .press or mouse.button != .left) return;
    const hit = self.call_hit orelse return;
    const handler = self.view.on_group orelse return;
    if (mouse.row >= hit.rows) return;
    ctx.consumeAndRedraw();
    try handler.on_group(handler.userdata, ctx, hit.operation);
}

fn clockCall(self: *const Self) ?usize {
    const call = (self.view.work orelse return null).call orelse return null;
    for (self.view.live.entries[0..self.view.live.count], 0..) |shown, index| {
        if (shown.operation == call.operation and shown.ordinal == call.ordinal) return index;
    }
    return null;
}

/// The tail's one row while calls run: the newest call shown that still runs. While the work line names a running call
/// (the model waits on its tools) that call stands in when none shown still runs; any other work line (thinking, retrying)
/// takes the row itself, since calls running then are background ones. With no work at all the newest call shown is the row.
fn tailCall(self: *const Self) ?usize {
    if (self.view.work) |work| {
        if (work.call == null) return null;
        return self.newestRunning() orelse self.clockCall();
    }
    if (self.view.live.count == 0) return null;
    return self.newestRunning() orelse self.view.live.count - 1;
}

fn newestRunning(self: *const Self) ?usize {
    var index = self.view.live.count;
    while (index > 0) {
        index -= 1;
        if (self.view.live.entries[index].presentation.sign == .active) return index;
    }
    return null;
}

/// The rows the tail call's batch group shows at the top of the block: the members from rank `from` (ascending by ordinal,
/// ranked among the group's members shown) for `rows` rows. The tail call's rank is always inside that window.
const Group = struct { from: usize = 0, rows: usize = 0 };

const Plan = struct {
    /// The tail's call when it is a call (`tailCall`); otherwise the work line is the row.
    call: ?usize,
    group: Group = .{},
    work_row: bool,
    queued: bool,
    local_queued: bool,
    queued_note_rows: usize,
    bubble_height: usize = bubble_rows,

    fn rows(self: Plan) usize {
        return self.group.rows + @intFromBool(self.work_row) + bubbles(self) + self.queued_note_rows;
    }

    fn bubbles(self: Plan) usize {
        return self.bubble_height * (@as(usize, @intFromBool(self.queued)) + @intFromBool(self.local_queued));
    }
};

fn noteIndent(width: usize) usize {
    return if (width >= 4) 2 else 0;
}

fn notePiece(self: *const Self, text: []const u8, width: usize) usize {
    const length = session_line.fit(text, width, self.view.method).len;
    if (length == 0 or length == text.len) return length;
    if (text[length] == ' ') return length + 1;
    if (std.mem.lastIndexOfScalar(u8, text[0..length], ' ')) |space| {
        if (space != 0) return space + 1;
    }
    return length;
}

fn noteLead(self: *const Self, note: Say) usize {
    return session_line.cells(note.sign(), self.view.method);
}

fn noteRows(self: *const Self, width: usize) ?usize {
    const note = self.view.queued_note orelse return 0;
    const room = width -| noteIndent(width);
    var remaining = note.words;
    var count: usize = 0;
    while (remaining.len != 0) {
        const row_room = room -| (if (count == 0) self.noteLead(note) else 0);
        if (row_room == 0) return null;
        const length = self.notePiece(remaining, row_room);
        if (length == 0) return null;
        remaining = remaining[length..];
        count += 1;
    }
    return count;
}

/// The tail call's group at `call`, given `room` rows above the bubbles. Closed, the group is the call alone. Open, it is
/// every shown call of the same operation, the newest `room` of them; when the tail call is older than that window the
/// window starts at the tail call instead, so the tail's row always shows.
fn callGroup(self: *const Self, call: usize, room: usize) Group {
    const operation = self.view.live.entries[call].operation;
    var members: usize = 0;
    var position: usize = 0;
    for (self.view.live.entries[0..self.view.live.count], 0..) |shown, index| {
        if (shown.operation != operation) continue;
        if (index == call) position = members;
        members += 1;
    }
    const open = self.view.open_group == operation;
    const shown = if (open) @max(1, @min(members, room)) else 1;
    return .{ .from = @min(members - shown, position), .rows = shown };
}

fn plan(self: *const Self, height: usize, width: usize) Plan {
    const call = self.tailCall();
    var result: Plan = .{ .call = call, .work_row = self.view.work != null and call == null, .queued = self.view.queued != null, .local_queued = self.view.local_queued != null, .queued_note_rows = 0 };
    const note_rows = if (result.queued or result.local_queued) self.noteRows(width) orelse 0 else 0;
    // The tail row (a call's group or the work line) and the bubbles come first; the open group takes what is left of the
    // height above the bubbles, and the recovery note gets only what the group leaves.
    const tail = @as(usize, @intFromBool(call != null or result.work_row));
    if (tail + result.bubbles() + note_rows > height) result.bubble_height = 1;
    if (call) |index| result.group = self.callGroup(index, height -| result.bubbles());
    result.queued_note_rows = if (note_rows <= height -| result.rows()) note_rows else 0;
    return result;
}

pub fn rows(self: *const Self) u16 {
    return @intCast(self.plan(std.math.maxInt(u16), std.math.maxInt(u16)).rows());
}

fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *Self = @ptrCast(@alignCast(raw));
    self.call_hit = null;
    const max = ctx.max.size();
    const kept = self.plan(max.height, max.width);
    self.note_drawn = kept.queued_note_rows != 0;
    const work_row = kept.work_row;
    const total: u16 = @intCast(kept.rows());
    const height = @min(total, max.height);
    const surface = try vxfw.Surface.init(ctx.cell_arena, self.widget(), .{ .width = max.width, .height = height });
    @memset(surface.buffer, .{ .style = self.view.styles.normal });
    if (max.width == 0 or height == 0) return surface;
    const width = max.width;
    const skip = total - height;
    var index: u16 = 0;
    const clock = try ctx.arena.create([work_line.max_clock_bytes]u8);

    if (kept.call) |call| {
        // The group's members in ascending order from the top of the block; the tail call carries the work line's clock.
        const operation = self.view.live.entries[call].operation;
        var rank: usize = 0;
        for (0..self.view.live.count) |at| {
            if (self.view.live.entries[at].operation != operation) continue;
            defer rank += 1;
            if (rank < kept.group.from or rank >= kept.group.from + kept.group.rows) continue;
            defer index += 1;
            if (index < skip) continue;
            const row = index - skip;
            const buffer = try ctx.arena.create([session_view.Live.line_bytes]u8);
            const words = self.view.live.line(at, buffer, "") catch unreachable;
            const running = if (at == call) if (self.view.work) |work| work_line.clockText(clock, work.clock, .conversation, .unicode) else "" else "";
            const look = self.style(self.view.live.style(at));
            self.printFitted(surface, row, 0, fitWords(words, running, width, self.view.method), look, width);
        }
        self.call_hit = .{ .rows = kept.group.rows -| @as(usize, skip), .operation = operation };
    }
    if (self.view.work) |line| if (work_row) {
        defer index += 1;
        if (index >= skip) {
            const row = index - skip;
            const fitted = work_line.fit(clock, line, width, self.view.method);
            const words = switch (line.tone) {
                .normal => self.view.styles.normal,
                .quiet => self.view.styles.quiet,
                .attention => self.view.styles.attention,
            };
            var column: u16 = 0;
            if (fitted.mark.len != 0) {
                column = Chip.print(surface, self.view.method, column, row, fitted.mark, if (line.tone == .attention) self.view.styles.attention else self.view.styles.quiet, width);
                column = Chip.print(surface, self.view.method, column, row, " ", self.view.styles.normal, width);
            }
            self.printFitted(surface, row, column, fitted, words, width);
        }
    };
    for ([_]?queued_line.Waiting{ self.view.queued, self.view.local_queued }) |held| if (held) |waiting| {
        defer index += @intCast(kept.bubble_height);
        try self.drawBubble(ctx, surface, waiting, @as(i32, index) - skip, kept.bubble_height);
    };
    if (kept.queued_note_rows != 0) {
        const note = self.view.queued_note.?;
        var remaining = note.words;
        const indent: u16 = @intCast(noteIndent(width));
        var first = true;
        while (remaining.len != 0) {
            defer index += 1;
            const lead: u16 = if (first) @intCast(self.noteLead(note)) else 0;
            const length = self.notePiece(remaining, width -| indent -| lead);
            if (index >= skip) {
                const at = if (first) Chip.print(surface, self.view.method, indent, index - skip, note.sign(), self.view.styles.quiet, width) else indent;
                _ = Chip.print(surface, self.view.method, at, index - skip, remaining[0..length], self.view.styles.quiet, width);
            }
            first = false;
            remaining = remaining[length..];
        }
    }
    return surface;
}

fn drawBubble(self: *const Self, ctx: vxfw.DrawContext, surface: vxfw.Surface, waiting: queued_line.Waiting, top: i32, height: usize) std.mem.Allocator.Error!void {
    const width = surface.size.width;
    const room = ConversationViewport.box(width, ConversationViewport.bubble_text_width).text.width;
    const buffer = try ctx.arena.create([queued_line.bubble_capacity]u8);
    const text = queued_line.bubbleText(buffer, waiting.line, waiting.count, room, self.view.method);
    // The band is the feed's own User-message band, drawn by its owner with faint text; a one-row bubble shows only the band's text row.
    const document = try ctx.arena.create(BubbleDocument);
    document.* = .{ .width_method = self.view.method };
    // The line is plain and fits the fixed document, so nothing should refuse it; a refusal draws no bubble rather than a broken one.
    fill(document, text) catch return;
    const band_top = top + @as(i32, if (height == 1) 0 else 1);
    const band_rows: i32 = @intCast(@min(height, 3));
    const first = @max(band_top, 0);
    const last = @min(band_top + band_rows, @as(i32, surface.size.height));
    if (first >= last) return;
    var screen: vaxis.Screen = .{ .width = width, .height = surface.size.height, .width_method = self.view.method, .buf = surface.buffer };
    const whole: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = width, .height = screen.height, .screen = &screen };
    const window = whole.child(.{ .y_off = @intCast(first), .height = @intCast(last - first) });
    const skipped: u16 = @intCast(first - band_top + @as(i32, if (height == 1) 1 else 0));
    var plain = self.view.styles.normal;
    plain.dim = true;
    _ = document.draw(window, .{ .offset = 0, .row = skipped }, true, self.view.styles.colour, plain, self.view.styles.colours);
}

const BubbleDocument = ConversationViewport.Sized(queued_line.bubble_capacity + 16, true);

fn fill(document: *BubbleDocument, text: []const u8) !void {
    try document.append(TerminalText.user_message_on);
    try document.append(text);
    try document.append("\n" ++ TerminalText.user_message_off);
    try document.prepare();
}

const Fitted = struct { words: []const u8, cut: bool, clock: []const u8 };

fn printFitted(self: *const Self, surface: vxfw.Surface, row: u16, column: u16, fitted: anytype, words: vaxis.Style, width: u16) void {
    var at = Chip.print(surface, self.view.method, column, row, fitted.words, words, width);
    if (fitted.cut) at = Chip.print(surface, self.view.method, at, row, session_line.ellipsis, words, width);
    _ = Chip.print(surface, self.view.method, at, row, fitted.clock, self.view.styles.quiet, width);
}

fn fitWords(words: []const u8, clock: []const u8, width: u16, method: vaxis.gwidth.Method) Fitted {
    const words_cells = session_line.cells(words, method);
    const clock_cells = session_line.cells(clock, method);
    if (words_cells + clock_cells <= width) return .{ .words = words, .cut = false, .clock = clock };
    const ellipsis = session_line.cells(session_line.ellipsis, method);
    const kept_clock = if (clock_cells + ellipsis + 4 <= width) clock else "";
    const room = width -| session_line.cells(kept_clock, method);
    if (words_cells <= room) return .{ .words = words, .cut = false, .clock = kept_clock };
    const kept = session_line.fit(words, room -| ellipsis, method);
    return .{ .words = words[0..kept.len], .cut = room >= ellipsis, .clock = kept_clock };
}

fn style(self: *const Self, value: session_view.Style) vaxis.Style {
    return switch (value) {
        .normal => self.view.styles.normal,
        .user => self.view.styles.ink,
        .quiet => self.view.styles.quiet,
        .attention => self.view.styles.attention,
        .failure => self.view.styles.failure,
    };
}

/// A faded bubble of `height` rows from `top`: a ground row, then the feed's User-message band hugging `text` at the feed column's right edge,
/// its cells reversed (these tests draw without colour) and faint, `text` on its middle row; one row is the text row alone.
fn expectBubble(surface: vxfw.Surface, top: u16, height: usize, text: []const u8) !void {
    try expectBubbleIn(surface, top, height, text, .unicode);
}

/// `expectBubble` measured by `method`, the width method the bubble was drawn with.
fn expectBubbleIn(surface: vxfw.Surface, top: u16, height: usize, text: []const u8, method: vaxis.gwidth.Method) !void {
    const width = surface.size.width;
    const geometry = ConversationViewport.box(width, @intCast(session_line.cells(text, method)));
    const line: u16 = if (height == 1) top else top + 2;
    for (top..top + height) |at| {
        const row: u16 = @intCast(at);
        const tinted = height == 1 or row != top;
        for (0..width) |column| {
            const on_band = column >= geometry.band.x and column < geometry.band.x + geometry.band.width;
            const drawn = surface.readCell(@intCast(column), row).style;
            try std.testing.expectEqual(tinted and on_band, drawn.reverse and drawn.dim);
        }
        if (row != line) try std.testing.expectEqualStrings("", try rowText(surface, row));
    }
    const shown = try rowText(surface, line);
    try std.testing.expectEqualStrings(text, std.mem.trimStart(u8, shown, " "));
    try std.testing.expectEqual(geometry.text.x, shown.len - std.mem.trimStart(u8, shown, " ").len);
}

fn rowText(surface: vxfw.Surface, row: u16) ![]const u8 {
    const S = struct {
        var bytes: [512]u8 = undefined;
    };
    var out = std.Io.Writer.fixed(&S.bytes);
    var column: u16 = 0;
    while (column < surface.size.width) : (column += 1) {
        const cell = surface.readCell(column, row);
        if (cell.char.width == 0 and cell.char.grapheme.len == 0) continue;
        try out.writeAll(if (cell.char.grapheme.len == 0) " " else cell.char.grapheme);
        if (cell.char.width == 2) column += 1;
    }
    return std.mem.trimEnd(u8, out.buffered(), " ");
}

fn entry(operation: u64, ordinal: u64, description: []const u8, code: @import("protocol.zig").ToolPresentation.Code) session_view.Live.Entry {
    var value: session_view.Live.Entry = std.mem.zeroes(session_view.Live.Entry);
    value.operation = operation;
    value.ordinal = ordinal;
    value.presentation.code = code;
    value.presentation.sign = @import("tool_presentation.zig").signOf(code, .done);
    value.presentation.line = @import("tool_presentation.zig").Line.plain(description) catch unreachable;
    return value;
}

fn runningCallDomain() !void {
    const coloured: Styles = .{
        .normal = .{ .fg = .{ .index = 7 } },
        .ink = .{ .fg = .{ .index = 4 } },
        .quiet = .{ .fg = .{ .index = 8 } },
    };
    var block: Self = .{ .view = .{ .styles = coloured } };
    block.view.live.entries[0] = entry(7, 1, "Read src/overview_view.zig", .succeeded);
    block.view.live.entries[1] = entry(7, 2, "Run zig build test", .unresolved);
    block.view.live.entries[2] = entry(7, 3, "Run zig build test-store", .unresolved);
    block.view.live.count = 3;
    block.view.live.total = 5;
    block.view.work = .{ .mark = "◝", .tone = .normal, .words = "Run zig build test", .clock = .{ .elapsed = 42 }, .call = .{ .operation = 7, .ordinal = 2 } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 20 }, .cell_size = .{} };
    const drawn = try block.widget().draw(ctx);
    // The model waits on its tools: the tail is one row, the newest call still running, timed by the work line's clock; no count.
    try std.testing.expectEqual(@as(u16, 1), drawn.size.height);
    try std.testing.expectEqualStrings("◝ Run zig build test-store · 42s", try rowText(drawn, 0));
    try std.testing.expectEqual(@as(usize, 0), drawn.children.len);
    // Once that call finishes, the row is the newest call still running, with the line's call colours and a quiet clock.
    block.view.live.entries[2] = entry(7, 3, "Run zig build test-store", .succeeded);
    const older = try block.widget().draw(ctx);
    try std.testing.expectEqualStrings("◝ Run zig build test · 42s", try rowText(older, 0));
    try std.testing.expectEqual(vaxis.Color{ .index = 4 }, older.readCell(0, 0).style.fg);
    try std.testing.expectEqual(vaxis.Color{ .index = 4 }, older.readCell(2, 0).style.fg);
    try std.testing.expectEqual(vaxis.Color{ .index = 8 }, older.readCell(21, 0).style.fg);
    // With none running the named call stands in.
    block.view.live.entries[1] = entry(7, 2, "Run zig build test", .succeeded);
    try std.testing.expectEqualStrings("✓ Run zig build test · 42s", try rowText(try block.widget().draw(ctx), 0));
    block.view.live.entries[1] = entry(7, 2, "Run zig build test", .unresolved);
    // Without work the row is the newest call running, with no clock.
    const clocked = block.view.work;
    block.view.work = null;
    try std.testing.expectEqualStrings("◝ Run zig build test", try rowText(try block.widget().draw(ctx), 0));
    // Thinking while calls run: those run in the background, so the work line is the row.
    block.view.work = .{ .mark = "◝", .tone = .normal, .words = "Thinking", .clock = .{ .elapsed = 9 } };
    try std.testing.expectEqualStrings("◝ Thinking · 9s", try rowText(try block.widget().draw(ctx), 0));
    block.view.work = clocked;

    const widget_style = @import("widget_style.zig");
    block.view.styles = .{
        .normal = widget_style.of(.{ .depth = .none }, .{ .colour = .normal }),
        .ink = widget_style.of(.{ .depth = .none }, .{ .colour = .ink }),
        .quiet = widget_style.of(.{ .depth = .none }, .{ .colour = .quiet }),
        .attention = widget_style.of(.{ .depth = .none }, .{ .colour = .attention }),
        .failure = widget_style.of(.{ .depth = .none }, .{ .colour = .failure }),
    };
    const plain = try block.widget().draw(ctx);
    try std.testing.expectEqualStrings("◝ Run zig build test · 42s", try rowText(plain, 0));
    for (plain.buffer) |cell| {
        try std.testing.expectEqual(vaxis.Color.default, cell.style.fg);
        try std.testing.expectEqual(vaxis.Color.default, cell.style.bg);
    }
    block.view.styles = coloured;

    block.view.live = .{};
    block.view.work = .{ .mark = "◝", .tone = .normal, .words = "Thinking", .clock = .{ .elapsed = 12 } };
    block.view.queued = .{ .line = "also update docs/using-rui.md", .count = 1 };
    const waiting = try block.widget().draw(ctx);
    try std.testing.expectEqual(@as(u16, 5), waiting.size.height);
    try std.testing.expectEqualStrings("◝ Thinking · 12s", try rowText(waiting, 0));
    // Hand-computed: the block is the 80-cell feed column, so the 29-cell line's 33-cell band ends on its right edge, starting at 47, and its text starts at 49.
    try std.testing.expectEqualStrings("", try rowText(waiting, 1));
    try std.testing.expectEqual(@as(usize, 49), std.mem.indexOfNone(u8, try rowText(waiting, 3), " ").?);
    try expectBubble(waiting, 1, bubble_rows, "also update docs/using-rui.md");
    try std.testing.expectEqual(@as(usize, 0), waiting.children.len);

    block.view.work = .{ .mark = "◝", .tone = .attention, .words = "Rate limited", .clock = .{ .retry = .{ .attempt = 2, .seconds = 18 } } };
    const retry = try block.widget().draw(ctx);
    try std.testing.expectEqual(@as(u16, 5), retry.size.height);
    try std.testing.expectEqualStrings("◝ Rate limited · retry 2 in 18s", try rowText(retry, 0));

    block.view.work = null;
    block.view.queued = null;
    try std.testing.expectEqual(@as(u16, 0), (try block.widget().draw(ctx)).size.height);
}

fn narrowTailDomain() !void {
    var block: Self = .{};
    block.view.live.entries[0] = entry(7, 1, "Read src/overview_view.zig", .succeeded);
    block.view.live.entries[1] = entry(7, 2, "Run the whole store conformance suite on every dialect", .unresolved);
    block.view.live.count = 2;
    block.view.live.total = 30;
    block.view.work = .{ .mark = "◝", .tone = .normal, .words = "Run the whole store conformance suite on every dialect", .clock = .{ .elapsed = 61 }, .call = .{ .operation = 7, .ordinal = 2 } };
    block.view.queued = .{ .line = "and then summarize", .count = 3 };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const at = struct {
        fn draw(owner: *Self, allocator: std.mem.Allocator, width: u16, height: u16) !vxfw.Surface {
            return owner.widget().draw(.{ .arena = allocator, .cell_arena = allocator, .min = .{}, .max = .{ .width = width, .height = height }, .cell_size = .{} });
        }
    };
    // At 30 cells the call is cut to fit before its clock.
    const narrow = try at.draw(&block, arena.allocator(), 30, 20);
    try std.testing.expectEqualStrings("◝ Run the whole store… · 1m 1s", try rowText(narrow, 0));
    try std.testing.expectEqual(@as(usize, 0), narrow.children.len);
    try expectBubble(narrow, 1, bubble_rows, "3 · and then summarize");
    // Two rows: the call keeps its row and the bubble shrinks to its line.
    const short = try at.draw(&block, arena.allocator(), 30, 2);
    try std.testing.expectEqual(@as(u16, 2), short.size.height);
    try std.testing.expectEqualStrings(try rowText(narrow, 0), try rowText(short, 0));
    try expectBubble(short, 1, 1, "3 · and then summarize");
    // One row goes to the bubble, and the work line keeps the clock the call row would have carried.
    const one = try at.draw(&block, arena.allocator(), 30, 1);
    try std.testing.expectEqual(@as(u16, 1), one.size.height);
    try expectBubble(one, 0, 1, "3 · and then summarize");
    const work = block.view.work;
    block.view.work = null;
    // Without a clock the row is the newest call shown, cut to the width.
    const newest = try at.draw(&block, arena.allocator(), 20, 3);
    try std.testing.expectEqualStrings("◝ Run the whole sto…", try rowText(newest, 0));
    block.view.live.total = 30;
    block.view.work = work;
    for ([_]vxfw.Size{ .{ .width = 0, .height = 4 }, .{ .width = 1, .height = 1 }, .{ .width = 4, .height = 0 } }) |size| {
        const tiny = try block.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = size.width, .height = size.height }, .cell_size = .{} });
        try std.testing.expect(tiny.size.width <= size.width and tiny.size.height <= size.height);
    }
}

fn queuedRecoveryDomain() !void {
    var block: Self = .{
        .view = .{
            .work = .{ .mark = "◝", .tone = .normal, .words = "Thinking", .clock = .{ .elapsed = 1 } },
            .queued = .{ .line = "original", .count = 1 },
            .queued_note = .quiet("Rejected · /discard"),
        },
    };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]u16{ 2, 3, 5, 6 }) |height| {
        const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 46, .height = height }, .cell_size = .{} };
        const frame = try block.widget().draw(ctx);
        // The recovery note outranks the bubble's tinted rows: the bubble keeps them only when the note fits too.
        const bubble: usize = if (height >= 6) bubble_rows else 1;
        try std.testing.expect(std.mem.indexOf(u8, try rowText(frame, 0), "Thinking") != null);
        try expectBubble(frame, 1, bubble, "original");
        try std.testing.expectEqual(height != 2, block.noteVisible());
        if (height != 2) try std.testing.expectEqualStrings("  Rejected · /discard", try rowText(frame, @intCast(1 + bubble)));
        try std.testing.expectEqual(@as(u16, @intCast(@min(height, 1 + bubble + 1))), frame.size.height);
    }
}

fn separateQueueDomain() !void {
    var block: Self = .{
        .view = .{
            .work = .{ .mark = "◝", .tone = .normal, .words = "Thinking", .clock = .{ .elapsed = 1 } },
            .queued = .{ .line = "durable", .count = 3 },
            .local_queued = .{ .line = "local", .count = 1 },
            .queued_note = .quiet("Not confirmed · ctrl+r retries original"),
        },
    };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const identity = block.widget();
    const full = try block.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 20, .height = 12 }, .cell_size = .{} });
    try std.testing.expect(block.noteVisible());
    try std.testing.expectEqual(@as(u16, 12), full.size.height);
    try std.testing.expectEqualStrings("◝ Thinking · 1s", try rowText(full, 0));
    try expectBubble(full, 1, bubble_rows, "3 · durable");
    try expectBubble(full, 5, bubble_rows, "local");
    try std.testing.expectEqualStrings("  Not confirmed ·", try rowText(full, 9));
    try std.testing.expectEqualStrings("  ctrl+r retries", try rowText(full, 10));
    try std.testing.expectEqualStrings("  original", try rowText(full, 11));
    const short = try block.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 20, .height = 5 }, .cell_size = .{} });
    try std.testing.expect(!block.noteVisible());
    try std.testing.expectEqual(@as(u16, 3), short.size.height);
    try std.testing.expectEqualStrings("◝ Thinking · 1s", try rowText(short, 0));
    try expectBubble(short, 1, 1, "3 · durable");
    try expectBubble(short, 2, 1, "local");
    block.view.queued = null;
    block.view.queued_note = .quiet("Rejected · /discard");
    const rejected = try block.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 12, .height = 5 }, .cell_size = .{} });
    try expectBubble(rejected, 1, 1, "local");
    try std.testing.expectEqualStrings("  Rejected ·", try rowText(rejected, 2));
    try std.testing.expectEqualStrings("  /discard", try rowText(rejected, 3));
    try std.testing.expect(block.noteVisible());
    block.present(.{ .queued = .{ .line = "new", .count = 1 } });
    try std.testing.expect(!block.noteVisible());
    try std.testing.expect(identity.eql(block.widget()));
    const next = try block.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 20, .height = 6 }, .cell_size = .{} });
    try expectBubble(next, 0, bubble_rows, "new");
    try std.testing.expect(!block.noteVisible());
}

/// The bubble is measured, escaped and drawn under the session's one width method, so its band hugs the text it shows under either method,
/// including a joined emoji one method draws as a single cluster and the other spells out, and a cluster too large for any cell.
fn wideClusterDomain() !void {
    const cases = .{
        .{ "ok 🧑‍🧑‍🧑‍🧑‍🧑", .unicode, "ok 🧑‍🧑‍🧑‍🧑‍🧑" },
        .{ "ok 🧑‍🧑‍🧑‍🧑‍🧑", .wcwidth, "ok \\u{1f9d1}\\u{200d}\\u{1f9d1}\\u{200d}\\u{1f9d1}\\u{200d}…" },
        .{ "b" ++ "\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}!", .unicode, "\\u{62}\\u{301}×32!" },
        .{ "b" ++ "\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}!", .wcwidth, "\\u{62}\\u{301}×32!" },
    };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    inline for (cases) |case| {
        var block: Self = .{ .view = .{
            .method = case[1],
            .work = .{ .mark = "◝", .tone = .normal, .words = "Thinking", .clock = .{ .elapsed = 1 } },
            .queued = .{ .line = case[0], .count = 1 },
        } };
        const frame = try block.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 8 }, .cell_size = .{} });
        try expectBubbleIn(frame, 1, bubble_rows, case[2], case[1]);
    }
}

/// Every tail the Session can show, at every height: the tail is one row (the newest running call while the model waits on
/// tools, else the work line, else the newest call), the plan never outgrows a height that holds its required rows, and the
/// recovery note takes only what is left.
fn tailPriorityDomain() !void {
    var block: Self = .{};
    block.view.live.entries[0] = entry(7, 1, "Read src/overview_view.zig", .succeeded);
    block.view.live.entries[1] = entry(7, 2, "Run zig build test", .unresolved);
    const waiting: queued_line.Waiting = .{ .line = "and then summarize", .count = 1 };
    for ([_]enum { none, unclocked, clocked }{ .none, .unclocked, .clocked }) |calls| for ([_]bool{ false, true }) |working| {
        if (calls == .clocked and !working) continue;
        for ([_]bool{ false, true }) |queued| for ([_]bool{ false, true }) |local| for ([_]bool{ false, true }) |noted| {
            block.view.live.count = if (calls == .none) 0 else 2;
            block.view.live.total = block.view.live.count;
            block.view.work = if (!working) null else .{ .mark = "◝", .tone = .normal, .words = "Thinking", .clock = .{ .elapsed = 3 }, .call = if (calls == .clocked) .{ .operation = 7, .ordinal = 2 } else null };
            block.view.queued = if (queued) waiting else null;
            block.view.local_queued = if (local) waiting else null;
            block.view.queued_note = if (noted) .quiet("Rejected · /discard") else null;
            for (0..10) |height| {
                const kept = block.plan(height, 46);
                const tail = @as(usize, @intFromBool(kept.call != null)) + @intFromBool(kept.work_row);
                try std.testing.expectEqual(@as(usize, @intFromBool(working or calls != .none)), tail);
                // Waiting on tools, the row is the newest running call; thinking with calls running, the work line; idle, the newest call.
                if (calls == .clocked) try std.testing.expectEqual(@as(?usize, 1), kept.call);
                if (working and calls != .clocked) try std.testing.expect(kept.work_row);
                if (!working and calls != .none) try std.testing.expectEqual(@as(?usize, 1), kept.call);
                const required = tail + @intFromBool(queued) + @intFromBool(local);
                if (height >= required) try std.testing.expect(kept.rows() <= height);
                if (kept.queued_note_rows != 0) try std.testing.expect(kept.rows() <= height);
            }
        };
    };
}

fn toggledDomain() !void {
    try std.testing.expectEqual(@as(?u64, 7), toggled(null, 7));
    try std.testing.expectEqual(@as(?u64, 8), toggled(7, 8));
    try std.testing.expectEqual(@as(?u64, null), toggled(7, 7));
    try std.testing.expectEqual(@as(?u64, 7), toggled(null, 7));
}

/// The tail call's batch group, for every open state, group size, running member and height, with and without a bubble and
/// the recovery note. Closed, the tail call alone shows. Open, the group shows the newest members that fit above the bubbles,
/// ascending, and the tail call's row is among them; the note appears only when the whole plan fits; the tail's row carries
/// the work line's clock and is the only call row that does.
fn groupDomain() !void {
    const names = [_][]const u8{ "Read call one", "Read call two", "Read call three", "Read call four", "Read call five" };
    const waiting: queued_line.Waiting = .{ .line = "and then summarize", .count = 1 };
    for ([_]bool{ false, true }) |open| for (1..names.len + 1) |members| for (0..members + 1) |running| for (0..9) |height| for ([_]bool{ false, true }) |queued| for ([_]bool{ false, true }) |noted| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var block: Self = .{ .view = .{ .open_group = if (open) 7 else null } };
        // One call of another operation leads, so the group is picked by operation and not by position.
        block.view.live.entries[0] = entry(9, 1, "Grep other", .succeeded);
        for (0..members) |member| {
            const code: @import("protocol.zig").ToolPresentation.Code = if (member == running) .unresolved else .succeeded;
            block.view.live.entries[member + 1] = entry(7, @intCast(member + 2), names[member], code);
        }
        block.view.live.count = members + 1;
        block.view.live.total = members + 1;
        block.view.queued = if (queued) waiting else null;
        block.view.queued_note = if (noted) .quiet("Rejected · /discard") else null;
        // The tail is the running member; with none running it is the newest call.
        const tail_member = if (running < members) running else members - 1;
        const tail_index = tail_member + 1;
        const kept = block.plan(height, 46);
        try std.testing.expectEqual(@as(?usize, tail_index), kept.call);
        const position = tail_member;
        const group = kept.group;
        try std.testing.expect(group.rows >= 1 and group.rows <= members);
        try std.testing.expect(group.from <= position and position < group.from + group.rows);
        if (!open) {
            try std.testing.expectEqual(@as(usize, 1), group.rows);
            try std.testing.expectEqual(position, group.from);
        } else {
            const room = height -| kept.bubbles();
            try std.testing.expectEqual(@max(1, @min(members, room)), group.rows);
            try std.testing.expectEqual(@min(members - group.rows, position), group.from);
        }
        if (height >= 1 + kept.bubbles()) try std.testing.expect(kept.rows() <= height);
        if (kept.queued_note_rows != 0) try std.testing.expect(kept.rows() <= height);
        // The draw shows the window's members, ascending, from the top, with the tail's clock and the hit over them.
        if (height >= 1 + kept.bubbles()) {
            const drawn = try block.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 46, .height = @intCast(height) }, .cell_size = .{} });
            try std.testing.expectEqual(@as(u16, @intCast(@min(kept.rows(), height))), drawn.size.height);
            for (0..group.rows) |row| {
                const member = group.from + row;
                const mark: []const u8 = if (member == running) "◝" else "✓";
                var want: [64]u8 = undefined;
                const line = try std.fmt.bufPrint(&want, "{s} {s}", .{ mark, names[member] });
                try std.testing.expectEqualStrings(line, try rowText(drawn, @intCast(row)));
            }
            const hit = block.call_hit orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(group.rows, hit.rows);
            try std.testing.expectEqual(@as(u64, 7), hit.operation);
        }
    };
}

pub fn testActivityDomain() !void {
    try toggledDomain();
    try groupDomain();
    try tailPriorityDomain();
    try wideClusterDomain();
    try runningCallDomain();
    try narrowTailDomain();
    try queuedRecoveryDomain();
    try separateQueueDomain();
}
