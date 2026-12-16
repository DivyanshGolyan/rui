const std = @import("std");

pub const Rgb = [3]u8;
pub const Mode = enum { light, dark };
pub const Background = enum { ground, selvedge, user_message, selection, hover, alert, well };
pub const Text = enum { strong, body, indigo, quiet, attention, failure, on_alert };
pub const Depth = enum { direct, indexed };
pub const Color = union(Depth) { direct: Rgb, indexed: u8 };

const Palette = struct {
    ground: Rgb,
    selvedge: Rgb,
    selection: Rgb,
    well: Rgb,
    strong: Rgb,
    body: Rgb,
    indigo: Rgb,
    quiet: Rgb,
    attention: Rgb,
    failure: Rgb,
    thread: Rgb,
};

const light: Palette = .{
    .ground = .{ 0xf3, 0xee, 0xe2 },
    .selvedge = .{ 0xea, 0xe2, 0xcf },
    .selection = .{ 0xe2, 0xd7, 0xbd },
    .well = .{ 0xfa, 0xf7, 0xf0 },
    .strong = .{ 0x1a, 0x18, 0x14 },
    .body = .{ 0x2f, 0x2b, 0x25 },
    .indigo = .{ 0x1f, 0x2d, 0x6b },
    .quiet = .{ 0x6a, 0x62, 0x53 },
    .attention = .{ 0x7a, 0x52, 0x00 },
    .failure = .{ 0x9e, 0x2b, 0x25 },
    .thread = .{ 0xc4, 0xb8, 0x9c },
};
const dark: Palette = .{
    .ground = .{ 0x1b, 0x21, 0x36 },
    .selvedge = .{ 0x24, 0x2b, 0x45 },
    .selection = .{ 0x30, 0x37, 0x4f },
    .well = .{ 0x15, 0x1a, 0x2b },
    .strong = .{ 0xf4, 0xed, 0xdc },
    .body = .{ 0xdd, 0xd5, 0xc3 },
    .indigo = .{ 0xb7, 0xc2, 0xe8 },
    .quiet = .{ 0xa8, 0x9f, 0x8c },
    .attention = .{ 0xe6, 0xb8, 0x4a },
    .failure = .{ 0xe0, 0x8a, 0x72 },
    .thread = .{ 0x4b, 0x53, 0x75 },
};

fn palette(mode: Mode) Palette {
    return switch (mode) {
        .light => light,
        .dark => dark,
    };
}

fn midpoint(a: Rgb, b: Rgb) Rgb {
    var result: Rgb = undefined;
    for (a, b, &result) |x, y, *out| out.* = @intCast((@as(u16, x) + y) / 2);
    return result;
}

pub fn sidebar(mode: Mode) struct { cursor: Rgb, kept: Rgb, marked: Rgb, focused_mark: Rgb, marked_index: u8, focused_mark_index: u8 } {
    return switch (mode) {
        .light => .{ .marked = .{ 0xe8, 0xde, 0xd0 }, .focused_mark = .{ 0xde, 0xce, 0xba }, .marked_index = 254, .focused_mark_index = 252, .cursor = .{ 0xe6, 0xdb, 0xc3 }, .kept = .{ 0xed, 0xe6, 0xd6 } },
        .dark => .{ .marked = .{ 0x25, 0x2d, 0x4b }, .focused_mark = .{ 0x2b, 0x34, 0x5d }, .marked_index = 17, .focused_mark_index = 18, .cursor = .{ 0x2e, 0x36, 0x50 }, .kept = .{ 0x22, 0x29, 0x40 } },
    };
}

pub fn background(mode: Mode, depth: Depth, role: Background) Color {
    const p = palette(mode);
    const rgb = switch (role) {
        .ground => p.ground,
        .selvedge => p.selvedge,
        .user_message => midpoint(p.ground, p.selvedge),
        .selection => p.selection,
        .hover => midpoint(p.selvedge, p.selection),
        .alert => Rgb{ 0xe9, 0xb1, 0x30 },
        .well => p.well,
    };
    return switch (depth) {
        .direct => .{ .direct = rgb },
        .indexed => .{ .indexed = indexed.get(mode).backgrounds.get(role) },
    };
}

