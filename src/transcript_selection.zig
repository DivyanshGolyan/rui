const std = @import("std");
const vaxis = @import("vaxis");
const viewport = @import("ConversationViewport.zig");
const Hover = @import("widgets/Hover.zig");
const TerminalText = @import("TerminalText.zig");
const Document = viewport.Document;
const drag = @import("text_drag.zig");

const Spot = drag.Spot;
const Range = drag.Range;

pub const Row = RowFor(Document);

pub fn highlight(cells: []vaxis.Cell, columns: []const bool) void {
    std.debug.assert(cells.len == columns.len);
    for (cells, columns) |*cell, selected| if (selected) {
        cell.style.reverse = !cell.style.reverse;
    };
}

pub fn RowFor(comptime Doc: type) type {
    return struct {
        const Self = @This();
        document: *const Doc,
        cells: []const vaxis.Cell,
        line: ?viewport.SelectionLine,
        carried: bool = false,

        pub fn spot(self: Self, col: i32) Spot {
            const end = self.document.origin + self.document.text().len;
            if (self.line == null) return Spot.point(end);
            var spots: Spots = .init(self);
            var column: i32 = 0;
            var found: Spot = Spot.point(spots.boundary);
            while (spots.next()) |value| : (column += 1) {
                found = value;
                if (column >= col) return found;
            }
            return Spot.point(found.end);
        }

        pub fn covered(self: Self, range: Range, columns: []bool) void {
            @memset(columns, false);
            self.include(range, columns);
        }

        fn include(self: Self, range: Range, columns: []bool) void {
            if (range.from == range.to) return;
            if (self.line) |line| if (line.blank) {
                const at = self.document.origin + line.offset;
                if (range.covers(.{ .start = at, .end = at + 1 })) @memset(columns, true);
                return;
            };
            var spots: Spots = .init(self);
            for (columns) |*column| {
                if (range.covers(spots.next().?)) column.* = true;
            }
        }

        const Spots = struct {
            row: Self,
            boundary: u64,
            covered: usize = 0,
            cover: Spot = undefined,
            column: usize = 0,

            fn init(row: Self) Spots {
                const document = row.document;
                var result: Spots = .{
                    .row = row,
                    .boundary = document.origin + (if (row.line) |line| line.offset else document.text().len),
                };
                for (row.cells) |cell| {
                    const offset = document.cellOffset(cell) orelse continue;
                    if (document.selectable(offset)) {
                        result.boundary = document.origin + offset;
                        break;
                    }
                }
                return result;
            }

            fn next(self: *Spots) ?Spot {
                if (self.column == self.row.cells.len) return null;
                defer self.column += 1;
                const cell = self.row.cells[self.column];
                const document = self.row.document;
                if (document.cellOffset(cell)) |offset| {
                    self.covered = self.column + @max(cell.char.width, 1);
                    if (document.selectable(offset)) {
                        const at = document.origin + offset;
                        self.cover = .{ .start = at, .end = at + cell.char.grapheme.len };
                        self.boundary = self.cover.end;
                    } else self.cover = .point(self.boundary);
                    return self.cover;
                }
                if (self.column < self.covered) return self.cover;
                return .point(self.boundary);
            }
        };
    };
}

pub fn relative(document: anytype, at: u64) ?usize {
    if (at < document.origin) return null;
    const offset = at - document.origin;
    return if (offset <= document.text().len) @intCast(offset) else null;
}

fn retained(document: anytype, at: u64) usize {
    if (at <= document.origin) return 0;
    return @intCast(@min(at - document.origin, document.text().len));
}

const Grid = viewport.Grid;
const answer_grid = @import("answer_grid.zig");
const Run = @import("TranscriptRun.zig");

pub fn gridRow(rows: []const ?Grid.Row, y: usize) ?Grid.Row {
    return if (y < rows.len) rows[y] else null;
}

pub fn gridSpot(row: Grid.Row, col: i32) Spot {
    const first = row.fields[0];
    const last = row.fields[row.fields.len - 1];
    const left = @as(i32, first.left) - @intFromBool(row.bordered);
    if (col < left) return .point(row.table + first.content.start);
    if (col >= @as(i32, last.right) + @intFromBool(row.bordered)) return .point(row.table + last.content.end);
    for (row.fields, 0..) |field, i| {
        if (col > field.right) continue;
        var hit: Spot = .point(row.table + field.content.end);
        if (row.rule != .bottom) {
            if (row.rule != .body or col < field.left) {
                hit = .point(row.table + field.content.start);
            } else for (row.glyphs) |glyph| {
                if (glyph.x < field.left or glyph.x >= field.right) continue;
                const start = row.table + glyph.content.start;
                if (col < glyph.x) {
                    hit = .point(start);
                    break;
                }
                hit = if (col < glyph.x + glyph.width) .{ .start = start, .end = row.table + glyph.content.end } else .point(row.table + glyph.content.end);
                if (hit.start != hit.end) break;
            }
        }
        hit.field = .{
            .table = row.table,
            .fingerprint = row.fingerprint,
            .row = row.index,
            .column = @intCast(row.first + i),
            .handle = if (row.rule == .top) .columns else if (col < first.left) .rows else .text,
        };
        return hit;
    }
    unreachable;
}

