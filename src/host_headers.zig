const std = @import("std");

pub const content_type = "content-type";

pub const request_fields = [_][]const u8{ content_type, "authorization", "chatgpt-account-id", "user-agent", "x-openai-fedramp", "x-codex-turn-state" };

pub const transport_fields = [_][]const u8{ "content-length", "accept-encoding", "connection", "keep-alive", "proxy-connection", "transfer-encoding", "upgrade", "te", "host" };

pub fn hostField(name: []const u8) bool {
    for (request_fields ++ transport_fields) |owned| {
        if (std.mem.eql(u8, name, owned)) return true;
    }
    return false;
}

/// The request headers the codecs add after the Host's own; a request carries one of each.
pub const codec_fields = [_][]const u8{ "accept", "session-id", "originator", "anthropic-version" };

/// Whether a connection's extra header may not name this field: anything a request already carries.
pub fn reservedForConnection(name: []const u8) bool {
    if (hostField(name)) return true;
    for (codec_fields) |owned| {
        if (std.mem.eql(u8, name, owned)) return true;
    }
    return false;
}

test "host-owned names are compared as whole names" {
    try std.testing.expect(hostField("authorization"));
    try std.testing.expect(hostField("host"));
    try std.testing.expect(!hostField("authorizations"));
    try std.testing.expect(!hostField("Authorization"));
}