pub fn text(mode: Mode, depth: Depth, role: Text, on: Background) Color {
    const p = palette(mode);
    const rgb = switch (role) {
        .strong => p.strong,
        .body => p.body,
        .indigo => p.indigo,
        .quiet => if (mode == .light and (on == .selvedge or on == .selection or on == .hover)) Rgb{ 0x62, 0x5a, 0x4c } else if (mode == .dark and on == .selection) Rgb{ 0xaa, 0xa1, 0x8e } else p.quiet,
        .attention => p.attention,
        .failure => if (mode == .dark and (on == .selection or on == .hover)) Rgb{ 0xeb, 0x9c, 0x84 } else p.failure,
        .on_alert => Rgb{ 0x14, 0x14, 0x14 },
    };
    return switch (depth) {
        .direct => .{ .direct = rgb },
        .indexed => .{ .indexed = indexed.get(mode).texts.get(on).get(role) },
    };
}

pub fn thread(mode: Mode, depth: Depth) Color {
    const rgb = palette(mode).thread;
    return switch (depth) {
        .direct => .{ .direct = rgb },
        .indexed => .{ .indexed = indexed.get(mode).thread },
    };
}

pub fn diagramSeries(mode: Mode) [8]Rgb {
    const colors: [8]u24 = switch (mode) {
        .light => .{ 0x495682, 0x93541f, 0x506840, 0x9e4141, 0x316869, 0x725184, 0x795947, 0x635d48 },
        .dark => .{ 0xa3b2e6, 0xe1aa60, 0xa2bf87, 0xe88f79, 0x7bbfbb, 0xc8a2d9, 0xd4ae97, 0xb7ad8d },
    };
    var result: [8]Rgb = undefined;
    for (colors, &result) |color, *rgb| std.mem.writeInt(u24, rgb, color, .big);
    return result;
}

test "Mermaid series keep paper-colored labels legible in both themes" {
    for (std.enums.values(Mode)) |mode| {
        const paper = relativeLuminance(palette(mode).ground);
        for (diagramSeries(mode)) |color| {
            const ink = relativeLuminance(color);
            try std.testing.expect((@max(paper, ink) + 0.05) / (@min(paper, ink) + 0.05) >= 4.5);
        }
    }
}

pub fn xtermRgb(index: u8) Rgb {
    std.debug.assert(index >= 16);
    const levels = [_]u8{ 0, 95, 135, 175, 215, 255 };
    const n: usize = index - 16;
    return if (index < 232) .{ levels[n / 36], levels[n / 6 % 6], levels[n % 6] } else @splat(@intCast(8 + 10 * (@as(u16, index) - 232)));
}

pub fn relativeLuminance(rgb: Rgb) f64 {
    var result: f64 = 0;
    for (rgb, [_]f64{ 0.2126, 0.7152, 0.0722 }) |byte, weight| {
        const s = @as(f64, @floatFromInt(byte)) / 255.0;
        result += weight * (if (s <= 0.04045) s / 12.92 else std.math.pow(f64, (s + 0.055) / 1.055, 2.4));
    }
    return result;
}

pub fn nearestIndex(want: Rgb) u8 {
    var best: u8 = 16;
    var distance: u32 = std.math.maxInt(u32);
    for (16..256) |i| {
        const candidate = xtermRgb(@intCast(i));
        var d: u32 = 0;
        for (want, candidate) |a, b| {
            const delta = @as(i32, a) - b;
            d += @intCast(delta * delta);
        }
        if (d < distance) {
            distance = d;
            best = @intCast(i);
        }
    }
    return best;
}

const Indexed = struct {
    backgrounds: std.enums.EnumArray(Background, u8),
    texts: std.enums.EnumArray(Background, std.enums.EnumArray(Text, u8)),
    thread: u8,
};

