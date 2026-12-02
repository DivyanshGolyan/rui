const std = @import("std");
const Caps = @import("terminal.zig").Caps;
const vaxis = @import("vaxis");
const view = @import("overview_view.zig");
const theme = @import("theme.zig");
const viewport = @import("ConversationViewport.zig");

const rule = @import("widgets/Rule.zig");

pub const Line = rule.Line;

pub fn line(caps: Caps, which: Line) vaxis.Cell {
    return rule.cell(caps.unicode, which, of(caps, .{ .colour = .rule }));
}

/// A line of the composer's box: the thread colour, or indigo while `lit` (the keyboard is here).
pub fn frame(caps: Caps, which: rule.Line, lit: bool) vaxis.Cell {
    return rule.cell(caps.unicode, which, of(caps, .{ .colour = if (lit) .ink else .rule }));
}

/// Draws a closed box with rounded corners on the outermost cells of `surface`, over whatever is there: the one box the
/// composer and the sidebar card share. The line is indigo while `lit` (the keyboard is inside the box).
pub fn box(surface: vaxis.vxfw.Surface, caps: Caps, lit: bool) void {
    const width = surface.size.width;
    const height = surface.size.height;
    if (width < 2 or height < 2) return;
    const last = height - 1;
    for (1..width - 1) |col| {
        surface.writeCell(@intCast(col), 0, frame(caps, .horizontal, lit));
        surface.writeCell(@intCast(col), last, frame(caps, .horizontal, lit));
    }
    for (1..last) |row| {
        surface.writeCell(0, @intCast(row), frame(caps, .vertical, lit));
        surface.writeCell(width - 1, @intCast(row), frame(caps, .vertical, lit));
    }
    surface.writeCell(0, 0, frame(caps, .top_left, lit));
    surface.writeCell(width - 1, 0, frame(caps, .top_right, lit));
    surface.writeCell(0, last, frame(caps, .bottom_left, lit));
    surface.writeCell(width - 1, last, frame(caps, .bottom_right, lit));
}

/// Turns row `row` of `surface` into a box edge that carries its labels: every blank ground cell more than one cell from
/// a label becomes the box's line, so each label keeps one cell of ground on either side, as the composer's name does.
pub fn edge(surface: vaxis.vxfw.Surface, row: u16, caps: Caps, lit: bool) void {
    const width = surface.size.width;
    if (row >= surface.size.height) return;
    const ground = of(caps, .{});
    const cells = surface.buffer[@as(usize, row) * width ..][0..width];
    const blank = struct {
        fn at(row_cells: []const vaxis.Cell, index: usize, plain: vaxis.Style) bool {
            const cell = row_cells[index];
            return std.mem.eql(u8, cell.char.grapheme, " ") and std.meta.eql(cell.style.bg, plain.bg) and cell.style.ul_style == .off;
        }
    }.at;
    const keep = struct {
        fn near(row_cells: []const vaxis.Cell, index: usize, plain: vaxis.Style) bool {
            const before = index > 0 and !blank(row_cells, index - 1, plain);
            const after = index + 1 < row_cells.len and !blank(row_cells, index + 1, plain);
            return before or after;
        }
    }.near;
    var lined: [512]bool = undefined;
    const count = @min(width, lined.len);
    for (0..count) |index| lined[index] = blank(cells, index, ground) and !keep(cells, index, ground);
    for (0..count) |index| if (lined[index]) {
        cells[index] = frame(caps, .horizontal, lit);
    };
}

