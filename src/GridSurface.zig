const vaxis = @import("vaxis");
const TranscriptRun = @import("TranscriptRun.zig");
const Grid = @This();

source: TranscriptRun,
fingerprint: u64,
projection: ?*@import("answer_grid.zig").Projection,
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
        const segment = self.source.segment(index, glyph, self.colour, self.base, self.colours);
        cell.style = segment.style;
        cell.style.bold = cell.style.bold or header;
        cell.link = segment.link;
    } else if (self.colour) cell.style.fg = self.colours.quiet;
    self.window.writeCell(x, @intCast(@as(i64, self.top) + row), cell);
}