const Rectangle = struct {
    table: u64,
    top: u16,
    bottom: u16,
    left: u16,
    right: u16,

    fn includes(self: Rectangle, y: usize, x: usize) bool {
        return y >= self.top and y <= self.bottom and x >= self.left and x <= self.right;
    }
};

const Subject = union(enum) { text: Range, cells: Rectangle };
const empty_span: Range = .{ .from = 0, .to = 0 };
pub const Lines = [2]Range;

pub const Selection = struct {
    before: Lines = @splat(empty_span),
    body: Subject = .{ .text = empty_span },
    after: Lines = @splat(empty_span),

    pub fn ordered(document: anytype, before: Lines, range: Range, after: Lines) Selection {
        const context: Context = .{ .before = hasText(&before), .after = hasText(&after) };
        return .{ .before = before, .body = .{ .text = resolveText(document, range, context) }, .after = after };
    }

    pub fn covered(self: Selection, row: anytype, grid: ?Grid.Row, columns: []bool) void {
        @memset(columns, false);
        if (grid) |band| {
            if (band.rule != .body) return;
            switch (self.body) {
                .text => |range| for (band.glyphs) |glyph| {
                    if (range.covers(.{ .start = band.table + glyph.content.start, .end = band.table + glyph.content.end })) @memset(columns[glyph.x..][0..glyph.width], true);
                },
                .cells => |rect| if (rect.table == band.table) {
                    for (band.fields, 0..) |field, i| {
                        if (rect.includes(band.index, band.first + i)) @memset(columns[field.left..field.right], true);
                    }
                },
            }
        } else if (self.body == .text) {
            if (!row.carried) row.include(self.body.text, columns);
            for (self.before) |span| row.include(span, columns);
            for (self.after) |span| row.include(span, columns);
        }
    }
};

fn tableRun(document: anytype, at: u64) ?Run {
    const start = relative(document, at) orelse return null;
    const run = document.textRun();
    if (run.mark(start) == null) return null;
    return run.slice(start, document.lineEnd(start));
}

pub fn valid(document: anytype, spot: Spot) bool {
    const field = spot.field orelse return true;
    const run = tableRun(document, field.table) orelse return false;
    return answer_grid.fingerprint(run.bytes, run.styles) == field.fingerprint and spot.start >= field.table and spot.end <= field.table + run.bytes.len;
}

pub fn selection(document: anytype, anchor: Spot, head: Spot) ?Selection {
    return .{ .body = subject(document, anchor, head) orelse return null };
}

fn subject(document: anytype, anchor: Spot, head: Spot) ?Subject {
    if (!valid(document, anchor)) return null;
    if (anchor.field) |a| if (head.field) |b| {
        if (a.table == b.table) {
            if (a.fingerprint != b.fingerprint) return null;
            if (a.row == b.row and a.column == b.column and a.handle == .text) return .{ .text = resolveText(document, .of(anchor, head), .{}) };
            return .{ .cells = .{
                .table = a.table,
                .top = if (a.handle == .columns) 0 else @min(a.row, b.row),
                .bottom = if (a.handle == .columns) std.math.maxInt(u16) else @max(a.row, b.row),
                .left = if (a.handle == .rows) 0 else @min(a.column, b.column),
                .right = if (a.handle == .rows) std.math.maxInt(u16) else @max(a.column, b.column),
            } };
        }
    };
    if (!valid(document, head)) return null;
    return .{ .text = resolveText(document, .of(anchor, head), .{}) };
}

const Context = struct { before: bool = false, after: bool = false };

fn resolveText(document: anytype, range: Range, context: Context) Range {
    var first = retained(document, range.from);
    var last = retained(document, range.to);
    const text = document.text();
    if (!context.before) {
        while (first < last and (text[first] == '\n' or !document.selectable(first))) first += 1;
    }
    if (!context.after) {
        while (first < last and (text[last - 1] == '\n' or !document.selectable(last - 1))) last -= 1;
    }
    return .{ .from = document.origin + first, .to = document.origin + last };
}

pub fn linkOffset(document: anytype, cell: vaxis.Cell) ?usize {
    return linkGlyph(document, document.cellOffset(cell));
}

fn linkGlyph(document: anytype, offset: ?usize) ?usize {
    const at = offset orelse return null;
    const byte = document.shownByte(at) orelse return null;
    return if (byte == ' ') null else at;
}

pub fn opens(document: anytype, spot: Spot) ?[]const u8 {
    if (spot.start == spot.end) return null;
    const offset = linkGlyph(document, relative(document, spot.start)) orelse return null;
    return document.sessionAt(offset);
}