test "box draws rounded corners, solid sides and indigo while lit, at every size" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]bool{ false, true }) |unicode| for ([_]bool{ false, true }) |lit| for (0..6) |w| for (0..5) |h| {
        const caps: Caps = .{ .unicode = unicode };
        const surface = try vaxis.vxfw.Surface.init(arena.allocator(), undefined, .{ .width = @intCast(w), .height = @intCast(h) });
        @memset(surface.buffer, .{ .style = of(caps, .{}) });
        box(surface, caps, lit);
        if (w < 2 or h < 2) {
            for (surface.buffer) |cell| try std.testing.expectEqualStrings(" ", cell.char.grapheme);
            continue;
        }
        for (0..h) |row| for (0..w) |col| {
            const top = row == 0;
            const bottom = row == h - 1;
            const left = col == 0;
            const right = col == w - 1;
            const which: ?Line = if (top and left) .top_left else if (top and right) .top_right else if (bottom and left) .bottom_left else if (bottom and right) .bottom_right else if (top or bottom) .horizontal else if (left or right) .vertical else null;
            const cell = surface.readCell(@intCast(col), @intCast(row));
            if (which) |line_kind| {
                try std.testing.expectEqualDeep(frame(caps, line_kind, lit), cell);
            } else try std.testing.expectEqualStrings(" ", cell.char.grapheme);
        };
    };
}

test "edge keeps one ground cell around each label and draws the line everywhere else" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const caps: Caps = .{ .unicode = true };
    const Case = struct { text: []const u8, edged: []const u8 };
    const cases = [_]Case{
        .{ .text = "    Chats  Archived      +  ", .edged = "─── Chats  Archived ──── + ─" },
        .{ .text = "    Settings        14 MB  ", .edged = "─── Settings ────── 14 MB ─" },
        .{ .text = "      ", .edged = "──────" },
        .{ .text = "a", .edged = "a" },
        .{ .text = "", .edged = "" },
    };
    for (cases) |case| for ([_]bool{ false, true }) |lit| {
        const surface = try vaxis.vxfw.Surface.init(arena.allocator(), undefined, .{ .width = @intCast(case.text.len), .height = 1 });
        for (0..case.text.len) |col| surface.writeCell(@intCast(col), 0, .{ .char = .{ .grapheme = case.text[col..][0..1], .width = 1 }, .style = of(caps, .{}) });
        edge(surface, 0, caps, lit);
        var shown: std.ArrayList(u8) = .empty;
        for (0..case.text.len) |col| try shown.appendSlice(arena.allocator(), surface.readCell(@intCast(col), 0).char.grapheme);
        try std.testing.expectEqualStrings(case.edged, shown.items);
        for (0..case.text.len) |col| {
            const cell = surface.readCell(@intCast(col), 0);
            if (std.mem.eql(u8, cell.char.grapheme, "─")) try std.testing.expectEqualDeep(frame(caps, .horizontal, lit), cell);
        }
    };
    // A tinted or underlined blank is part of a label (a hovered or selected control), so it stays as it is.
    const surface = try vaxis.vxfw.Surface.init(arena.allocator(), undefined, .{ .width = 5, .height = 1 });
    @memset(surface.buffer, .{ .style = of(caps, .{}) });
    surface.buffer[2].style = of(caps, .{ .background = .hover });
    edge(surface, 0, caps, false);
    try std.testing.expectEqualStrings("─", surface.readCell(0, 0).char.grapheme);
    try std.testing.expectEqualStrings(" ", surface.readCell(1, 0).char.grapheme);
    try std.testing.expectEqualStrings(" ", surface.readCell(2, 0).char.grapheme);
    try std.testing.expectEqualStrings(" ", surface.readCell(3, 0).char.grapheme);
    try std.testing.expectEqualStrings("─", surface.readCell(4, 0).char.grapheme);
}

test "frame cells are the box glyph for each line, indigo when lit and thread-coloured otherwise" {
    const lines = std.enums.values(rule.Line);
    for (std.enums.values(Caps.Depth)) |depth| for ([_]bool{ false, true }) |unicode| for ([_]bool{ false, true }) |lit| for (lines) |which| {
        const caps: Caps = .{ .depth = depth, .unicode = unicode };
        const cell = frame(caps, which, lit);
        const glyph: []const u8 = switch (which) {
            .horizontal => if (unicode) "─" else "-",
            .vertical => if (unicode) "│" else "|",
            .top_left => if (unicode) "╭" else "+",
            .top_right => if (unicode) "╮" else "+",
            .bottom_left => if (unicode) "╰" else "+",
            .bottom_right => if (unicode) "╯" else "+",
        };
        try std.testing.expectEqualStrings(glyph, cell.char.grapheme);
        try std.testing.expectEqual(1, cell.char.width);
        const colour: vaxis.Style = of(caps, .{ .colour = if (lit) .ink else .rule });
        try std.testing.expectEqual(colour.fg, cell.style.fg);
        try std.testing.expectEqual(of(caps, .{}).bg, cell.style.bg);
    };
}

