const std = @import("std");

pub fn isUrl(text: []const u8) bool {
    return std.mem.startsWith(u8, text, "https://") or std.mem.startsWith(u8, text, "http://");
}

pub const Target = union(enum) {
    url: []const u8,
    local: struct { command: []const u8, args: []const []const u8 },

    pub fn parse(arena: std.mem.Allocator, input: []const u8) !Target {
        const text = std.mem.trim(u8, input, " \t");
        if (text.len == 0) return error.EndpointRequired;
        if (isUrl(text)) {
            const uri = std.Uri.parse(text) catch return error.InvalidUrl;
            if (uri.host == null or uri.host.?.isEmpty() or uri.user != null or std.mem.findAny(u8, text, " \t\r\n") != null) return error.InvalidUrl;
            return .{ .url = text };
        }
        if (text[0] == '{' or text[0] == '[') return error.ExpectedTarget;
        var words = try std.process.Args.IteratorGeneral(.{ .single_quotes = true }).init(arena, text);
        const command = words.next() orelse return error.EndpointRequired;
        if (command.len == 0) return error.EndpointRequired;
        if (std.mem.findScalar(u8, command, ':') != null) return error.InvalidUrl;
        if (command[0] != '/' and command[0] != '.' and std.mem.findScalar(u8, command, '.') != null and command.len == text.len) return error.InvalidUrl;
        var args: std.ArrayList([]const u8) = .empty;
        while (words.next()) |arg| try args.append(arena, arg);
        return .{ .local = .{ .command = command, .args = args.items } };
    }

    pub fn suggestedName(self: Target) []const u8 {
        switch (self) {
            .url => |url| {
                var labels = std.mem.tokenizeAny(u8, url[std.mem.find(u8, url, "://").? + 3 ..], ".:/?#");
                const first = labels.next() orelse return "";
                if (std.mem.eql(u8, first, "mcp") or std.mem.eql(u8, first, "www")) return labels.next() orelse first;
                return first;
            },
            .local => |local| {
                const executable = std.fs.path.basename(local.command);
                if (std.mem.eql(u8, executable, "npx") or std.mem.eql(u8, executable, "uvx")) {
                    for (local.args) |arg| {
                        if (arg.len == 0 or arg[0] == '-') continue;
                        const package = std.fs.path.basename(arg);
                        return package[0 .. std.mem.findScalar(u8, package, '@') orelse package.len];
                    }
                }
                return executable;
            },
        }
    }
};

test "MCP target separates startup arguments without evaluating a shell or probing a URL" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const remote = try Target.parse(a, " https://mcp.example.com/mcp ");
    try std.testing.expectEqualStrings("example", remote.suggestedName());
    try std.testing.expectEqualStrings("https://mcp.example.com/mcp", remote.url);
    const local = try Target.parse(a, "npx -y helper --dir \"two words\"");
    try std.testing.expectEqualStrings("npx", local.local.command);
    try std.testing.expectEqualStrings("helper", local.suggestedName());
    try std.testing.expectEqualStrings("two words", local.local.args[3]);
    try std.testing.expectError(error.InvalidUrl, Target.parse(a, "example.com/mcp"));
    try std.testing.expectError(error.InvalidUrl, Target.parse(a, "ftp://example.com"));
    try std.testing.expectError(error.EndpointRequired, Target.parse(a, "  "));
}