const dark_selection_index = 238;
const light_well_index = 230;
const light_attention_index = 58;
const dark_selection_quiet_index = 249;
const light_thread_index = 180;

const indexed = blk: {
    @setEvalBranchQuota(2_000_000);
    var tables = std.enums.EnumArray(Mode, Indexed).initUndefined();
    for (std.enums.values(Mode)) |mode| {
        const table = tables.getPtr(mode);
        for (std.enums.values(Background)) |ground| {
            table.backgrounds.set(ground, if (mode == .dark and ground == .selection) dark_selection_index else if (mode == .light and ground == .well) light_well_index else nearestIndex(background(mode, .direct, ground).direct));
            var colours = std.enums.EnumArray(Text, u8).initUndefined();
            for (std.enums.values(Text)) |role| {
                colours.set(role, if (mode == .light and role == .attention) light_attention_index else if (mode == .dark and ground == .selection and role == .quiet) dark_selection_quiet_index else nearestIndex(text(mode, .direct, role, ground).direct));
            }
            table.texts.set(ground, colours);
        }
        table.thread = if (mode == .light) light_thread_index else nearestIndex(palette(mode).thread);
    }
    break :blk tables;
};

test "THM-1 palette roles retain their cloth colours" {
    const cases = [_]struct { mode: Mode, backgrounds: [3]Rgb, texts: [6]Rgb, rule: Rgb }{
        .{ .mode = .dark, .backgrounds = .{ .{ 0x1b, 0x21, 0x36 }, .{ 0x24, 0x2b, 0x45 }, .{ 0x30, 0x37, 0x4f } }, .texts = .{ .{ 0xf4, 0xed, 0xdc }, .{ 0xdd, 0xd5, 0xc3 }, .{ 0xb7, 0xc2, 0xe8 }, .{ 0xa8, 0x9f, 0x8c }, .{ 0xe6, 0xb8, 0x4a }, .{ 0xe0, 0x8a, 0x72 } }, .rule = .{ 0x4b, 0x53, 0x75 } },
        .{ .mode = .light, .backgrounds = .{ .{ 0xf3, 0xee, 0xe2 }, .{ 0xea, 0xe2, 0xcf }, .{ 0xe2, 0xd7, 0xbd } }, .texts = .{ .{ 0x1a, 0x18, 0x14 }, .{ 0x2f, 0x2b, 0x25 }, .{ 0x1f, 0x2d, 0x6b }, .{ 0x6a, 0x62, 0x53 }, .{ 0x7a, 0x52, 0x00 }, .{ 0x9e, 0x2b, 0x25 } }, .rule = .{ 0xc4, 0xb8, 0x9c } },
    };
    for (cases) |case| {
        for ([_]Background{ .ground, .selvedge, .selection }, case.backgrounds) |role, expected| try std.testing.expectEqual(expected, background(case.mode, .direct, role).direct);
        for (std.enums.values(Background)) |bg| {
            for ([_]Text{ .strong, .body, .indigo, .quiet, .attention, .failure }, case.texts) |role, base| {
                const expected = if (case.mode == .light and role == .quiet and (bg == .selvedge or bg == .selection or bg == .hover))
                    Rgb{ 0x62, 0x5a, 0x4c }
                else if (case.mode == .dark and role == .quiet and bg == .selection)
                    Rgb{ 0xaa, 0xa1, 0x8e }
                else if (case.mode == .dark and role == .failure and (bg == .selection or bg == .hover))
                    Rgb{ 0xeb, 0x9c, 0x84 }
                else
                    base;
                try std.testing.expectEqual(expected, text(case.mode, .direct, role, bg).direct);
            }
            try std.testing.expectEqual(Rgb{ 0x14, 0x14, 0x14 }, text(case.mode, .direct, .on_alert, bg).direct);
        }
        try std.testing.expectEqual(case.rule, thread(case.mode, .direct).direct);
        try std.testing.expectEqual(Rgb{ 0xe9, 0xb1, 0x30 }, background(case.mode, .direct, .alert).direct);
    }
}