test "line rules are solid in the thread colour in every capability" {
    for ([_]?view.Rgb{ null, .{ 255, 255, 255 } }) |background| {
        for (std.enums.values(Caps.Depth)) |depth| for ([_]bool{ false, true }) |unicode| for (std.enums.values(Line)) |which| {
            const caps: Caps = .{ .depth = depth, .unicode = unicode, .background = background };
            const cell = line(caps, which);
            const glyph = switch (which) {
                .horizontal => if (unicode) "─" else "-",
                .vertical => if (unicode) "│" else "|",
                .top_left => if (unicode) "╭" else "+",
                .top_right => if (unicode) "╮" else "+",
                .bottom_left => if (unicode) "╰" else "+",
                .bottom_right => if (unicode) "╯" else "+",
            };
            try std.testing.expectEqualStrings(glyph, cell.char.grapheme);
            try std.testing.expectEqual(1, cell.char.width);
            const expected: vaxis.Color = if (depth == .none) .default else switch (theme.thread(if (background == null) .dark else .light, if (depth == .direct) .direct else .indexed)) {
                .direct => |rgb| .{ .rgb = rgb },
                .indexed => |index| .{ .index = index },
            };
            try std.testing.expectEqual(expected, cell.style.fg);
        };
    }
}

pub fn backdrop(caps: Caps) vaxis.Style {
    return if (caps.depth == .none) .{ .dim = true } else of(caps, .{ .colour = .rule, .background = .scrim });
}

test "backdrop is the thread on a scrim darker than the ground and the raised card, or faint without colour" {
    for ([_]?view.Rgb{ null, .{ 255, 255, 255 } }) |background| for (std.enums.values(Caps.Depth)) |depth| {
        const caps: Caps = .{ .depth = depth, .background = background };
        const style = backdrop(caps);
        if (depth == .none) {
            try std.testing.expectEqual(vaxis.Style{ .dim = true }, style);
            continue;
        }
        try std.testing.expectEqual(line(caps, .horizontal).style.fg, style.fg);
        try std.testing.expect(!style.bold and !style.reverse);
        const lum = struct {
            fn of_(color: vaxis.Color) f64 {
                return theme.relativeLuminance(switch (color) {
                    .rgb => |value| value,
                    .index => |i| theme.xtermRgb(i),
                    else => unreachable,
                });
            }
        }.of_;
        const scrim = lum(style.bg);
        const ground = lum(of(caps, .{}).bg);
        const raised = lum(of(caps, .{ .background = .raised }).bg);
        try std.testing.expect(scrim < ground);
        try std.testing.expect(scrim < raised);
        try std.testing.expect(if (depth == .direct) raised > ground else raised >= ground);
    };
}

pub fn terminalGround(caps: Caps) ?view.Rgb {
    if (caps.depth == .none) return null;
    return switch (of(caps, .{}).bg) {
        .rgb => |value| value,
        .index => |index| theme.xtermRgb(index),
        else => unreachable,
    };
}

test "the terminal's own background is the RGB the ground cells show at every depth and skin" {
    for ([_]?view.Rgb{ null, .{ 255, 255, 255 } }) |background| for (std.enums.values(Caps.Depth)) |depth| {
        const caps: Caps = .{ .depth = depth, .background = background };
        const ground = terminalGround(caps);
        switch (depth) {
            .none => try std.testing.expectEqual(null, ground),
            .direct => try std.testing.expectEqual(of(caps, .{}).bg, vaxis.Color{ .rgb = ground.? }),
            .indexed => {
                const index = of(caps, .{}).bg.index;
                try std.testing.expect(index >= 16);
                try std.testing.expectEqual(theme.xtermRgb(index), ground.?);
            },
        }
    };
}