pub const PeerHover = struct {
    occurrence: ?[*]const u8 = null,

    pub fn row(self: *PeerHover, document: anytype, cells: []const vaxis.Cell, index: usize, hover: *const Hover, targets: *std.ArrayList(Hover.Rect), arena: std.mem.Allocator) !void {
        var col: usize = 0;
        while (col < cells.len) {
            const occurrence = hit(document, cells[col]) orelse {
                col += 1;
                continue;
            };
            const start = col;
            while (true) {
                col = @min(cells.len, col + @max(cells[col].char.width, 1));
                if (col == cells.len or hit(document, cells[col]) != occurrence) break;
            }
            const rect: Hover.Rect = .{ .row = @intCast(index), .col = @intCast(start), .width = @intCast(col - start) };
            try targets.append(arena, rect);
            if (hover.contains(rect)) self.occurrence = occurrence;
        }
    }

    pub fn paint(self: PeerHover, surface: vaxis.vxfw.Surface) void {
        const occurrence = self.occurrence orelse return;
        const width = surface.size.width;
        for (0..surface.size.height) |index| {
            const cells = surface.buffer[index * width ..][0..width];
            for (cells, 0..) |cell, col| {
                if (cellOccurrence(cell) != occurrence) continue;
                const end = @min(width, col + @max(cell.char.width, 1));
                for (cells[col..end]) |*painted| painted.style = Hover.underlined(painted.style);
            }
        }
    }

    fn hit(document: anytype, cell: vaxis.Cell) ?[*]const u8 {
        const occurrence = cellOccurrence(cell) orelse return null;
        return if (linkOffset(document, cell) != null) occurrence else null;
    }

    fn cellOccurrence(cell: vaxis.Cell) ?[*]const u8 {
        return if (cell.link.uri.len == 0 and cell.link.params.len != 0) cell.link.params.ptr else null;
    }
};

pub const Copy = union(enum) {
    nothing,
    text: struct { bytes: []u8, lines: usize },
};

pub const Format = enum { clipboard, quote };

const Export = struct {
    bytes: std.ArrayList(u8) = .empty,
    gpa: std.mem.Allocator,
    format: Format,

    fn write(self: *Export, document: anytype, start: usize, end: usize, escape: bool) !void {
        for (start..end) |i| {
            const byte = document.shownByte(i) orelse continue;
            if (escape and (byte == '|' or byte == '\\')) try self.bytes.append(self.gpa, '\\');
            try self.bytes.append(self.gpa, byte);
        }
    }

    fn grid(self: *Export, document: anytype, run: Run, selected: Subject) !void {
        var cells: answer_grid.Cells = .{ .bytes = run.bytes };
        var count: usize = 0;
        while (cells.next(run)) |cell| count = @max(count, cell.column + 1);
        const offset: usize = @intCast(run.origin - document.origin);
        const pipes = self.format == .quote and (selected == .cells or (selected.text.from <= run.origin and selected.text.to >= run.origin + run.bytes.len));
        cells = .{ .bytes = run.bytes };
        var next = cells.next(run);
        var y: usize = 0;
        var started = false;
        while (next != null) : (y += 1) {
            var fields: usize = 0;
            for (0..count) |x| {
                const cell = if (next != null and next.?.column == x) next else null;
                if (cell != null) next = cells.next(run);
                const end = if (cell) |value| value.end else if (next) |value| value.start - 1 else run.bytes.len;
                const start = if (cell) |value| value.start else end;
                var from = start;
                var to = end;
                switch (selected) {
                    .cells => |rect| if (!rect.includes(y, x)) continue,
                    .text => |range| {
                        if (start == end) {
                            const point = run.origin + start;
                            if (point < range.from or point > range.to) continue;
                            if (cell == null and (fields == 0 or (point == range.to and range.from > run.origin))) continue;
                        } else if (!range.covers(.{ .start = run.origin + start, .end = run.origin + end })) continue;
                        from = @max(start, range.from -| run.origin);
                        to = @min(end, range.to -| run.origin);
                    },
                }
                if (fields == 0) {
                    if (started) try self.bytes.append(self.gpa, '\n');
                    started = true;
                    if (pipes) try self.bytes.append(self.gpa, '|');
                } else if (!pipes) try self.bytes.append(self.gpa, '\t');
                if (pipes) try self.bytes.append(self.gpa, ' ');
                try self.write(document, offset + from, offset + to, pipes);
                if (pipes) try self.bytes.appendSlice(self.gpa, " |");
                fields += 1;
            }
            if (pipes and y == 0 and fields > 0) {
                try self.bytes.appendSlice(self.gpa, "\n|");
                for (0..fields) |_| try self.bytes.appendSlice(self.gpa, " --- |");
            }
        }
    }

    fn rangeText(self: *Export, document: anytype, range: Range) !void {
        const from = retained(document, range.from);
        const to = retained(document, range.to);
        if (from >= to) return;
        try self.bytes.ensureTotalCapacity(self.gpa, to - from);
        const run = document.textRun();
        var start = from;
        var search = from;
        while (std.mem.indexOfScalarPos(u8, run.bytes[0..to], search, '\t')) |at| {
            search = at + 1;
            if (run.mark(at) == null) continue;
            const start_of_line = if (std.mem.lastIndexOfScalar(u8, run.bytes[0..at], '\n')) |i| i + 1 else 0;
            const line = document.tableStart(start_of_line) orelse continue;
            const end = document.lineEnd(at);
            if (start < line) try self.write(document, start, line, false);
            try self.grid(document, run.slice(line, end), .{ .text = range });
            start = @min(end, to);
            search = start;
        }
        if (start < to) try self.write(document, start, to, false);
    }

    fn lines(self: *Export, document: anytype, spans: []const Range) !void {
        for (spans) |span| {
            if (span.from == span.to) continue;
            if (self.bytes.items.len != 0 and self.bytes.items[self.bytes.items.len - 1] != '\n') try self.bytes.append(self.gpa, '\n');
            try self.rangeText(document, span);
        }
    }

    fn text(self: *Export, document: anytype, selected: Selection, gaps: []const Range) !void {
        const range = selected.body.text;
        try self.lines(document, &selected.before);
        const before = self.bytes.items.len;
        if (before != 0) try self.bytes.append(self.gpa, '\n');
        const start = self.bytes.items.len;
        var rest = range;
        for (gaps) |gap| {
            if (gap.from > rest.from) {
                const part: Range = .{ .from = rest.from, .to = gap.from };
                try self.rangeText(document, resolveText(document, part, .{ .before = self.bytes.items.len != 0, .after = gap.to < range.to or hasText(&selected.after) }));
            }
            rest.from = gap.to;
        }
        if (rest.from < rest.to) {
            try self.rangeText(document, if (gaps.len == 0) rest else resolveText(document, rest, .{ .before = self.bytes.items.len != 0, .after = hasText(&selected.after) }));
        }
        if (self.bytes.items.len == start) self.bytes.items.len = before;
        try self.lines(document, &selected.after);
    }
};

