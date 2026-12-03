const std = @import("std");
const vaxis = @import("vaxis");
const Hover = @import("widgets/Hover.zig");
const lit = @import("widgets/lit.zig");

const pad = " ";
const gap = "  ";

pub const Span = struct { col: u16, width: u16 };

/// Where each label's control sits when the row starts at column `start`.
pub fn spans(labels: [2][]const u8, start: u16) [2]Span {
    const first: Span = .{ .col = start, .width = @intCast(pad.len + labels[0].len + pad.len) };
    return .{ first, .{ .col = first.col + first.width + @as(u16, gap.len), .width = @intCast(pad.len + labels[1].len + pad.len) } };
}

/// Each label is a control (lit.control SUI-247): its cursor fact underlines it and its pointer fact tints it, and both can apply at once.
pub fn segments(labels: [2][]const u8, controls: [2]lit.Control, style: vaxis.Style, hover: vaxis.Style) [7]vaxis.Cell.Segment {
    const first = labelStyle(controls[0], style, hover);
    const second = labelStyle(controls[1], style, hover);
    return .{
        .{ .text = pad, .style = first },
        .{ .text = labels[0], .style = first },
        .{ .text = pad, .style = first },
        .{ .text = gap, .style = style },
        .{ .text = pad, .style = second },
        .{ .text = labels[1], .style = second },
        .{ .text = pad, .style = second },
    };
}

fn labelStyle(control: lit.Control, style: vaxis.Style, hover: vaxis.Style) vaxis.Style {
    const look = lit.control(control);
    var drawn = style;
    if (look.tint == .hover) drawn = Hover.look(style, hover);
    if (look.underline) drawn.ul_style = .single;
    return drawn;
}

test "SUI-247 Allow once and Deny show the keyboard with an underline and the pointer with the hover tint, together or apart" {
    const hovers = [_]vaxis.Style{ .{ .ul_style = .single }, .{ .bg = .{ .index = 5 } } };
    const styles = [_]vaxis.Style{ .{}, .{ .fg = .{ .rgb = .{ 20, 40, 60 } }, .bg = .{ .rgb = .{ 80, 100, 120 } } } };
    // Per label: neither fact, the cursor only, the pointer only, and both.
    const facts = [_]lit.Control{ .{}, .{ .cursor = true }, .{ .hovered = true }, .{ .cursor = true, .hovered = true } };
    for ([_]u16{ 0, 2 }) |start| for (facts) |first| for (facts) |second| for (styles) |style| for (hovers) |hover| {
        const row = segments(.{ "Allow once", "Deny" }, .{ first, second }, style, hover);
        var bytes: [64]u8 = undefined;
        var writer = std.Io.Writer.fixed(&bytes);
        for (row, 0..) |segment, index| {
            try writer.writeAll(segment.text);
            try std.testing.expectEqual(style.fg, segment.style.fg);
            try std.testing.expect(!segment.style.reverse);
            const label: ?lit.Control = if (index <= 2) first else if (index >= 4) second else null;
            const control = label orelse {
                try std.testing.expectEqual(style, segment.style);
                continue;
            };
            // Hand-written from the rule: the underline is there iff the cursor is; the hover look (its background and
            // its underline) is there iff the pointer is; the base foreground is kept; the label is never reversed.
            if (!control.cursor and !control.hovered) {
                try std.testing.expectEqual(style, segment.style);
                continue;
            }
            const want_bg = if (control.hovered) hover.bg else style.bg;
            const want_ul: vaxis.Style.Underline = if (control.cursor) .single else if (control.hovered) hover.ul_style else style.ul_style;
            try std.testing.expectEqual(want_bg, segment.style.bg);
            try std.testing.expectEqual(want_ul, segment.style.ul_style);
        }
        try std.testing.expectEqualStrings(" Allow once    Deny ", writer.buffered());
        const drawn = writer.buffered();
        for (spans(.{ "Allow once", "Deny" }, start), [_][]const u8{ " Allow once ", " Deny " }) |span, label| {
            try std.testing.expectEqualStrings(label, drawn[span.col - start ..][0..span.width]);
        }
    };
}