pub fn segments(arena: std.mem.Allocator, caps: Caps, input: []const view.Segment, background: ?view.Background) std.mem.Allocator.Error![]vaxis.Segment {
    const result = try arena.alloc(vaxis.Segment, input.len);
    for (input, result) |segment, *dest| {
        var role = segment.style;
        if (background) |value| role.background = value;
        dest.* = .{ .text = segment.text, .style = of(caps, role) };
    }
    return result;
}

test "segments preserve roles unless a background is supplied" {
    const input = [_]view.Segment{
        .{ .text = "one", .style = .{ .colour = .failure, .background = .band, .bold = true } },
        .{ .text = " two", .style = .{ .colour = .quiet, .background = .hover, .dim = true } },
    };
    for (std.enums.values(Caps.Depth)) |depth| for ([_]?view.Background{ null, .selection, .hover }) |background| {
        const caps: Caps = .{ .depth = depth };
        const converted = try segments(std.testing.allocator, caps, &input, background);
        defer std.testing.allocator.free(converted);
        for (input, converted) |source, actual| {
            var role = source.style;
            if (background) |value| role.background = value;
            try std.testing.expectEqualStrings(source.text, actual.text);
            try std.testing.expectEqualDeep(of(caps, role), actual.style);
        }
    };
}

pub fn colours(caps: Caps) viewport.Colours {
    const quiet = of(caps, .{ .colour = .quiet });
    const attention = of(caps, .{ .colour = .attention });
    const failure = of(caps, .{ .colour = .failure });
    return .{
        .quiet = quiet.fg,
        .user = of(caps, .{ .colour = .ink }).fg,
        .attention = attention.fg,
        .failure = failure.fg,
        .band = of(caps, .{ .background = .bar }).bg,
        .user_band = of(caps, .{ .background = .user_message }).bg,
        .no_depth = caps.depth == .none,
        .selection = of(caps, .{ .background = .selection }).bg,
    };
}

pub fn of(caps: Caps, role: view.Style) vaxis.Style {
    var style: vaxis.Style = .{ .bold = role.bold, .reverse = role.reverse, .dim = role.dim, .ul_style = if (role.underline) .single else .off };
    if (caps.depth == .none) {
        style.bold = role.bold or role.background == .band;
        style.reverse = role.reverse or role.background == .band or role.background == .selection;
        if (role.background == .hover) style.ul_style = .single;
        return style;
    }
    const mode: theme.Mode = switch (caps.skin()) {
        .day => .light,
        .night => .dark,
    };
    const depth: theme.Depth = switch (caps.depth) {
        .none => unreachable,
        .indexed => .indexed,
        .direct => .direct,
    };
    const background: theme.Background = switch (role.background) {
        .ground => .ground,
        .bar, .input_surface => .selvedge,
        .user_message => .user_message,
        .selection => .selection,
        .hover => .hover,
        .band => .alert,
        .raised => .raised,
        .scrim => .scrim,
    };
    const fg: theme.Color = switch (role.colour) {
        .strong => theme.text(mode, depth, .strong, background),
        .ink => theme.text(mode, depth, .indigo, background),
        .normal => theme.text(mode, depth, .body, background),
        .quiet, .mark => theme.text(mode, depth, .quiet, background),
        .rule => theme.thread(mode, depth),
        .attention => theme.text(mode, depth, .attention, background),
        .failure => theme.text(mode, depth, .failure, background),
        .on_band => theme.text(mode, depth, .on_alert, background),
    };
    style.fg = switch (fg) {
        .direct => |rgb| .{ .rgb = rgb },
        .indexed => |index| .{ .index = index },
    };
    style.bg = switch (theme.background(mode, depth, background)) {
        .direct => |rgb| .{ .rgb = rgb },
        .indexed => |index| .{ .index = index },
    };
    return style;
}