test "THM-2 indexed colours use nearest xterm entries with accessible distinct surfaces" {
    for (std.enums.values(Mode)) |mode| {
        for (std.enums.values(Background)) |bg| {
            const expected: u8 = if (mode == .dark and bg == .selection) dark_selection_index else if (mode == .light and bg == .well) light_well_index else nearestIndex(background(mode, .direct, bg).direct);
            try std.testing.expect(expected != 231 and expected != 16);
            try std.testing.expectEqual(expected, background(mode, .indexed, bg).indexed);
            for (std.enums.values(Text)) |fg| {
                const ink: u8 = if (mode == .light and fg == .attention) light_attention_index else if (mode == .dark and bg == .selection and fg == .quiet) dark_selection_quiet_index else nearestIndex(text(mode, .direct, fg, bg).direct);
                try std.testing.expectEqual(ink, text(mode, .indexed, fg, bg).indexed);
            }
        }
        try std.testing.expectEqual(if (mode == .light) light_thread_index else nearestIndex(thread(mode, .direct).direct), thread(mode, .indexed).indexed);
    }
    for (16..256) |i| try std.testing.expectEqual(@as(u8, @intCast(i)), nearestIndex(xtermRgb(@intCast(i))));
}

test "THM-3 surfaces preserve action distinction and message tint" {
    for (std.enums.values(Mode)) |mode| for (std.enums.values(Depth)) |depth| {
        const roles = [_]Background{ .ground, .selvedge, .selection, .hover, .well };
        for (roles, 0..) |role, i| for (roles[i + 1 ..]) |other| try std.testing.expect(!std.meta.eql(background(mode, depth, role), background(mode, depth, other)));
        try std.testing.expect(!std.meta.eql(background(mode, depth, .ground), background(mode, depth, .user_message)));
        const ground = background(mode, .direct, .ground).direct;
        const tint = background(mode, .direct, .selvedge).direct;
        const selection = background(mode, .direct, .selection).direct;
        const message = background(mode, .direct, .user_message).direct;
        const hover = background(mode, .direct, .hover).direct;
        for (ground, tint, message) |a, b, actual| try std.testing.expectEqual(@as(u8, @intCast((@as(u16, a) + b) / 2)), actual);
        for (tint, selection, hover) |a, b, actual| try std.testing.expectEqual(@as(u8, @intCast((@as(u16, a) + b) / 2)), actual);
    };
}

test "THM-4 readable text meets WCAG contrast on its layout backgrounds" {
    const Check = struct {
        fn rgb(color: Color) Rgb {
            return switch (color) {
                .direct => |value| value,
                .indexed => |i| xtermRgb(i),
            };
        }
        fn contrast(a: Color, b: Color) f64 {
            const x = relativeLuminance(rgb(a));
            const y = relativeLuminance(rgb(b));
            return (@max(x, y) + 0.05) / (@min(x, y) + 0.05);
        }
    };
    for (std.enums.values(Mode)) |mode| for (std.enums.values(Depth)) |depth| {
        for ([_]Background{ .ground, .selvedge, .user_message, .selection, .hover, .well }) |bg| {
            for ([_]Text{ .strong, .body, .indigo, .quiet, .attention, .failure }) |fg| {
                const contrast = Check.contrast(text(mode, depth, fg, bg), background(mode, depth, bg));
                if (contrast < 4.5) std.debug.print("{s} {s}: {s} on {s}: {d:.3}\n", .{ @tagName(mode), @tagName(depth), @tagName(fg), @tagName(bg), contrast });
                try std.testing.expect(contrast >= 4.5);
            }
        }
        try std.testing.expect(Check.contrast(text(mode, depth, .on_alert, .alert), background(mode, depth, .alert)) >= 4.5);
    };
}