fn hasText(spans: []const Range) bool {
    for (spans) |span| if (span.from < span.to) return true;
    return false;
}

pub fn extract(gpa: std.mem.Allocator, document: anytype, selected: Selection, format: Format, gaps: []const Range) !Copy {
    var out: Export = .{ .gpa = gpa, .format = format };
    defer out.bytes.deinit(gpa);
    switch (selected.body) {
        .text => try out.text(document, selected, gaps),
        .cells => |rect| try out.grid(document, tableRun(document, rect.table) orelse return .nothing, selected.body),
    }
    if (out.bytes.items.len == 0 and selected.body == .text) return .nothing;
    const bytes = try out.bytes.toOwnedSlice(gpa);
    var lines: usize = 1 + std.mem.count(u8, bytes, "\n");
    if (selected.body == .text and std.mem.endsWith(u8, bytes, "\n")) lines -= 1;
    return .{ .text = .{ .bytes = bytes, .lines = lines } };
}

pub fn copy(gpa: std.mem.Allocator, document: anytype, range: Range) !Copy {
    return extract(gpa, document, .{ .body = .{ .text = range } }, .clipboard, &.{});
}

pub fn notice(result: Copy, buffer: *[64]u8) ?[]const u8 {
    return switch (result) {
        .nothing => null,
        .text => |text| std.fmt.bufPrint(buffer, "Sent {d} line{s} to clipboard", .{ text.lines, if (text.lines == 1) "" else "s" }) catch unreachable,
    };
}

fn layOut(document: anytype, first: viewport.Position, width: u16, count: u16, cells: []vaxis.Cell) void {
    @memset(cells, .{});
    var screen: vaxis.Screen = .{ .width = width, .height = count, .width_method = .unicode, .buf = cells };
    const window: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = width, .height = count, .screen = &screen };
    _ = document.draw(window, first, true, false, .{}, .{});
}

fn rowColumnsMap() !void {
    const document = try std.testing.allocator.create(Document);
    defer std.testing.allocator.destroy(document);
    document.* = .{};
    try document.append(TerminalText.leader_on ++ "◝" ++ TerminalText.leader_off ++ " 雪 fall fast\n\nend");
    try document.prepare();
    var cells: [10 * 4]vaxis.Cell = undefined;
    layOut(document, .{}, 10, 4, &cells);
    const text = document.text();
    const snow = std.mem.indexOf(u8, text, "雪").?;
    const fast = std.mem.indexOf(u8, text, "fast").?;
    const first: Row = .{ .document = document, .cells = cells[0..10], .line = .{ .offset = 0 } };
    try std.testing.expectEqual(Spot{ .start = snow, .end = snow + "雪".len }, first.spot(2));
    try std.testing.expectEqual(Spot{ .start = snow, .end = snow + "雪".len }, first.spot(3));
    try std.testing.expectEqual(Spot.point(fast), first.spot(20));
    const wrapped: Row = .{ .document = document, .cells = cells[10..20], .line = .{ .offset = 0 } };
    try std.testing.expectEqual(Spot.point(fast), wrapped.spot(0));
    try std.testing.expectEqual(Spot{ .start = fast, .end = fast + 1 }, wrapped.spot(2));
    const empty: Row = .{ .document = document, .cells = cells[20..30], .line = .{ .offset = fast + "fast\n".len, .blank = true } };
    try std.testing.expectEqual(Spot.point(fast + "fast\n".len), empty.spot(4));
    const below: Row = .{ .document = document, .cells = cells[30..40], .line = null };
    try std.testing.expectEqual(Spot.point(text.len), below.spot(0));
    var columns: [10]bool = undefined;
    const range = Range.of(first.spot(2), wrapped.spot(2));
    first.covered(range, &columns);
    try std.testing.expectEqualSlices(bool, &.{ false, false, true, true, true, true, true, true, true, true }, &columns);
    wrapped.covered(range, &columns);
    try std.testing.expectEqualSlices(bool, &.{ false, false, true, false, false, false, false, false, false, false }, &columns);
    empty.covered(range, &columns);
    try std.testing.expectEqualSlices(bool, &@as([10]bool, @splat(false)), &columns);
}

