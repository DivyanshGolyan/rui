const std = @import("std");

pub const BuiltInTool = enum(u4) { configure_mcp_server = 13, find_tools = 1, list_mcp_servers = 14, list_models = 12, message_agent = 2, read_image, read_transcript, search_sessions = 11, shell = 15, start_agent = 6, stop_action, timer = 10, watch_github = 8, web_search = 9 };

pub const legacy_pr_name = "watch_github_pr";
pub const clock_name = @import("codecs/responses_clock.zig").name;

pub const ReportedBuiltIn = blk: {
    var names: []const []const u8 = &.{};
    for (std.meta.fieldNames(BuiltInTool)) |name| names = names ++ .{name};
    names = names ++ .{ "bash", "skill", legacy_pr_name, clock_name };
    var values: [names.len]u8 = undefined;
    for (&values, 0..) |*value, i| value.* = @intCast(i);
    break :blk @Enum(u8, .exhaustive, names, &values);
};

pub const Selection = std.enums.EnumSet(BuiltInTool);

pub fn shown(tool: BuiltInTool) []const u8 {
    return switch (tool) {
        .web_search => "web search",
        else => @tagName(tool),
    };
}

pub fn shownName(name: []const u8) []const u8 {
    const tool = std.meta.stringToEnum(BuiltInTool, name) orelse return name;
    return shown(tool);
}

test "SUI-168 a built-in tool is shown by its tag except web search, and any other name is shown unchanged" {
    for (std.enums.values(BuiltInTool)) |tool| {
        const expected = if (tool == .web_search) "web search" else @tagName(tool);
        try std.testing.expectEqualStrings(expected, shown(tool));
        try std.testing.expectEqualStrings(expected, shownName(@tagName(tool)));
    }
    for ([_][]const u8{ "mcp__x", "web search", "lookup", "none", "" }) |name| {
        try std.testing.expectEqualStrings(name, shownName(name));
    }
}