test "widget styles resolve theme colours and preserve NO_COLOR" {
    const day = of(.{ .background = .{ 255, 255, 255 } }, .{ .colour = .ink });
    try std.testing.expectEqual(vaxis.Color{ .rgb = .{ 0x1f, 0x2d, 0x6b } }, day.fg);
    try std.testing.expectEqual(vaxis.Color{ .rgb = .{ 0xf3, 0xee, 0xe2 } }, day.bg);
    const night = of(.{}, .{ .colour = .failure, .background = .selection, .bold = true });
    try std.testing.expectEqual(vaxis.Color{ .rgb = .{ 0xeb, 0x9c, 0x84 } }, night.fg);
    try std.testing.expectEqual(vaxis.Color{ .rgb = .{ 0x30, 0x37, 0x4f } }, night.bg);
    try std.testing.expect(night.bold);
    const indexed = of(.{ .depth = .indexed }, .{ .colour = .strong });
    try std.testing.expectEqual(vaxis.Color{ .index = 255 }, indexed.fg);
    try std.testing.expectEqual(vaxis.Color{ .index = 235 }, indexed.bg);
    const selvedge = of(.{ .background = .{ 255, 255, 255 } }, .{ .colour = .quiet, .background = .bar });
    try std.testing.expectEqual(vaxis.Color{ .rgb = .{ 0x62, 0x5a, 0x4c } }, selvedge.fg);
    const attention = of(.{ .depth = .indexed, .background = .{ 255, 255, 255 } }, .{ .colour = .attention, .background = .bar });
    try std.testing.expectEqual(vaxis.Color{ .index = 58 }, attention.fg);
    for ([_]Caps.Depth{ .direct, .indexed, .none }) |depth| {
        try std.testing.expect(of(.{ .depth = depth }, .{ .dim = true }).dim);
        try std.testing.expect(!of(.{ .depth = depth }, .{}).dim);
    }
    const selected = of(.{ .depth = .indexed }, .{ .background = .selection });
    try std.testing.expectEqual(vaxis.Color{ .index = 238 }, selected.bg);
    for (std.enums.values(view.Colour)) |colour| for (std.enums.values(view.Background)) |background| {
        for ([_]bool{ false, true }) |bold| for ([_]bool{ false, true }) |reverse| for ([_]bool{ false, true }) |dim| {
            const plain = of(.{ .depth = .none }, .{ .colour = colour, .background = background, .bold = bold, .reverse = reverse, .dim = dim });
            try std.testing.expectEqual(vaxis.Color.default, plain.fg);
            try std.testing.expectEqual(vaxis.Color.default, plain.bg);
            try std.testing.expectEqual(bold or background == .band, plain.bold);
            try std.testing.expectEqual(reverse or background == .band or background == .selection, plain.reverse);
            try std.testing.expectEqual(dim, plain.dim);
            try std.testing.expectEqual(if (background == .hover) vaxis.Style.Underline.single else .off, plain.ul_style);
        };
    };
}

test "underline is its own look at every depth, separate from hover and selection" {
    for ([_]Caps.Depth{ .direct, .indexed, .none }) |depth| for (std.enums.values(view.Background)) |background| {
        const caps: Caps = .{ .depth = depth };
        const plain = of(caps, .{ .background = background });
        const underlined = of(caps, .{ .background = background, .underline = true });
        try std.testing.expectEqual(vaxis.Style.Underline.single, underlined.ul_style);
        try std.testing.expectEqual(plain.fg, underlined.fg);
        try std.testing.expectEqual(plain.bg, underlined.bg);
        try std.testing.expectEqual(plain.reverse, underlined.reverse);
        try std.testing.expectEqual(plain.bold, underlined.bold);
        try std.testing.expectEqual(if (depth == .none and background == .hover) vaxis.Style.Underline.single else .off, plain.ul_style);
    };
}

test "hover differs from the ground, bar and selection it sits beside in every skin and depth" {
    for ([_]?view.Rgb{ .{ 255, 255, 255 }, null }) |terminal| {
        for ([_]Caps.Depth{ .direct, .indexed, .none }) |depth| {
            const caps: Caps = .{ .depth = depth, .background = terminal };
            const hover = of(caps, .{ .background = .hover });
            if (depth == .none) {
                try std.testing.expectEqual(vaxis.Style.Underline.single, hover.ul_style);
                try std.testing.expect(!hover.reverse);
                try std.testing.expect(of(caps, .{ .background = .selection }).reverse);
                continue;
            }
            try std.testing.expectEqual(vaxis.Style.Underline.off, hover.ul_style);
            for ([_]view.Background{ .ground, .bar, .input_surface, .selection }) |surface| {
                try std.testing.expect(!std.meta.eql(of(caps, .{ .background = surface }).bg, hover.bg));
            }
        }
    }
}