test "SUI-145 transcript projection leaves generated padding unselected and preserves authored blank rows" {
    try rowColumnsMap();
    const testing = std.testing;
    const DocumentType = viewport.Sized(256, true);
    var document: DocumentType = .{};
    try document.append(TerminalText.user_message_on ++ "UserAlpha\n\nAnswerBeta" ++ TerminalText.user_message_off);
    try document.prepare();
    const SelectionRow = RowFor(@TypeOf(document));
    const width: u16 = 46;
    const height: u16 = 8;
    const layout: viewport.Layout = .{ .width = width, .method = .unicode };
    var cells: [46 * 8]vaxis.Cell = @splat(.{});
    var screen: vaxis.Screen = .{ .width = width, .height = height, .width_method = .unicode, .buf = &cells };
    const window: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = width, .height = height, .screen = &screen };
    _ = document.draw(window, .{}, true, false, .{}, .{});
    const blank_line = document.lineEnd(0) + 1;
    var rows = document.rowsFrom(layout, .{});
    const all: Range = .{ .from = document.origin, .to = document.origin + document.text().len };
    var saw_text = false;
    var saw_blank = false;
    var columns: [46]bool = undefined;
    for (0..height) |row_index| {
        const position = rows.next() orelse break;
        const row_cells = cells[row_index * width ..][0..width];
        const row: SelectionRow = .{ .document = &document, .cells = row_cells, .line = document.selectionLine(layout, position) };
        row.covered(all, &columns);
        if (position.offset == 0) {
            var text_column: ?usize = null;
            for (row_cells, 0..) |cell, column| if (std.mem.eql(u8, cell.char.grapheme, "U")) {
                text_column = column;
                break;
            };
            if (text_column) |column| {
                saw_text = true;
                try testing.expectEqual(@as(usize, 34), column);
                for (row_cells[0..column]) |cell| try testing.expectEqual(@as(?usize, null), document.cellOffset(cell));
                for (columns[0..column]) |selected| try testing.expect(!selected);
                try testing.expect(columns[column]);
            }
        }
        if (position.offset == blank_line) {
            saw_blank = true;
            const blank_boundary = row.spot(0);
            try testing.expectEqual(Spot.point(document.origin + blank_line), blank_boundary);
            try testing.expect(!all.covers(blank_boundary));
            try testing.expect(columns[0]);
        }
    }
    try testing.expect(saw_text and saw_blank);
    const range: Range = .{ .from = 4, .to = 9 };
    try testing.expect(range.covers(.{ .start = 3, .end = 5 }));
    try testing.expect(range.covers(.{ .start = 8, .end = 10 }));
}

test "a release copies the shown text with its line count, across the retained document" {
    const gpa = std.testing.allocator;
    const document = try gpa.create(Document);
    defer gpa.destroy(document);
    document.* = .{};
    try document.append("one\ntwo\nthree\n");
    var buffer: [64]u8 = undefined;
    const cases = [_]struct { from: u64, to: u64, text: []const u8, notice: []const u8 }{
        .{ .from = 0, .to = 3, .text = "one", .notice = "Sent 1 line to clipboard" },
        .{ .from = 0, .to = 4, .text = "one\n", .notice = "Sent 1 line to clipboard" },
        .{ .from = 2, .to = 9, .text = "e\ntwo\nt", .notice = "Sent 3 lines to clipboard" },
    };
    for (cases) |case| {
        const result = try copy(gpa, document, .{ .from = case.from, .to = case.to });
        defer gpa.free(result.text.bytes);
        try std.testing.expectEqualStrings(case.text, result.text.bytes);
        try std.testing.expectEqualStrings(case.notice, notice(result, &buffer).?);
    }
    try std.testing.expectEqual(Copy.nothing, try copy(gpa, document, .{ .from = 5, .to = 5 }));
    try std.testing.expectEqual(@as(?[]const u8, null), notice(.nothing, &buffer));
    document.discardFront(8);
    try std.testing.expectEqual(Copy.nothing, try copy(gpa, document, .{ .from = 0, .to = 4 }));
    const across = try copy(gpa, document, .{ .from = 2, .to = 10 });
    defer gpa.free(across.text.bytes);
    try std.testing.expectEqualStrings("th", across.text.bytes);
    document.clear();
    for (0..150) |_| try document.append(&@as([1000]u8, @splat('x')));
    try document.append("雪");
    const whole = try copy(gpa, document, .{ .from = 0, .to = document.length });
    defer gpa.free(whole.text.bytes);
    try std.testing.expectEqualStrings(document.text(), whole.text.bytes);
    try std.testing.expectEqualStrings("Sent 1 line to clipboard", notice(whole, &buffer).?);
}

test "only a click on a peer's name opens its Session" {
    const document = try std.testing.allocator.create(Document);
    defer std.testing.allocator.destroy(document);
    document.* = .{};
    try document.append("\x1b[2;8m← Received message from " ++ TerminalText.link_open ++ TerminalText.session_link ++ "k7m2qx" ++ TerminalText.link_end ++ "\x1b[4mPlan" ++ TerminalText.link_close ++ "\x1b[0m\n");
    const at = std.mem.indexOf(u8, document.text(), "Plan").?;
    try std.testing.expectEqualStrings("k7m2qx", opens(document, .{ .start = at + 3, .end = at + 4 }).?);
    try std.testing.expectEqual(@as(?[]const u8, null), opens(document, Spot.point(at)));
    try std.testing.expectEqual(@as(?[]const u8, null), opens(document, .{ .start = at - 1, .end = at }));
}

