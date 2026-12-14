const std = @import("std");
const unicode = @import("terminal_unicode");
const gwidth = @import("terminal_width");
const Mark = @import("TerminalText.zig").TableMark;
const cell_limit = @import("MarkdownBlock.zig").payload_limit;

const Column = struct {
    minimum: u16 = 1,
    preferred: u16 = 1,
    mark: Mark = .left,
    span: u16 = 1,
    start: u16 = 0,
    content: ?Bounds = null,
};

pub const Cell = struct { mark: Mark, column: usize, start: usize, end: usize };
pub const Cells = struct {
    bytes: []const u8,
    at: usize = 0,
    column: usize = 0,

    pub fn next(self: *Cells, surface: anytype) ?Cell {
        if (self.at == self.bytes.len) return null;
        const mark = surface.mark(self.at) orelse return null;
        if (mark == .row) self.column = 0;
        const start = self.at + 1;
        const end = std.mem.indexOfScalarPos(u8, self.bytes, start, '\t') orelse self.bytes.len;
        const cell: Cell = .{ .mark = mark, .column = self.column, .start = start, .end = end };
        self.at = end;
        self.column += 1;
        return cell;
    }
};

const Bounds = struct { start: u16, end: u16 };

pub const Field = struct {
    left: u16,
    right: u16,
    content: Bounds,
};

pub const Glyph = struct { x: u16, width: u16, content: Bounds };

pub const Row = struct {
    glyphs: []const Glyph,
    fingerprint: u64,
    table: u64,
    index: u16,
    first: u16,
    fields: []const Field,
    bordered: bool,
    rule: enum { top, middle, bottom, body },
};

pub const Projection = struct {
    arena: std.mem.Allocator,
    rows: []?Row = &.{},
    glyphs: []std.ArrayList(Glyph) = &.{},
    failed: bool = false,

    pub fn finish(self: Projection) ![]const ?Row {
        if (self.failed) return error.OutOfMemory;
        return self.rows;
    }

    fn glyph(self: *Projection, surface: anytype, row: u32, x: u16, width: u16, at: usize, len: usize) !void {
        const window = surface.window;
        if (self.glyphs.len == 0) {
            self.glyphs = try self.arena.alloc(std.ArrayList(Glyph), window.screen.height);
            @memset(self.glyphs, .empty);
        }
        const y = @as(i64, window.y_off) + surface.top + row;
        try self.glyphs[@intCast(y)].append(self.arena, .{
            .x = @intCast(window.x_off + x),
            .width = width,
            .content = .{ .start = @intCast(at), .end = @intCast(at + len) },
        });
    }

    fn record(self: *Projection, surface: anytype, row: u32, height: u32, index: u16, first: usize, band: []const Column, frame: Frame, end: usize, last: bool) !void {
        const window = surface.window;
        const y = @as(i64, surface.top) + row;
        const start = @max(0, y - frame.border);
        const stop = @min(window.height, y + height + @intFromBool(last and frame.border != 0));
        if (start >= stop) return;
        if (self.rows.len == 0) {
            self.rows = try self.arena.alloc(?Row, window.screen.height);
            @memset(self.rows, null);
        }
        const fields = try self.arena.alloc(Field, band.len);
        for (band, fields) |column, *field_| {
            const x: u16 = @intCast(window.x_off + column.start);
            field_.* = .{
                .left = x - frame.pad,
                .right = x + column.span + frame.pad,
                .content = column.content orelse .{ .start = @intCast(end), .end = @intCast(end) },
            };
        }
        var at: i64 = start;
        while (at < stop) : (at += 1) {
            const screen_row: usize = @intCast(window.y_off + at);
            self.rows[screen_row] = .{
                .fingerprint = surface.fingerprint,
                .glyphs = if (self.glyphs.len == 0) &.{} else self.glyphs[screen_row].items,
                .table = surface.source.origin,
                .index = index,
                .first = @intCast(first),
                .fields = fields,
                .bordered = frame.border != 0,
                .rule = if (at < y) (if (index == 0) .top else .middle) else if (at == y + height) .bottom else .body,
            };
        }
    }
};

const Frame = struct {
    border: u1,
    pad: u1,

    fn fit(width: u16, minimum: u16) Frame {
        return .{ .border = @intFromBool(width >= minimum + 2), .pad = @intFromBool(width >= minimum + 4) };
    }

    fn band(frame: Frame, columns: []Column, width: u16) []Column {
        const gap = @as(u16, frame.pad) * 2 + frame.border;
        var spare = width - frame.border;
        var count: usize = 0;
        for (columns) |*column| {
            const minimum = @min(width, column.minimum);
            if (minimum + @as(u32, gap) > spare) break;
            column.span = minimum;
            spare -= minimum + gap;
            count += 1;
            if (frame.border == 0) break;
        }
        const fitted = columns[0..count];
        while (spare > 0) : (spare -= 1) {
            var best: ?*Column = null;
            for (fitted) |*column| {
                if (column.span >= column.preferred) continue;
                if (best) |other| {
                    const score = @as(u64, column.span) * column.span * other.preferred;
                    const previous = @as(u64, other.span) * other.span * column.preferred;
                    if (score >= previous) continue;
                }
                best = column;
            }
            const next = best orelse break;
            next.span += 1;
        }
        var start: u32 = frame.border + @as(u16, frame.pad);
        for (fitted, 0..) |*column, index| {
            column.span += @intCast(spare / count + @intFromBool(index < spare % count));
            column.start = @intCast(start);
            start += @as(u32, column.span) + gap;
        }
        return fitted;
    }
};

