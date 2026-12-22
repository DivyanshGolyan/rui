const std = @import("std");

/// OpenAI: a function name is 1-64 bytes of [A-Za-z0-9_-].
pub const max_bytes = 64;

pub const max_tools = 128;
pub const max_app_records = 16;
pub const max_app_names_bytes = max_app_records * max_bytes + max_app_records - 1;
pub const max_offered_tools = max_tools + max_app_records;
pub const max_list_name_bytes = 4096;

pub const max_names_bytes = max_list_name_bytes + max_tools - 1;
pub const max_offered_list_name_bytes = max_list_name_bytes + max_app_names_bytes + 1;
pub const max_offered_names_bytes = max_names_bytes + 1 + max_app_names_bytes + 1;

pub const max_names_json_bytes = 2 + max_list_name_bytes + 2 * max_tools + max_tools - 1;
pub const max_offered_names_json_bytes = 2 + max_offered_list_name_bytes + 2 * max_offered_tools + max_offered_tools - 1;

pub fn valid(name: []const u8) bool {
    if (name.len == 0 or name.len > max_bytes) return false;
    for (name) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-') return false;
    return true;
}

pub fn writeNamesJson(writer: *std.Io.Writer, names: []const []const u8) std.Io.Writer.Error!void {
    try writer.writeAll("[");
    for (names, 0..) |name, index| {
        if (index != 0) try writer.writeAll(",");
        try writer.writeAll("\"");
        try writer.writeAll(name);
        try writer.writeAll("\"");
    }
    try writer.writeAll("]");
}

pub const max_remote_bytes = 128;

pub fn validRemote(name: []const u8) bool {
    if (name.len == 0 or name.len > max_remote_bytes) return false;
    for (name) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-' and byte != '.') return false;
    return true;
}

pub const McpAlias = struct {
    name: []const u8,
    kind: Kind,

    pub const Kind = enum { literal, qualified, hashed };
};

pub fn mcpAlias(server: []const u8, remote: []const u8, qualified: bool, buffer: *[max_bytes]u8) ?McpAlias {
    if (!valid(server) or !validRemote(remote)) return null;

    var full: [max_bytes + 2 + max_remote_bytes]u8 = undefined;
    const candidate = if (qualified)
        std.fmt.bufPrint(&full, "{s}__{s}", .{ server, remote }) catch unreachable
    else
        remote;
    if (valid(candidate)) {
        if (!qualified) return .{ .name = remote, .kind = .literal };
        @memcpy(buffer[0..candidate.len], candidate);
        return .{ .name = buffer[0..candidate.len], .kind = .qualified };
    }

    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(server);
    hash.update("\x00");
    hash.update(remote);
    const digest = hash.finalResult();
    const suffix = std.fmt.bytesToHex(digest[0..4].*, .lower);
    const n = @min(candidate.len, max_bytes - 1 - suffix.len);
    for (candidate[0..n], buffer[0..n]) |byte, *out| out.* = if (byte == '.') '_' else byte;
    buffer[n] = '_';
    @memcpy(buffer[n + 1 ..][0..suffix.len], &suffix);
    return .{ .name = buffer[0 .. n + 1 + suffix.len], .kind = .hashed };
}

test "MCP aliases keep provider names and distinguish remote spellings within provider limits" {
    const long = @as([128]u8, @splat('r'));
    const Row = struct { server: []const u8 = "srv", remote: []const u8, qualified: bool = false, expected: ?[]const u8 };
    for ([_]Row{
        .{ .remote = "get_data", .expected = "get_data" },
        .{ .remote = "A__b-2", .expected = "A__b-2" },
        .{ .server = "docs", .remote = "fetch.page", .expected = "fetch_page_c810532d" },
        .{ .server = "other", .remote = "fetch.page", .expected = "fetch_page_b57d5f84" },
        .{ .server = "docs", .remote = "fetch_page", .expected = "fetch_page" },
        .{ .server = "docs", .remote = "fetch_page.", .expected = "fetch_page__2d91d313" },
        .{ .server = "docs", .remote = "fetch.page_", .expected = "fetch_page__70010d65" },
        .{ .server = "docs", .remote = ".", .expected = "__38b6f6b5" },
        .{ .remote = "get_data", .qualified = true, .expected = "srv__get_data" },
        .{ .remote = long[0..59], .qualified = true, .expected = "srv__" ++ long[0..59] },
        .{ .remote = long[0..60], .qualified = true, .expected = "srv__" ++ long[0..50] ++ "_acbad4e7" },
        .{ .server = &@as([64]u8, @splat('s')), .remote = "run", .qualified = true, .expected = @as([55]u8, @splat('s')) ++ "_4b3b351e" },
        .{ .remote = long[0..64], .expected = long[0..64] },
        .{ .remote = long[0..65], .expected = long[0..55] ++ "_6056f005" },
        .{ .remote = &long, .expected = long[0..55] ++ "_502dd6f6" },
        .{ .remote = long[0..127] ++ "z", .expected = long[0..55] ++ "_68ea7ee3" },
        .{ .remote = long ++ "r", .expected = null },
        .{ .remote = "", .expected = null },
        .{ .remote = "café", .expected = null },
        .{ .remote = "a/b", .expected = null },
    }) |row| {
        var buffer: [64]u8 = undefined;
        const alias = mcpAlias(row.server, row.remote, row.qualified, &buffer);
        try std.testing.expectEqualDeep(row.expected, if (alias) |a| a.name else null);
    }
}