test "copying code across wrapped and blank band rows contains only code text" {
    const gpa = std.testing.allocator;
    const document = try gpa.create(Document);
    defer gpa.destroy(document);
    document.* = .{};
    const text = "abcdefghijkl\n\nz\n";
    const stream = "\x1b[40mabcdefghijkl\n\x1b[0m\x1b[40m\n\x1b[0m\x1b[40mz\n\x1b[0m";
    for (stream) |byte| try document.append(&.{byte});
    try document.prepare();
    try std.testing.expectEqualStrings(text, document.text());
    for (1..17) |width_value| {
        const width: u16 = @intCast(width_value);
        const rows: usize = (12 + width_value - 1) / width_value + 2;
        const cells = try gpa.alloc(vaxis.Cell, width_value * rows);
        defer gpa.free(cells);
        layOut(document, .{}, width, @intCast(rows), cells);
        const first: Row = .{ .document = document, .cells = cells[0..width], .line = .{ .offset = 0 } };
        const last: Row = .{ .document = document, .cells = cells[(rows - 1) * width ..], .line = .{ .offset = text.len - 2 } };
        const result = try copy(gpa, document, Range.of(first.spot(0), last.spot(0)));
        defer gpa.free(result.text.bytes);
        try std.testing.expectEqualStrings("abcdefghijkl\n\nz", result.text.bytes);
        try std.testing.expectEqual(@as(usize, 3), result.text.lines);
        const whole = try copy(gpa, document, .{ .from = 0, .to = document.text().len });
        defer gpa.free(whole.text.bytes);
        try std.testing.expectEqualStrings(text, whole.text.bytes);
    }
}

test "selection contrasts with sent bands and padding at both widths" {
    const testing = std.testing;
    for ([_]u16{ 46, 140 }) |width| for ([_]bool{ false, true }) |colour| for ([_]bool{ false, true }) |wrapped| {
        const base: u16 = if (!wrapped) (if (width == 46) 39 else 133) else (if (width == 46) 2 else 82);
        var document: viewport.Sized(1024, true) = .{};
        try document.append(TerminalText.user_message_on);
        const count: usize = if (!wrapped) 5 else if (width == 46) 75 else 265;
        for (0..count) |_| try document.append("x");
        try document.append("\n" ++ TerminalText.user_message_off);
        try document.prepare();
        const layout: viewport.Layout = .{ .width = width, .method = .unicode };
        const height = document.lineRows(layout, 0);
        try testing.expectEqual(@as(u16, if (!wrapped) 3 else if (width == 46) 4 else 7), height);
        var cells: [140 * 8]vaxis.Cell = @splat(.{});
        var screen: vaxis.Screen = .{ .width = width, .height = height, .width_method = .unicode, .buf = cells[0 .. @as(usize, width) * height] };
        const window: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = width, .height = height, .screen = &screen };
        const colours: viewport.Colours = .{ .user_band = .{ .index = 2 }, .no_depth = !colour };
        _ = document.draw(window, .{}, true, true, .{}, colours);
        var positions = document.rowsFrom(layout, .{});
        const all: Range = .{ .from = document.origin, .to = document.origin + document.text().len };
        var columns: [140]bool = undefined;
        for (0..height) |row_index| {
            const position = positions.next().?;
            const row_cells = cells[row_index * width ..][0..width];
            const row: RowFor(@TypeOf(document)) = .{ .document = &document, .cells = row_cells, .line = document.selectionLine(layout, position) };
            row.covered(all, columns[0..width]);
            const old = row_cells[base].style.reverse;
            try testing.expectEqual(!colour, old);
            if (position.row == 0) {
                try testing.expectEqual(@as(?usize, null), document.cellOffset(row_cells[base]));
                try testing.expectEqual(@as(?usize, null), document.cellOffset(row_cells[base + 4]));
                const cap_point = row.spot(0);
                try testing.expectEqual(Spot.point(document.origin), cap_point);
                try testing.expect(!all.covers(cap_point));
                try testing.expect(!columns[base] and !columns[base + 4]);
            } else if (position.row == 1) {
                try testing.expectEqual(@as(?usize, 0), document.cellOffset(row_cells[base]));
                try testing.expect(document.selectable(0));
                const padding_point = row.spot(base - 1);
                try testing.expectEqual(Spot.point(document.origin), padding_point);
                try testing.expect(!all.covers(padding_point));
                try testing.expect(all.covers(row.spot(base)));
                try testing.expect(!columns[base - 1] and columns[base]);
            } else if (position.row + 1 == height) {
                for (columns[0..width]) |selected| try testing.expect(!selected);
            } else {
                const interior_point = row.spot(base);
                try testing.expect(interior_point.start > all.from and interior_point.start < all.to);
                try testing.expect(all.covers(interior_point));
                try testing.expect(columns[base] and columns[base + 4]);
            }
            var reverse_before: [140]bool = undefined;
            for (row_cells, 0..) |cell, column| reverse_before[column] = cell.style.reverse;
            columns[base + 1] = false;
            highlight(row_cells, columns[0..width]);
            for (row_cells, 0..) |cell, column| {
                const expected = if (columns[column]) !reverse_before[column] else reverse_before[column];
                try testing.expectEqual(expected, cell.style.reverse);
            }
        }
    };
}