fn glyphWidth(glyph: []const u8, method: gwidth.Method, available: u16) u16 {
    const width = gwidth.gwidth(glyph, method);
    return if (width > available) 1 else width;
}

const Wrapped = struct {
    end: usize,
    width: u16,

    fn line(bytes: []const u8, start: usize, end: usize, surface: anytype, method: gwidth.Method, room: u16) Wrapped {
        var current: Wrapped = .{ .end = start, .width = 0 };
        var space: ?Wrapped = null;
        var iter = unicode.graphemeIterator(bytes[start..end]);
        while (iter.next()) |cluster| {
            const at = start + cluster.start;
            const glyph = cluster.bytes(bytes[start..end]);
            const width = if (surface.hidden(at)) 0 else glyphWidth(glyph, method, room);
            if (width > room - current.width) return space orelse current;
            current.end = at + glyph.len;
            current.width += width;
            if (std.mem.eql(u8, glyph, " ")) space = current;
        }
        return current;
    }
};

fn rule(surface: anytype, columns: []const Column, row: u32, width: u16, frame: Frame, joins: [3][]const u8) void {
    if (frame.border == 0 or !surface.visible(row)) return;
    for (0..width) |x| surface.put(row, @intCast(x), "─", 1, null, false);
    surface.put(row, 0, joins[0], 1, null, false);
    for (columns[1..]) |column| surface.put(row, column.start - frame.pad - 1, joins[1], 1, null, false);
    surface.put(row, width - 1, joins[2], 1, null, false);
}

fn closeRow(surface: anytype, columns: []Column, row: u32, height: u32, width: u16, frame: Frame, index: u16, first: usize, end: usize, last: bool) void {
    if (surface.projection) |map| {
        map.record(surface, row, height, index, first, columns, frame, end, last) catch {
            map.failed = true;
        };
        for (columns) |*column| column.content = null;
    }
    if (frame.border == 0) return;
    for (row..row + height) |y| {
        if (!surface.visible(@intCast(y))) continue;
        for (columns) |column| surface.put(@intCast(y), column.start - frame.pad - 1, "│", 1, null, false);
        surface.put(@intCast(y), width - 1, "│", 1, null, false);
    }
}

fn field(bytes: []const u8, cell: Cell, column: Column, row: u32, header: bool, method: gwidth.Method, surface: anytype) u32 {
    var start = cell.start;
    var rows: u32 = 0;
    while (start < cell.end) : (rows += 1) {
        const line = Wrapped.line(bytes, start, cell.end, surface, method, column.span);
        if (surface.visible(row + rows)) {
            const spare = column.span - line.width;
            var x = column.start + switch (column.mark) {
                .right => spare,
                .center => spare / 2,
                else => @as(u16, 0),
            };
            const text = bytes[start..line.end];
            var iter = unicode.graphemeIterator(text);
            while (iter.next()) |cluster| {
                const at = start + cluster.start;
                if (surface.hidden(at)) continue;
                const glyph = cluster.bytes(text);
                const occupied = glyphWidth(glyph, method, column.span);
                surface.put(row + rows, x, glyph, occupied, at, header);
                if (surface.projection) |map| map.glyph(surface, row + rows, x, occupied, at, glyph.len) catch {
                    map.failed = true;
                };
                x += occupied;
            }
        }
        start = line.end;
    }
    return @max(1, rows);
}

pub fn layout(bytes: []const u8, width: u16, method: gwidth.Method, surface: anytype) u16 {
    if (width == 0) return 1;
    var columns: [cell_limit]Column = undefined;
    var count: usize = 0;
    var header = true;
    var cells: Cells = .{ .bytes = bytes };
    while (cells.next(surface)) |cell| {
        if (cell.column == columns.len) return 1;
        if (cell.mark == .row) header = false;
        if (cell.column == count) {
            columns[count] = .{};
            count += 1;
        }
        const column = &columns[cell.column];
        if (header) column.mark = cell.mark;
        var total: u16 = 0;
        const text = bytes[cell.start..cell.end];
        var iter = unicode.graphemeIterator(text);
        while (iter.next()) |cluster| {
            if (surface.hidden(cell.start + cluster.start)) continue;
            const w = gwidth.gwidth(cluster.bytes(text), method);
            column.minimum = @max(column.minimum, w);
            total +|= w;
        }
        column.preferred = @max(column.preferred, total);
    }
    var row: u32 = 0;
    var first: usize = 0;
    while (first < count) {
        const frame = Frame.fit(width, columns[first].minimum);
        const band = frame.band(columns[first..count], width);
        if (first != 0) row += 1;
        rule(surface, band, row, width, frame, .{ "┌", "┬", "┐" });
        row += frame.border;
        cells = .{ .bytes = bytes };
        var height: u32 = 1;
        var index: u16 = 0;
        header = true;
        while (cells.next(surface)) |cell| {
            if (cell.mark == .row) {
                header = false;
                closeRow(surface, band, row, height, width, frame, index, first, cell.start - 1, false);
                index += 1;
                row += height;
                rule(surface, band, row, width, frame, .{ "├", "┼", "┤" });
                row += frame.border;
                height = 1;
            }
            if (cell.column < first or cell.column >= first + band.len) continue;
            if (surface.projection != null) columns[cell.column].content = .{ .start = @intCast(cell.start), .end = @intCast(cell.end) };
            height = @max(height, field(bytes, cell, columns[cell.column], row, header, method, surface));
        }
        closeRow(surface, band, row, height, width, frame, index, first, bytes.len, true);
        row += height;
        rule(surface, band, row, width, frame, .{ "└", "┴", "┘" });
        row += frame.border;
        first += band.len;
    }
    return @intCast(@min(std.math.maxInt(u16), @max(1, row)));
}
