const std = @import("std");
const vaxis = @import("vaxis");
const TranscriptRun = @import("TranscriptRun.zig");
const Grid = @This();

source: TranscriptRun,
fingerprint: u64,
projection: ?*Projection,
window: vaxis.Window,
top: i17,
commit: bool,
colour: bool,
base: vaxis.Style,
colours: TranscriptRun.Colours,

pub fn mark(self: Grid, at: usize) ?@import("TerminalText.zig").TableMark {
    return self.source.mark(at);
}

pub fn hidden(self: Grid, at: usize) bool {
    return self.source.hidden(at);
}

pub fn visible(self: Grid, row: u32) bool {
    const y = @as(i64, self.top) + row;
    return self.commit and y >= 0 and y < self.window.height;
}

pub fn put(self: Grid, row: u32, x: u16, glyph: []const u8, width: u16, at: ?usize, header: bool) void {
    var cell: vaxis.Cell = .{ .char = .{ .grapheme = glyph, .width = @intCast(width) }, .style = self.base };
    if (at) |index| {
        if (self.projection) |map| map.collect(map.glyph(self, row, x, width, index, glyph.len));
        const segment = self.source.segment(index, glyph, self.colour, self.base, self.colours);
        cell.style = segment.style;
        cell.style.bold = cell.style.bold or header;
        cell.link = segment.link;
    } else if (self.colour) cell.style.fg = self.colours.quiet;
    self.window.writeCell(x, @intCast(@as(i64, self.top) + row), cell);
}

pub fn projectRow(self: Grid, row: u32, height: u32, index: u16, first: usize, columns: anytype, frame: anytype, end: usize, last: bool) void {
    const map = self.projection orelse return;
    map.collect(map.record(self, row, height, index, first, columns, frame, end, last));
}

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

    fn collect(self: *Projection, result: std.mem.Allocator.Error!void) void {
        result catch {
            self.failed = true;
            self.rows = &.{};
            self.glyphs = &.{};
        };
    }

    pub fn finish(self: Projection) ![]const ?Row {
        if (self.failed) return error.OutOfMemory;
        return self.rows;
    }

    pub fn hide(self: *Projection, window: vaxis.Window, height: u16) void {
        const start: usize = @intCast(@min(window.y_off, self.rows.len));
        @memset(self.rows[start..][0..@min(height, window.height, self.rows.len - start)], null);
    }

    fn glyph(self: *Projection, surface: Grid, row: u32, x: u16, width: u16, at: usize, len: usize) !void {
        if (self.failed) return;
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

    fn record(self: *Projection, surface: Grid, row: u32, height: u32, index: u16, first: usize, band: anytype, frame: anytype, end: usize, last: bool) !void {
        if (self.failed) return;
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
                .content = if (column.content) |bounds| .{ .start = bounds.start, .end = bounds.end } else .{ .start = @intCast(end), .end = @intCast(end) },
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