fn expectSentBubbleCopy(width: u16, body: []const u8, band_x: u16, band_w: u16, expected: []const u8) !void {
    const testing = std.testing;
    var document: viewport.Sized(1024, true) = .{};
    try document.append(TerminalText.user_message_on);
    try document.append(body);
    try document.append("\n" ++ TerminalText.user_message_off);
    try document.prepare();
    const layout: viewport.Layout = .{ .width = width, .method = .unicode };
    var counted = document.rowsFrom(layout, .{});
    var height: u16 = 0;
    while (counted.next()) |_| height += 1;
    const cells = try testing.allocator.alloc(vaxis.Cell, @as(usize, width) * @as(usize, height));
    defer testing.allocator.free(cells);
    @memset(cells, .{});
    var screen: vaxis.Screen = .{ .width = width, .height = height, .width_method = .unicode, .buf = cells };
    const window: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = width, .height = height, .screen = &screen };
    _ = document.draw(window, .{}, true, true, .{}, .{ .user_band = .{ .index = 2 } });
    var positions = document.rowsFrom(layout, .{});
    var start: Spot = undefined;
    var end: Spot = undefined;
    for (0..height) |row_index| {
        const position = positions.next().?;
        const row: RowFor(@TypeOf(document)) = .{ .document = &document, .cells = cells[row_index * @as(usize, width) ..][0..width], .line = document.selectionLine(layout, position) };
        if (row_index == 0 or row_index == height - 1) {
            const cap = row.spot(@as(i32, band_x) + 2);
            try testing.expect(cap.start == cap.end);
        } else {
            const margin = row.spot(@as(i32, band_x) - 1);
            const first_text = row.spot(@as(i32, band_x) + 2);
            try testing.expect(margin.start == margin.end);
            try testing.expectEqual(first_text.start, margin.start);
        }
        if (row_index == 1) start = row.spot(@as(i32, band_x) + 2);
        if (row_index == height - 2) end = row.spot(@as(i32, band_x) + band_w - 1);
    }
    const result = try copy(testing.allocator, &document, .of(start, end));
    try testing.expect(result == .text);
    defer testing.allocator.free(result.text.bytes);
    try testing.expectEqualStrings(expected, result.text.bytes);
}

test "selecting a sent bubble copies its shown text" {
    const long = @as([72]u8, @splat('x'));
    const cases = [_]struct { width: u16, lines_x: u16, long_x: u16, long_w: u16, cjk_x: u16 }{
        .{ .width = 40, .lines_x = 18, .long_x = 0, .long_w = 40, .cjk_x = 28 },
        .{ .width = 160, .lines_x = 138, .long_x = 100, .long_w = 60, .cjk_x = 148 },
    };
    for (cases) |case| {
        try expectSentBubbleCopy(case.width, "first\nsecond longer line", case.lines_x, 22, "first\nsecond longer line");
        try expectSentBubbleCopy(case.width, &long, case.long_x, case.long_w, &long);
        try expectSentBubbleCopy(case.width, "漢字仮名", case.cjk_x, 12, "漢字仮名");
    }
}

fn testBandCopy() !void {
    const testing = std.testing;
    for ([_]u16{ 46, 140 }) |width| for ([_]u8{ 0, 1, 2 }) |depth| for ([_]bool{ false, true }) |unicode_caps| {
        const method: vaxis.gwidth.Method = if (unicode_caps) .unicode else .wcwidth;
        var document: viewport.Sized(1024, true) = .{ .width_method = method };
        try document.append(TerminalText.user_message_on ++ "\x1b[8m14:20\x1b[0mshort\n" ++ TerminalText.user_message_off ++
            TerminalText.user_message_on);
        const count: usize = if (width == 46) 75 else 265;
        for (0..count) |_| try document.append("x");
        try document.append("\n" ++ TerminalText.user_message_off);
        try document.prepare();
        const layout: viewport.Layout = .{ .width = width, .method = method };
        var cells: [140 * 12]vaxis.Cell = @splat(.{});
        var screen: vaxis.Screen = .{ .width = width, .height = 12, .width_method = method, .buf = cells[0 .. @as(usize, width) * 12] };
        const window: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = width, .height = 12, .screen = &screen };
        const band: vaxis.Color = if (depth == 1) .{ .index = 8 } else .{ .rgb = .{ 10, 20, 30 } };
        const ground: vaxis.Style = .{ .bg = .{ .index = 1 } };
        window.fill(.{ .style = ground });
        _ = document.draw(window, .{}, true, true, ground, .{ .user_band = band, .no_depth = depth == 0 });
        const content_row: RowFor(@TypeOf(document)) = .{ .document = &document, .cells = cells[width..][0..width], .line = .{ .offset = 0 } };
        const cap_row: RowFor(@TypeOf(document)) = .{ .document = &document, .cells = cells[2 * @as(usize, width) ..][0..width], .line = document.selectionLine(layout, .{ .row = 2 }) };
        const base: u16 = if (width == 46) 39 else 133;
        var covered: [140]bool = undefined;
        content_row.covered(.{ .from = 0, .to = document.text().len }, covered[0..width]);
        for (content_row.cells[base - 2 .. base]) |cell| try testing.expectEqual(@as(?usize, null), document.cellOffset(cell));
        try testing.expect(covered[base]);
        for (content_row.cells[base + 5 .. width]) |cell| try testing.expectEqual(@as(?usize, null), document.cellOffset(cell));
        const result = try copy(testing.allocator, &document, .of(content_row.spot(base), cap_row.spot(width)));
        try testing.expect(result == .text);
        defer testing.allocator.free(result.text.bytes);
        try testing.expectEqualStrings("short", result.text.bytes);

        const whole = try copy(testing.allocator, &document, .{ .from = 0, .to = document.text().len });
        defer testing.allocator.free(whole.text.bytes);
        const expected = if (width == 46) "short\n" ++ @as([75]u8, @splat('x')) ++ "\n" else "short\n" ++ @as([265]u8, @splat('x')) ++ "\n";
        try testing.expectEqualStrings(expected, whole.text.bytes);
    };
}

