const std = @import("std");
const core = @import("core_tools.zig");
const relist = @import("server_mcp_relist.zig").Relist;
const storage = @import("store.zig");

pub const Call = struct {
    words: core.FindTools = .{},
    refusal: ?[]const u8 = null,

    pub fn reloads(self: *const Call) bool {
        return self.refusal == null and self.words.reload;
    }
};

pub fn read(store: *storage.Store, arena: std.mem.Allocator, input: *const storage.CoreActionInput) !Call {
    if (input.arguments.reference.length > core.find_tools_max_argument_bytes) return .{ .refusal = core.find_tools_too_long };
    const bytes = try arena.alloc(u8, @intCast(input.arguments.reference.length));
    try store.readCoreArguments(input, bytes);
    return parse(arena, bytes);
}

pub fn parse(arena: std.mem.Allocator, bytes: []const u8) !Call {
    var call: Call = .{};
    switch (try core.checkFindTools(arena, bytes, &call.words)) {
        .accepted => {},
        .rejected => |reason| call.refusal = reason,
    }
    return call;
}

pub fn writeReload(out: *std.Io.Writer, asked: []const relist.Asked) !void {
    if (asked.len == 0) return out.writeAll("No MCP servers are configured, so nothing was reloaded.");
    try out.print("Asked {d} MCP server{s} to list {s} tools again: ", .{ asked.len, if (asked.len == 1) "" else "s", if (asked.len == 1) "its" else "their" });
    for (asked, 0..) |each, index| {
        if (index != 0) try out.writeAll(", ");
        try out.writeAll(each.server.slice());
    }
    try out.writeAll(". New tools can be searched for with find_tools after a server answers.");
}

pub fn settle(store: *storage.Store, input: *const storage.CoreActionInput, call: *const Call, report: ?[]const u8, arena: std.mem.Allocator, faults: storage.Faults) !void {
    var words = call.words;
    words.report = report;
    _ = try store.findTools(input.binding, arena, &words, call.refusal, faults);
}
