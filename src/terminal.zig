//! What the terminal Rui draws in can do. Terminals differ in what they announce and what they
//! support; this file is the one place that knows how, so a new terminal is an entry in `known`
//! rather than a branch in a caller. Replies the terminal sends while Rui runs (its background
//! colour, its width method) land on the same `Caps`.

const std = @import("std");
const gwidth = @import("terminal_width");

pub const Rgb = @import("theme.zig").Rgb;

/// The environment variables that describe the terminal, read once at start.
pub const Environment = struct {
    term: ?[]const u8 = null,
    lc_all: ?[]const u8 = null,
    lc_ctype: ?[]const u8 = null,
    lang: ?[]const u8 = null,
    no_color: ?[]const u8 = null,
    colorterm: ?[]const u8 = null,
    /// The value of each `known` entry's variable.
    recognised: [known.len]?[]const u8 = @splat(null),
    /// `TERM_PROGRAM_VERSION`, which an entry with `since` reads.
    version: ?[]const u8 = null,

    /// `variables` is the process environment, or anything else with `get(name) ?[]const u8`.
    pub fn read(variables: anytype) Environment {
        var environment: Environment = .{
            .term = variables.get("TERM"),
            .lc_all = variables.get("LC_ALL"),
            .lc_ctype = variables.get("LC_CTYPE"),
            .lang = variables.get("LANG"),
            .no_color = variables.get("NO_COLOR"),
            .colorterm = variables.get("COLORTERM"),
            .version = variables.get("TERM_PROGRAM_VERSION"),
        };
        for (known, &environment.recognised) |entry, *value| value.* = variables.get(entry.variable);
        return environment;
    }

    /// Whether Rui may draw a full-screen interface; `TERM=dumb` cannot address the cursor.
    pub fn interactive(self: Environment) bool {
        const term = self.term orelse return true;
        return !std.mem.eql(u8, term, "dumb");
    }

    /// A non-empty `NO_COLOR` asks for no colour anywhere Rui writes to a terminal.
    pub fn colour(self: Environment) bool {
        return !nonEmpty(self.no_color);
    }

    pub fn caps(self: Environment) Caps {
        const locale = for ([_]?[]const u8{ self.lc_all, self.lc_ctype, self.lang }) |value| {
            if (value) |text| if (text.len != 0) break text;
        } else null;
        const utf8 = if (locale) |text| for (0..text.len) |at| {
            if (std.ascii.startsWithIgnoreCase(text[at..], "utf-8") or std.ascii.startsWithIgnoreCase(text[at..], "utf8")) break true;
        } else false else true;
        return .{ .unicode = utf8, .depth = self.depth() };
    }

    fn depth(self: Environment) Caps.Depth {
        if (!self.colour()) return .none;
        if (self.colorterm) |colorterm| if (std.mem.eql(u8, colorterm, "truecolor") or std.mem.eql(u8, colorterm, "24bit")) return .direct;
        return if (self.knownTerminal()) |entry| entry.depth else .indexed;
    }

    fn knownTerminal(self: Environment) ?Known {
        const multiplexed = if (self.term) |term| std.mem.startsWith(u8, term, "screen") or std.mem.startsWith(u8, term, "tmux") else false;
        for (known, self.recognised) |entry, value| {
            if (entry.outer and multiplexed) continue;
            if (entry.matches(value, self.version)) return entry;
        }
        return null;
    }
};

fn nonEmpty(value: ?[]const u8) bool {
    return if (value) |text| text.len != 0 else false;
}

/// A terminal whose differences Rui knows, recognised by a variable it sets in the environment
/// of the programs it runs. `depth` is the colour depth it supports when `COLORTERM` is absent,
/// which SSH and some terminals leave unset; `TERM` is the one variable SSH passes on.
const Known = struct {
    name: []const u8,
    variable: []const u8,
    value: Value = .set,
    /// The lowest leading number of `TERM_PROGRAM_VERSION` the entry covers.
    since: ?u32 = null,
    /// The variable names the terminal outside a multiplexer, which passes it on unchanged
    /// (screen 4, tmux before 3.2) without drawing RGB colours itself, so a multiplexer's `TERM` overrides it.
    outer: bool = false,
    depth: Caps.Depth,

    const Value = union(enum) { set, equals: []const u8, ends_with: []const u8 };

    fn matches(self: Known, found: ?[]const u8, version: ?[]const u8) bool {
        const text = found orelse return false;
        const named = switch (self.value) {
            .set => text.len != 0,
            .equals => |want| std.mem.eql(u8, text, want),
            .ends_with => |want| std.mem.endsWith(u8, text, want),
        };
        const since = self.since orelse return named;
        return named and leadingNumber(version orelse return false) >= since;
    }
};

