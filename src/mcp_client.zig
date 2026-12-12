const std = @import("std");
const client = @import("client.zig");
const protocol = @import("protocol.zig");

pub fn request(io: std.Io, allocator: std.mem.Allocator, store: []const u8, command: []const u8) ![]const u8 {
    const requests: client.Requests = .{ .io = io };
    const bytes = try requests.manageMcp(allocator, store, command);
    errdefer allocator.free(bytes);
    try validate(allocator, bytes);
    return bytes;
}

fn validate(allocator: std.mem.Allocator, bytes: []const u8) !void {
    const Header = struct { version: []const u8, type: []const u8 };
    const reply = std.json.parseFromSlice(Header, allocator, bytes, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidResponse,
    };
    defer reply.deinit();
    if (!std.mem.eql(u8, reply.value.version, protocol.wire_version) or !std.mem.eql(u8, reply.value.type, protocol.mcp_manage.reply_type)) return error.InvalidResponse;
}

test "MCP management distinguishes operation errors from invalid Host replies" {
    const version = "{\"version\":\"" ++ protocol.wire_version ++ "\",";
    try validate(std.testing.allocator, version ++ "\"type\":\"mcp_management\",\"servers\":[],\"error\":\"unknown server\"}");
    try std.testing.expectError(error.InvalidResponse, validate(std.testing.allocator, version ++ "\"type\":\"tools_status\"}"));
    try std.testing.expectError(error.InvalidResponse, validate(std.testing.allocator, "{\"type\":\"mcp_management\",\"version\":\"old\"}"));
}

test "MCP management reports an absent Host before sending an edit" {
    var tmp = try @import("socket_fixture.zig").Directory.init();
    defer tmp.cleanup();
    try std.testing.expectError(error.HostAbsent, request(std.testing.io, std.testing.allocator, tmp.root[0..tmp.root_len], "{\"operation\":\"disable\",\"name\":\"docs\"}"));
}
