const std = @import("std");

/// RFC 6749 §3.3: a scope-token is %x21 / %x23-5B / %x5D-7E, and a scope separates them by spaces.
pub fn valid(scope: []const u8) bool {
    var tokens = std.mem.tokenizeScalar(u8, scope, ' ');
    if (tokens.peek() == null) return false;
    while (tokens.next()) |token| for (token) |byte| switch (byte) {
        0x21, 0x23...0x5b, 0x5d...0x7e => {},
        else => return false,
    };
    return true;
}

pub fn unite(buffer: []u8, scopes: []const []const u8) error{TooLong}![]const u8 {
    var used: usize = 0;
    for (scopes) |scope| {
        var tokens = std.mem.tokenizeScalar(u8, scope, ' ');
        next: while (tokens.next()) |token| {
            var kept = std.mem.tokenizeScalar(u8, buffer[0..used], ' ');
            while (kept.next()) |other| if (std.mem.eql(u8, other, token)) continue :next;
            const space: usize = @intFromBool(used != 0);
            if (space + token.len > buffer.len - used) return error.TooLong;
            if (space != 0) buffer[used] = ' ';
            @memcpy(buffer[used + space ..][0..token.len], token);
            used += space + token.len;
        }
    }
    return buffer[0..used];
}

pub fn writeShellWord(out: *std.Io.Writer, word: []const u8) std.Io.Writer.Error!void {
    const bare = word.len != 0 and word[0] != '-' and for (word) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and std.mem.indexOfScalar(u8, "_-.:/", byte) == null) break false;
    } else true;
    if (bare) return out.writeAll(word);
    try out.writeByte('\'');
    for (word) |byte| if (byte == '\'') try out.writeAll("'\\''") else try out.writeByte(byte);
    try out.writeByte('\'');
}

test "MCP sign-in challenge: a scope is space separated RFC 6749 scope-tokens" {
    for ([_]struct { []const u8, bool }{
        .{ "files:write", true },
        .{ "a b  c", true },
        .{ "!#[]~'$`;", true },
        .{ "", false },
        .{ "  ", false },
        .{ "a\"b", false },
        .{ "a\\b", false },
        .{ "a\tb", false },
        .{ "a\nb", false },
        .{ "a\x7f", false },
        .{ "\xc3\xa9", false },
    }) |case| try std.testing.expectEqual(case[1], valid(case[0]));
}

test "MCP sign-in challenge: united scopes keep first order without duplicates and never drop one" {
    var buffer: [16]u8 = undefined;
    try std.testing.expectEqualStrings("b a c", try unite(&buffer, &.{ "b a", "", "a c b" }));
    try std.testing.expectEqualStrings("", try unite(&buffer, &.{ "", " " }));
    try std.testing.expectEqualStrings("12345678 1234567", try unite(&buffer, &.{ "12345678", "1234567 12345678" }));
    try std.testing.expectError(error.TooLong, unite(&buffer, &.{ "12345678", "12345678x" }));
}

test "MCP sign-in challenge: a shell word is bare only when every byte is safe" {
    var buffer: [64]u8 = undefined;
    for ([_]struct { []const u8, []const u8 }{
        .{ "files:write", "files:write" },
        .{ "a/b.c_d-e", "a/b.c_d-e" },
        .{ "a b", "'a b'" },
        .{ "-x", "'-x'" },
        .{ "$(id);`x`", "'$(id);`x`'" },
        .{ "it's", "'it'\\''s'" },
        .{ "*", "'*'" },
        .{ "", "''" },
    }) |case| {
        var out: std.Io.Writer = .fixed(&buffer);
        try writeShellWord(&out, case[0]);
        try std.testing.expectEqualStrings(case[1], out.buffered());
    }
}
