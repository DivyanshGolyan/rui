const std = @import("std");
const connection = @import("connection.zig");
const route = @import("provider_route.zig");
const Provider = @import("provider_name.zig").Provider;

pub const max_bytes: usize = size: {
    var longest: usize = connection.max_name_bytes;
    for (std.enums.values(Provider)) |provider| {
        if (provider.facts().sign_in_title) |text| longest = @max(longest, text.len);
    }
    break :size longest;
};

pub fn builtin(name: connection.Name) ?[]const u8 {
    const provider = route.builtInOf(name) orelse return null;
    return provider.facts().sign_in_title;
}

pub fn title(name: *const connection.Name) []const u8 {
    return builtin(name.*) orelse name.slice();
}

test "ChatGPT connection titles distinguish the sign-in methods and retain other names" {
    for ([_][2][]const u8{ .{ "codex", "ChatGPT (device code)" }, .{ "chatgpt", "ChatGPT (browser)" }, .{ "openai", "openai" }, .{ "work", "work" } }) |case| {
        const name = connection.Name.parse(case[0]).?;
        try std.testing.expectEqualStrings(case[1], title(&name));
    }
}