test "SUI-34 user message bands retain padded rows and selectable source text" {
    try viewport.testBandPadding();
    try testBandCopy();
}

test "selection extraction preserves a table after a hidden message timestamp" {
    const testing = std.testing;
    const col = comptime TerminalText.TableMark.left.code();
    const row = comptime TerminalText.TableMark.row.code();
    var doc: viewport.Sized(256, true) = .{};
    try doc.append(TerminalText.user_message_on ++ "\x1b[8m14:20\x1b[0m" ++ col ++ "A" ++ col ++ "B" ++ row ++ "one" ++ col ++ "two\n" ++ TerminalText.user_message_off);
    try doc.prepare();
    const range: Range = .{ .from = 0, .to = doc.lineEnd(0) };
    const result = try extract(testing.allocator, &doc, .{ .body = .{ .text = range } }, .quote, &.{});
    defer testing.allocator.free(result.text.bytes);
    try testing.expectEqualStrings("| A | B |\n| --- | --- |\n| one | two |", result.text.bytes);
}

test "selection extraction ends at the final selected glyph of a ragged row" {
    const col = comptime TerminalText.TableMark.left.code();
    const row = comptime TerminalText.TableMark.row.code();
    var doc: viewport.Sized(512, true) = .{};
    try doc.append(col ++ "A" ++ col ++ "B" ++ col ++ "C" ++ row ++ TerminalText.link_open ++ "https://example.test" ++ TerminalText.link_end ++ "alpha beta gamma" ++ TerminalText.link_close ++ col ++ "雪" ++ col ++ "9" ++ row ++ "tail\n");
    try doc.prepare();
    const from = std.mem.indexOf(u8, doc.text(), "alpha").?;
    const to = std.mem.indexOf(u8, doc.text(), "tail").? + 4;
    const result = try copy(std.testing.allocator, &doc, .{ .from = from, .to = to });
    defer std.testing.allocator.free(result.text.bytes);
    try std.testing.expectEqualStrings("alpha beta gamma\t雪\t9\ntail", result.text.bytes);
}

test "selection extraction frees a partially escaped table on allocation failure" {
    const Probe = struct {
        fn quote(gpa: std.mem.Allocator) !void {
            const col = comptime TerminalText.TableMark.left.code();
            const row = comptime TerminalText.TableMark.row.code();
            var doc: viewport.Sized(256, true) = .{};
            try doc.append(col ++ "A" ++ col ++ "B" ++ row ++ "one|two" ++ col ++ "three\\four\n");
            try doc.prepare();
            const cells: Subject = .{ .cells = .{ .table = 0, .left = 0, .right = 1, .top = 0, .bottom = 1 } };
            const result = try extract(gpa, &doc, .{ .body = cells }, .quote, &.{});
            defer gpa.free(result.text.bytes);
            try std.testing.expectEqualStrings("| A | B |\n| --- | --- |\n| one\\|two | three\\\\four |", result.text.bytes);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Probe.quote, .{});
}

test "a drag across a quoted code wrap preserves indentation and skips the header, rails and continuation" {
    const T = TerminalText;
    const tone = comptime T.CodeTone.plain.code();
    var storage: [512]u8 = undefined;
    var out: std.Io.Writer = .fixed(&storage);
    try out.writeAll(T.user_message_on ++ T.body_on ++ T.full_width_on ++ T.quote_leader);
    try (T.CodeHeader{ .line = 2, .language = "zig" }).write(&out);
    try out.writeAll(T.quote_leader ++ tone ++ "  abcdefghij\n\x1b[0m" ++ T.quote_leader ++ tone ++ "\n\x1b[0m" ++ T.full_width_off ++ T.body_off ++ T.user_message_off);
    var doc: viewport.Sized(256, true) = .{ .quotes = true };
    try doc.append(out.buffered());
    try doc.prepare();
    const width = 15;
    var cells: [width * 6]vaxis.Cell = undefined;
    layOut(&doc, .{}, width, 6, &cells);
    const source = doc.nextLine(0).?;
    const first: RowFor(@TypeOf(doc)) = .{ .document = &doc, .cells = cells[2 * width ..][0..width], .line = .{ .offset = source } };
    const wrapped: RowFor(@TypeOf(doc)) = .{ .document = &doc, .cells = cells[3 * width ..][0..width], .line = .{ .offset = source } };
    try std.testing.expectEqualStrings("↳", wrapped.cells[4].char.grapheme);
    const drag_copy = try copy(std.testing.allocator, &doc, .of(first.spot(5), wrapped.spot(11)));
    defer std.testing.allocator.free(drag_copy.text.bytes);
    try std.testing.expectEqualStrings("  abcdefghij", drag_copy.text.bytes);
    const all = try copy(std.testing.allocator, &doc, .{ .from = 0, .to = doc.length });
    defer std.testing.allocator.free(all.text.bytes);
    try std.testing.expectEqualStrings("  abcdefghij\n\n", all.text.bytes);
}