fn leadingNumber(text: []const u8) u32 {
    const end = std.mem.indexOfNone(u8, text, "0123456789") orelse text.len;
    return std.fmt.parseInt(u32, text[0..end], 10) catch 0;
}

const known = [_]Known{
    // WSL forwards WT_SESSION from Windows Terminal but drops COLORTERM.
    .{ .name = "Windows Terminal", .variable = "WT_SESSION", .depth = .direct },
    // terminfo's convention for entries whose colours are RGB, such as xterm-direct.
    .{ .name = "direct-colour terminfo", .variable = "TERM", .value = .{ .ends_with = "-direct" }, .depth = .direct },
    .{ .name = "kitty", .variable = "TERM", .value = .{ .equals = "xterm-kitty" }, .depth = .direct },
    .{ .name = "Ghostty", .variable = "TERM", .value = .{ .equals = "xterm-ghostty" }, .depth = .direct },
    .{ .name = "WezTerm", .variable = "TERM", .value = .{ .equals = "wezterm" }, .depth = .direct },
    .{ .name = "Alacritty", .variable = "TERM", .value = .{ .equals = "alacritty" }, .depth = .direct },
    .{ .name = "iTerm2", .variable = "TERM_PROGRAM", .outer = true, .value = .{ .equals = "iTerm.app" }, .depth = .direct },
    .{ .name = "WezTerm", .variable = "TERM_PROGRAM", .outer = true, .value = .{ .equals = "WezTerm" }, .depth = .direct },
    .{ .name = "Ghostty", .variable = "TERM_PROGRAM", .outer = true, .value = .{ .equals = "ghostty" }, .depth = .direct },
    .{ .name = "VS Code", .variable = "TERM_PROGRAM", .outer = true, .value = .{ .equals = "vscode" }, .depth = .direct },
    // Terminal on macOS 26 (version 470) is the first to draw RGB colours; older ones misread them.
    .{ .name = "Terminal", .variable = "TERM_PROGRAM", .outer = true, .value = .{ .equals = "Apple_Terminal" }, .since = 470, .depth = .direct },
};

pub const Caps = struct {
    unicode: bool = true,

    width: gwidth.Method = .wcwidth,

    /// Whether the terminal places images (kitty graphics) at a known cell size, so history can draw image tiles.
    images: bool = false,

    depth: Depth = .direct,

    background: ?Rgb = null,

    pub const Depth = enum { none, indexed, direct };

    /// What the terminal answered about images: whether it speaks kitty graphics, and its size in cells and pixels.
    pub const Graphics = struct {
        kitty: bool = false,
        columns: u16 = 0,
        rows: u16 = 0,
        width_pix: u16 = 0,
        height_pix: u16 = 0,

        /// Images are placed only with kitty graphics and a known cell size: a nonzero cell in pixels both ways.
        fn placesImages(self: Graphics) bool {
            if (!self.kitty or self.columns == 0 or self.rows == 0) return false;
            return self.width_pix / self.columns != 0 and self.height_pix / self.rows != 0;
        }
    };

    /// Takes what the terminal answered: the width method it measures graphemes with, and what it said about images.
    pub fn answered(self: *Caps, width: gwidth.Method, graphics: Graphics) void {
        self.width = width;
        self.images = graphics.placesImages();
    }

    /// Takes the width method the screen measured at startup, before the terminal answers.
    pub fn measuredAt(self: *Caps, width: gwidth.Method) void {
        self.width = width;
    }

    /// Takes the background colour the terminal reported.
    pub fn backgroundReported(self: *Caps, rgb: Rgb) void {
        self.background = rgb;
    }

    /// How the terminal measures a character's width, which every text measure must match.
    pub fn measure(self: Caps) gwidth.Method {
        return self.width;
    }

    /// Whether the terminal places images at a known cell size, so history can draw image tiles.
    pub fn placesImages(self: Caps) bool {
        return self.images;
    }

    /// Whether the terminal draws Unicode marks; when not, drawing falls back to ASCII.
    pub fn drawsUnicode(self: Caps) bool {
        return self.unicode;
    }

    /// The terminal shows no colour, so dimming falls back to the dim attribute.
    pub fn colourless(self: Caps) bool {
        return self.depth == .none;
    }

    pub fn skin(self: Caps) Skin {
        const rgb = self.background orelse return .night;
        const luminance = 2126 * @as(u32, rgb[0]) + 7152 * @as(u32, rgb[1]) + 722 * @as(u32, rgb[2]);
        return if (luminance >= 10000 * 128) .day else .night;
    }
};

