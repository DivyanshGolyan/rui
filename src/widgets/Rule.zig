const vaxis = @import("vaxis");

pub const Line = enum { horizontal, vertical, top_left, top_right, bottom_left, bottom_right };

pub fn cell(unicode: bool, which: Line, style: vaxis.Style) vaxis.Cell {
    const glyph = switch (which) {
        .horizontal => if (unicode) "─" else "-",
        .vertical => if (unicode) "│" else "|",
        .top_left => if (unicode) "╭" else "+",
        .top_right => if (unicode) "╮" else "+",
        .bottom_left => if (unicode) "╰" else "+",
        .bottom_right => if (unicode) "╯" else "+",
    };
    return .{ .char = .{ .grapheme = glyph, .width = 1 }, .style = style };
}
