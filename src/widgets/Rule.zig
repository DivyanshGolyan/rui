const vaxis = @import("vaxis");

/// The glyphs of the open line box: the rules above and below the text, the right side, and the corner where the top rule meets it.
pub const Line = enum { horizontal, vertical, top_right, bottom_right };

pub fn cell(unicode: bool, which: Line, style: vaxis.Style) vaxis.Cell {
    const glyph = switch (which) {
        .horizontal => if (unicode) "─" else "-",
        .vertical => if (unicode) "│" else "|",
        .top_right => if (unicode) "╮" else "+",
        .bottom_right => if (unicode) "╯" else "+",
    };
    return .{ .char = .{ .grapheme = glyph, .width = 1 }, .style = style };
}

/// The side of a fill that an edge cell sits against.
pub const Side = enum { top, bottom, left, right };

/// The one owner of an exact edge: an eighth block drawn in the cell outside
/// the fill, hugging the fill's boundary, so the line and the fill meet. Corners
/// are not drawn; callers leave them as plain background.
pub fn edge(unicode: bool, side: Side, style: vaxis.Style) vaxis.Cell {
    const glyph = switch (side) {
        .top => if (unicode) "▁" else "-",
        .bottom => if (unicode) "▔" else "-",
        .left => if (unicode) "▕" else "|",
        .right => if (unicode) "▏" else "|",
    };
    return .{ .char = .{ .grapheme = glyph, .width = 1 }, .style = style };
}