pub const Skin = enum { day, night };

fn windowsTerminal(session: []const u8) [known.len]?[]const u8 {
    var recognised: [known.len]?[]const u8 = @splat(null);
    recognised[0] = session;
    return recognised;
}

test "caps follow the locale that sets the character set, NO_COLOR, COLORTERM and known terminals" {
    const session = "5f8a6c2e-3b1d-4e7a-9c0f-1a2b3c4d5e6f";
    for ([_]struct { Environment, Caps }{
        .{ .{}, .{ .depth = .indexed } },
        .{ .{ .lang = "en_US.UTF-8" }, .{ .depth = .indexed } },
        .{ .{ .lang = "C" }, .{ .unicode = false, .depth = .indexed } },
        .{ .{ .lang = "C.utf8" }, .{ .depth = .indexed } },
        .{ .{ .lc_all = "C", .lang = "en_US.UTF-8" }, .{ .unicode = false, .depth = .indexed } },
        .{ .{ .lc_all = "", .lc_ctype = "POSIX", .lang = "en_US.UTF-8" }, .{ .unicode = false, .depth = .indexed } },
        .{ .{ .lc_ctype = "en_GB.utf-8", .lang = "C" }, .{ .depth = .indexed } },
        .{ .{ .lang = "C", .no_color = "1" }, .{ .unicode = false, .depth = .none } },
        .{ .{ .no_color = "1", .colorterm = "truecolor" }, .{ .depth = .none } },
        .{ .{ .no_color = "" }, .{ .depth = .indexed } },
        .{ .{ .colorterm = "truecolor" }, .{} },
        .{ .{ .colorterm = "24bit" }, .{} },
        .{ .{ .colorterm = "yes" }, .{ .depth = .indexed } },
        .{ .{ .recognised = windowsTerminal(session) }, .{} },
        .{ .{ .recognised = windowsTerminal("") }, .{ .depth = .indexed } },
        .{ .{ .recognised = windowsTerminal(session), .no_color = "1" }, .{ .depth = .none } },
    }) |case| try std.testing.expectEqual(case[1], case[0].caps());
}

test "colour depth follows the TERM and TERM_PROGRAM of terminals that draw RGB colours" {
    const Pairs = struct {
        pairs: []const [2][]const u8,
        fn get(self: @This(), name: []const u8) ?[]const u8 {
            for (self.pairs) |pair| if (std.mem.eql(u8, pair[0], name)) return pair[1];
            return null;
        }
    };
    for ([_]struct { []const [2][]const u8, Caps.Depth }{
        .{ &.{.{ "TERM", "xterm-256color" }}, .indexed },
        .{ &.{.{ "TERM", "xterm-direct" }}, .direct },
        .{ &.{.{ "TERM", "direct" }}, .indexed },
        .{ &.{.{ "TERM", "xterm-kitty" }}, .direct },
        .{ &.{.{ "TERM", "xterm-ghostty" }}, .direct },
        .{ &.{.{ "TERM", "wezterm" }}, .direct },
        .{ &.{.{ "TERM", "alacritty" }}, .direct },
        .{ &.{ .{ "TERM", "xterm-kitty" }, .{ "NO_COLOR", "1" } }, .none },
        .{ &.{.{ "TERM_PROGRAM", "iTerm.app" }}, .direct },
        .{ &.{.{ "TERM_PROGRAM", "WezTerm" }}, .direct },
        .{ &.{.{ "TERM_PROGRAM", "ghostty" }}, .direct },
        .{ &.{.{ "TERM_PROGRAM", "vscode" }}, .direct },
        .{ &.{.{ "TERM_PROGRAM", "tmux" }}, .indexed },
        .{ &.{.{ "TERM_PROGRAM", "Apple_Terminal" }}, .indexed },
        .{ &.{ .{ "TERM_PROGRAM", "Apple_Terminal" }, .{ "TERM_PROGRAM_VERSION", "455.1" } }, .indexed },
        .{ &.{ .{ "TERM_PROGRAM", "Apple_Terminal" }, .{ "TERM_PROGRAM_VERSION", "470" } }, .direct },
        .{ &.{ .{ "TERM_PROGRAM", "Apple_Terminal" }, .{ "TERM_PROGRAM_VERSION", "471.2" } }, .direct },
        .{ &.{ .{ "TERM_PROGRAM", "Apple_Terminal" }, .{ "TERM_PROGRAM_VERSION", "beta" } }, .indexed },
        .{ &.{ .{ "TERM_PROGRAM", "iTerm.app" }, .{ "TERM_PROGRAM_VERSION", "1" } }, .direct },
        .{ &.{ .{ "TERM", "xterm-256color" }, .{ "TERM_PROGRAM", "iTerm.app" } }, .direct },
        .{ &.{ .{ "TERM", "screen-256color" }, .{ "TERM_PROGRAM", "iTerm.app" } }, .indexed },
        .{ &.{ .{ "TERM", "tmux-256color" }, .{ "TERM_PROGRAM", "ghostty" } }, .indexed },
        .{ &.{ .{ "TERM", "screen" }, .{ "TERM_PROGRAM", "Apple_Terminal" }, .{ "TERM_PROGRAM_VERSION", "470" } }, .indexed },
    }) |case| try std.testing.expectEqual(case[1], Environment.read(Pairs{ .pairs = case[0] }).caps().depth);
}

