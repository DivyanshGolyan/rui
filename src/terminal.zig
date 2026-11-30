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
    /// Set by terminals in `known`; a set, non-empty variable names the terminal.
    recognised: [known.len]?[]const u8 = @splat(null),

    /// `variables` is the process environment, or anything else with `get(name) ?[]const u8`.
    pub fn read(variables: anytype) Environment {
        var environment: Environment = .{
            .term = variables.get("TERM"),
            .lc_all = variables.get("LC_ALL"),
            .lc_ctype = variables.get("LC_CTYPE"),
            .lang = variables.get("LANG"),
            .no_color = variables.get("NO_COLOR"),
            .colorterm = variables.get("COLORTERM"),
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
        for (known, self.recognised) |entry, value| if (nonEmpty(value)) return entry;
        return null;
    }
};

fn nonEmpty(value: ?[]const u8) bool {
    return if (value) |text| text.len != 0 else false;
}

/// A terminal whose differences Rui knows, recognised by a variable it sets in the environment
/// of the programs it runs. `depth` is the colour depth it supports when `COLORTERM` is absent.
const Known = struct { name: []const u8, variable: []const u8, depth: Caps.Depth };

const known = [_]Known{
    // WSL forwards WT_SESSION from Windows Terminal but drops COLORTERM.
    .{ .name = "Windows Terminal", .variable = "WT_SESSION", .depth = .direct },
};

pub const Caps = struct {
    unicode: bool = true,

    width: gwidth.Method = .wcwidth,

    depth: Depth = .direct,

    background: ?Rgb = null,

    pub const Depth = enum { none, indexed, direct };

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
