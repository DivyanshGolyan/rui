const std = @import("std");

pub const Script = enum {
    unicode,
    ascii,

    pub fn of(unicode: bool) Script {
        return if (unicode) .unicode else .ascii;
    }
};

pub const Glyphs = struct { dot: []const u8, ellipsis: []const u8, separator: []const u8 };

pub const table = std.enums.EnumArray(Script, Glyphs).init(.{
    .unicode = .{ .dot = "·", .ellipsis = "…", .separator = " · " },
    .ascii = .{ .dot = "-", .ellipsis = "...", .separator = " - " },
});

pub fn get(script: Script) Glyphs {
    return table.get(script);
}

pub fn of(unicode: bool) Glyphs {
    return get(.of(unicode));
}

pub fn text(unicode: bool, comptime words: []const u8) []const u8 {
    return if (unicode) words else comptime ascii(words);
}

/// How `script` spells one Unicode glyph that glyphs owns, or null when glyphs doesn't own it.
pub fn spell(glyph: []const u8, script: Script) ?[]const u8 {
    const from = table.get(.unicode);
    const to = table.get(script);
    if (std.mem.eql(u8, glyph, from.dot)) return to.dot;
    if (std.mem.eql(u8, glyph, from.ellipsis)) return to.ellipsis;
    return null;
}

/// Words written with the Unicode dot and ellipsis, spelled for `script`; for words a core wrote without knowing the terminal.
pub fn project(out: *std.Io.Writer, words: []const u8, script: Script) std.Io.Writer.Error!void {
    if (script == .unicode) return out.writeAll(words);
    const from = table.get(.unicode);
    const to = table.get(script);
    var rest = words;
    while (rest.len != 0) {
        if (std.mem.startsWith(u8, rest, from.ellipsis)) {
            try out.writeAll(to.ellipsis);
            rest = rest[from.ellipsis.len..];
        } else if (std.mem.startsWith(u8, rest, from.dot)) {
            try out.writeAll(to.dot);
            rest = rest[from.dot.len..];
        } else {
            try out.writeByte(rest[0]);
            rest = rest[1..];
        }
    }
}

test "project spells runtime words like text spells fixed ones" {
    inline for (.{ "Not sent · ctrl+r retries", "Loading skills…", "界 · é…", "" }) |words| for ([_]bool{ true, false }) |unicode| {
        var buffer: [64]u8 = undefined;
        var out = std.Io.Writer.fixed(&buffer);
        try project(&out, words, .of(unicode));
        try std.testing.expectEqualStrings(text(unicode, words), out.buffered());
    };
}

fn ascii(comptime words: []const u8) []const u8 {
    comptime {
        var out: []const u8 = "";
        var rest = words;
        while (rest.len != 0) {
            if (std.mem.startsWith(u8, rest, table.get(.unicode).ellipsis)) {
                out = out ++ table.get(.ascii).ellipsis;
                rest = rest[table.get(.unicode).ellipsis.len..];
            } else if (std.mem.startsWith(u8, rest, table.get(.unicode).dot)) {
                out = out ++ table.get(.ascii).dot;
                rest = rest[table.get(.unicode).dot.len..];
            } else {
                out = out ++ rest[0..1];
                rest = rest[1..];
            }
        }
        return out;
    }
}

test "text swaps only the dot and the ellipsis for ascii" {
    try std.testing.expectEqualStrings("Loading skills…", text(true, "Loading skills…"));
    try std.testing.expectEqualStrings("Loading skills...", text(false, "Loading skills…"));
    try std.testing.expectEqualStrings(" Couldn't refresh - esc ", text(false, " Couldn't refresh · esc "));
}

test "every script spells the dot and the ellipsis, and ascii stays ascii" {
    for (std.enums.values(Script)) |script| {
        const set = get(script);
        try std.testing.expect(set.dot.len != 0 and set.ellipsis.len != 0);
        if (script == .ascii) for ([_][]const u8{ set.dot, set.ellipsis }) |shown| for (shown) |byte| try std.testing.expect(byte < 0x80);
    }
    try std.testing.expectEqualStrings("…", of(true).ellipsis);
    try std.testing.expectEqualStrings("-", of(false).dot);
}
