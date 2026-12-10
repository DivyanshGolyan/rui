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

test "every script spells the dot and the ellipsis, and ascii stays ascii" {
    for (std.enums.values(Script)) |script| {
        const set = get(script);
        try std.testing.expect(set.dot.len != 0 and set.ellipsis.len != 0);
        if (script == .ascii) try std.testing.expectEqual(1, set.ellipsis.len);
        if (script == .ascii) for ([_][]const u8{ set.dot, set.ellipsis }) |text| for (text) |byte| try std.testing.expect(byte < 0x80);
    }
    try std.testing.expectEqualStrings("…", of(true).ellipsis);
    try std.testing.expectEqualStrings("-", of(false).dot);
}