test "input surface stays distinct from ink wash selection in both themes and depths" {
    for ([_]?view.Rgb{ .{ 255, 255, 255 }, null }) |terminal| {
        for ([_]Caps.Depth{ .direct, .indexed }) |depth| {
            const caps: Caps = .{ .depth = depth, .background = terminal };
            const input = of(caps, .{ .background = .input_surface });
            try std.testing.expect(!std.meta.eql(input.bg, of(caps, .{ .background = .selection }).bg));
        }
    }
}

test "widget indexed colours use nearest xterm entries and decided pins" {
    const Check = struct {
        fn nearest(want: [3]u8) u8 {
            const levels = [_]i32{ 0, 95, 135, 175, 215, 255 };
            var best: u8 = 16;
            var best_distance: i32 = std.math.maxInt(i32);
            for (16..256) |i| {
                const rgb: [3]i32 = if (i < 232)
                    .{ levels[(i - 16) / 36], levels[(i - 16) / 6 % 6], levels[(i - 16) % 6] }
                else
                    @splat(@as(i32, @intCast(8 + 10 * (i - 232))));
                var distance: i32 = 0;
                for (want, rgb) |a, b| {
                    const delta = @as(i32, a) - b;
                    distance += delta * delta;
                }
                if (distance < best_distance) {
                    best_distance = distance;
                    best = @intCast(i);
                }
            }
            return best;
        }
    };
    for ([_]?view.Rgb{ .{ 255, 255, 255 }, null }) |terminal| {
        for (std.enums.values(view.Background)) |ground| for (std.enums.values(view.Colour)) |colour| {
            const role: view.Style = .{ .colour = colour, .background = ground };
            const direct = of(.{ .background = terminal }, role);
            const indexed = of(.{ .depth = .indexed, .background = terminal }, role);
            const expected_fg: u8 = if (terminal != null and colour == .attention) 58 else if (terminal == null and ground == .selection and (colour == .quiet or colour == .mark)) 249 else Check.nearest(direct.fg.rgb);
            const expected_bg: u8 = if (terminal == null and ground == .selection) 238 else if (terminal != null and ground == .raised) Check.nearest(of(.{ .background = terminal }, .{}).bg.rgb) else Check.nearest(direct.bg.rgb);
            try std.testing.expectEqual(vaxis.Color{ .index = expected_fg }, indexed.fg);
            try std.testing.expectEqual(vaxis.Color{ .index = expected_bg }, indexed.bg);
        };
    }
}

test "widget text meets WCAG contrast on each used ground" {
    const Check = struct {
        fn rgb(color: vaxis.Color) [3]u8 {
            return switch (color) {
                .rgb => |value| value,
                .index => |i| theme.xtermRgb(i),
                else => unreachable,
            };
        }
        fn check(caps: Caps, role: view.Style) !void {
            const style = of(caps, role);
            const a = theme.relativeLuminance(rgb(style.fg));
            const b = theme.relativeLuminance(rgb(style.bg));
            const contrast = (@max(a, b) + 0.05) / (@min(a, b) + 0.05);
            if (contrast < 4.5) std.debug.print("{s} {s} on {s}: {d:.3}\n", .{ @tagName(caps.depth), @tagName(role.colour), @tagName(role.background), contrast });
            try std.testing.expect(contrast >= 4.5);
        }
    };
    for ([_]?view.Rgb{ .{ 255, 255, 255 }, null }) |terminal| {
        for ([_]Caps.Depth{ .direct, .indexed }) |depth| {
            const caps: Caps = .{ .depth = depth, .background = terminal };
            for ([_]view.Background{ .ground, .bar, .input_surface, .selection, .hover, .raised }) |ground| {
                for ([_]view.Colour{ .strong, .ink, .normal, .quiet, .mark, .attention, .failure }) |colour| {
                    try Check.check(caps, .{ .colour = colour, .background = ground });
                }
            }
            try Check.check(caps, .{ .colour = .on_band, .background = .band });
        }
    }
}
