const std = @import("std");

pub const Script = enum {
    unicode,
    ascii,

    pub fn of(unicode: bool) Script {
        return if (unicode) .unicode else .ascii;
    }
};

pub const Glyphs = struct { dot: []const u8, ellipsis: []const u8 };

pub const table = std.enums.EnumArray(Script, Glyphs).init(.{
    .unicode = .{ .dot = "·", .ellipsis = "…" },
    .ascii = .{ .dot = "-", .ellipsis = "." },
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
    try std.testing.expectEqualStrings("Loading skills.", text(false, "Loading skills…"));
    try std.testing.expectEqualStrings(" Couldn't refresh - esc ", text(false, " Couldn't refresh · esc "));
}

test "every script spells the dot and the ellipsis, and ascii stays ascii" {
    for (std.enums.values(Script)) |script| {
        const set = get(script);
        try std.testing.expect(set.dot.len != 0 and set.ellipsis.len != 0);
        if (script == .ascii) try std.testing.expectEqual(1, set.ellipsis.len);
        if (script == .ascii) for ([_][]const u8{ set.dot, set.ellipsis }) |shown| for (shown) |byte| try std.testing.expect(byte < 0x80);
    }
    try std.testing.expectEqualStrings("…", of(true).ellipsis);
    try std.testing.expectEqualStrings("-", of(false).dot);
}