test "the environment is read once from the names each terminal sets" {
    const Variables = struct {
        fn get(_: @This(), name: []const u8) ?[]const u8 {
            for ([_][2][]const u8{ .{ "TERM", "dumb" }, .{ "NO_COLOR", "1" }, .{ "WT_SESSION", "5f8a6c2e" } }) |pair| {
                if (std.mem.eql(u8, pair[0], name)) return pair[1];
            }
            return null;
        }
    };
    const environment: Environment = .read(Variables{});
    try std.testing.expect(!environment.interactive());
    try std.testing.expect(!environment.colour());
    try std.testing.expectEqualStrings("5f8a6c2e", environment.recognised[0].?);
    try std.testing.expect((Environment{ .term = "xterm-256color" }).interactive());
    try std.testing.expect((Environment{}).interactive());
    try std.testing.expect((Environment{ .no_color = "" }).colour());
}

test "the skin follows the terminal's background, night when it gave none" {
    try std.testing.expectEqual(Skin.night, (Caps{}).skin());
    try std.testing.expectEqual(Skin.night, (Caps{ .background = .{ 0x12, 0x18, 0x33 } }).skin());
    try std.testing.expectEqual(Skin.night, (Caps{ .background = .{ 0, 0, 0 } }).skin());
    try std.testing.expectEqual(Skin.day, (Caps{ .background = .{ 0xf3, 0xee, 0xe2 } }).skin());
    try std.testing.expectEqual(Skin.day, (Caps{ .background = .{ 0xff, 0xff, 0xff } }).skin());
    try std.testing.expectEqual(Skin.day, (Caps{ .background = .{ 128, 128, 128 } }).skin());
    try std.testing.expectEqual(Skin.night, (Caps{ .background = .{ 127, 127, 127 } }).skin());
    try std.testing.expectEqual(Skin.day, (Caps{ .background = .{ 0, 200, 0 } }).skin());
    try std.testing.expectEqual(Skin.night, (Caps{ .background = .{ 0, 0, 255 } }).skin());
}

test "a terminal places images only with kitty graphics and a known cell size" {
    const sized: Caps.Graphics = .{ .kitty = true, .columns = 80, .rows = 24, .width_pix = 800, .height_pix = 480 };
    for ([_]struct { Caps.Graphics, bool }{
        .{ sized, true },
        .{ .{ .columns = 80, .rows = 24, .width_pix = 800, .height_pix = 480 }, false },
        .{ .{ .kitty = true }, false },
        .{ .{ .kitty = true, .columns = 80, .rows = 24, .width_pix = 79, .height_pix = 480 }, false },
        .{ .{ .kitty = true, .columns = 80, .rows = 24, .width_pix = 800, .height_pix = 23 }, false },
        .{ .{ .kitty = true, .columns = 80, .rows = 24, .width_pix = 80, .height_pix = 24 }, true },
        .{ .{ .kitty = true, .columns = 0, .rows = 24, .width_pix = 800, .height_pix = 480 }, false },
        .{ .{ .kitty = true, .columns = 80, .rows = 0, .width_pix = 800, .height_pix = 480 }, false },
    }) |case| {
        errdefer std.debug.print("graphics={any}\n", .{case[0]});
        var caps: Caps = .{};
        caps.answered(.unicode, case[0]);
        try std.testing.expectEqual(case[1], caps.placesImages());
        try std.testing.expectEqual(gwidth.Method.unicode, caps.measure());
    }
}
