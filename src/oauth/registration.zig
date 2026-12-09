//! How Rui gets a client id from an MCP server's authorization server, in the
//! MCP 2026-07-28 priority order: a client id the person configured, Rui's
//! Client ID Metadata Document, then Dynamic Client Registration (RFC 7591).
//! Pure: it writes request bodies and reads answers; the Host sends them.
const std = @import("std");
const authorize = @import("authorize.zig");
const grant = @import("grant.zig");

pub const document_client_id = "https://ruicode.com/oauth/client.json";
pub const document_hosted = false;
pub const redirect_ports = [_]u16{ 33418, 33419, 33420 };
const client_name = "Rui";

pub const Method = enum { configured, metadata_document, dynamic };

pub const Offered = struct {
    client_id_metadata: bool,
    registration_endpoint: bool,
};

pub fn choose(configured: bool, offered: Offered) ?Method {
    if (configured) return .configured;
    if (offered.client_id_metadata and document_hosted) return .metadata_document;
    if (offered.registration_endpoint) return .dynamic;
    return null;
}

fn writeMetadata(writer: *std.Io.Writer, client_id: ?[]const u8) std.Io.Writer.Error!void {
    try writer.writeAll("{\n");
    if (client_id) |id| try writer.print("  \"client_id\": \"{s}\",\n", .{id});
    try writer.writeAll("  \"client_name\": \"" ++ client_name ++ "\",\n");
    try writer.writeAll("  \"client_uri\": \"https://ruicode.com\",\n");
    try writer.writeAll("  \"redirect_uris\": [");
    for (redirect_ports, 0..) |port, index| {
        var address: [authorize.max_redirect_bytes]u8 = undefined;
        try writer.print("{s}\n    \"{s}\"", .{ if (index == 0) "" else ",", authorize.redirectUri(port, &address) });
    }
    try writer.writeAll("\n  ],\n");
    try writer.writeAll("  \"grant_types\": [\"authorization_code\", \"refresh_token\"],\n");
    try writer.writeAll("  \"response_types\": [\"code\"],\n");
    try writer.writeAll("  \"token_endpoint_auth_method\": \"none\",\n");
    // OpenID servers otherwise assume "web" and refuse loopback redirects.
    try writer.writeAll("  \"application_type\": \"native\"\n");
    try writer.writeAll("}\n");
}

/// The body of a dynamic registration request (RFC 7591 §3.1).
pub fn writeRequest(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    return writeMetadata(writer, null);
}

pub const Registered = struct {
    client_id: []const u8,
    /// Present for a confidential client; Rui asks for a public one, but a server may issue one anyway.
    client_secret: ?[]const u8,
};

pub const AnswerError = error{ Refused, InvalidAnswer, OutOfMemory };

/// Reads a registration answer: 201 with a client id (RFC 7591 §3.2.1). Values borrow `arena`.
pub fn readAnswer(arena: std.mem.Allocator, status: u16, json: []const u8) AnswerError!Registered {
    if (status != 201 and status != 200) return error.Refused;
    const Wire = struct { client_id: []const u8, client_secret: ?[]const u8 = null };
    const wire = std.json.parseFromSliceLeaky(Wire, arena, json, .{ .ignore_unknown_fields = true }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidAnswer,
    };
    if (wire.client_id.len == 0) return error.InvalidAnswer;
    return .{ .client_id = wire.client_id, .client_secret = wire.client_secret };
}

pub const Source = union(enum) { configured: grant.Client, metadata_document, registered: Registered };

pub const ClientError = error{ ClientAuthUnsupported, RegistrationRefused };

pub fn client(source: Source, secret_method: ?grant.AuthMethod) ClientError!grant.Client {
    return switch (source) {
        .configured => |configured| if (configured.secret) |secret|
            .{ .id = configured.id, .secret = secret, .method = secret_method orelse return error.ClientAuthUnsupported }
        else
            .{ .id = configured.id },
        .metadata_document => .{ .id = document_client_id },
        .registered => |registered| if (registered.client_secret) |secret|
            .{ .id = registered.client_id, .secret = secret, .method = secret_method orelse return error.RegistrationRefused }
        else
            .{ .id = registered.client_id },
    };
}

test "a client secret is kept only with a method the server takes, and its source names the refusal" {
    const Row = struct { source: Source, method: ?grant.AuthMethod, want: ClientError!grant.Client };
    for ([_]Row{
        .{ .source = .{ .configured = .{ .id = "own" } }, .method = null, .want = .{ .id = "own" } },
        .{ .source = .{ .configured = .{ .id = "own" } }, .method = .client_secret_post, .want = .{ .id = "own" } },
        .{ .source = .{ .configured = .{ .id = "own", .method = .client_secret_basic } }, .method = null, .want = .{ .id = "own" } },
        .{ .source = .{ .configured = .{ .id = "own", .secret = "s" } }, .method = .client_secret_basic, .want = .{ .id = "own", .secret = "s", .method = .client_secret_basic } },
        .{ .source = .{ .configured = .{ .id = "own", .secret = "s", .method = .client_secret_basic } }, .method = .client_secret_post, .want = .{ .id = "own", .secret = "s", .method = .client_secret_post } },
        .{ .source = .{ .configured = .{ .id = "own", .secret = "s" } }, .method = null, .want = error.ClientAuthUnsupported },
        .{ .source = .metadata_document, .method = null, .want = .{ .id = document_client_id } },
        .{ .source = .metadata_document, .method = .client_secret_basic, .want = .{ .id = document_client_id } },
        .{ .source = .{ .registered = .{ .client_id = "client-7", .client_secret = null } }, .method = null, .want = .{ .id = "client-7" } },
        .{ .source = .{ .registered = .{ .client_id = "client-7", .client_secret = "s" } }, .method = .client_secret_post, .want = .{ .id = "client-7", .secret = "s", .method = .client_secret_post } },
        .{ .source = .{ .registered = .{ .client_id = "client-7", .client_secret = "s" } }, .method = null, .want = error.RegistrationRefused },
    }) |row| {
        const got = client(row.source, row.method);
        if (row.want) |want| {
            try std.testing.expectEqualDeep(want, try got);
        } else |err| try std.testing.expectError(err, got);
    }
}

test "registration follows MCP's order: configured, metadata document once hosted, then dynamic" {
    const Case = struct { configured: bool, offered: Offered, want: ?Method };
    for ([_]Case{
        .{ .configured = true, .offered = .{ .client_id_metadata = true, .registration_endpoint = true }, .want = .configured },
        .{ .configured = false, .offered = .{ .client_id_metadata = true, .registration_endpoint = true }, .want = if (document_hosted) .metadata_document else .dynamic },
        .{ .configured = false, .offered = .{ .client_id_metadata = true, .registration_endpoint = false }, .want = if (document_hosted) .metadata_document else null },
        .{ .configured = false, .offered = .{ .client_id_metadata = false, .registration_endpoint = true }, .want = .dynamic },
        .{ .configured = false, .offered = .{ .client_id_metadata = false, .registration_endpoint = false }, .want = null },
    }) |case| try std.testing.expectEqual(case.want, choose(case.configured, case.offered));
}

test "client.json is the metadata document this code describes" {
    var buffer: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writeMetadata(&writer, document_client_id);
    try std.testing.expectEqualStrings(@embedFile("client.json"), writer.buffered());
}

test "a dynamic registration asks for a native public client with every redirect address" {
    var buffer: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writeRequest(&writer);
    const Request = struct {
        client_name: []const u8,
        redirect_uris: []const []const u8,
        grant_types: []const []const u8,
        token_endpoint_auth_method: []const u8,
        application_type: []const u8,
        client_id: ?[]const u8 = null,
    };
    const parsed = try std.json.parseFromSlice(Request, std.testing.allocator, writer.buffered(), .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqual(@as(?[]const u8, null), parsed.value.client_id);
    try std.testing.expectEqualStrings("none", parsed.value.token_endpoint_auth_method);
    try std.testing.expectEqualStrings("native", parsed.value.application_type);
    try std.testing.expectEqual(redirect_ports.len, parsed.value.redirect_uris.len);
    try std.testing.expectEqualStrings("http://127.0.0.1:33418/auth/callback", parsed.value.redirect_uris[0]);
    try std.testing.expectEqualStrings("refresh_token", parsed.value.grant_types[1]);
}

test "a registration answer gives a client id only from a success with one" {
    var memory: [1024]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&memory);
    const got = try readAnswer(fixed.allocator(), 201, "{\"client_id\":\"abc\",\"client_secret\":\"s\",\"redirect_uris\":[]}");
    try std.testing.expectEqualStrings("abc", got.client_id);
    try std.testing.expectEqualStrings("s", got.client_secret.?);
    try std.testing.expectEqual(@as(?[]const u8, null), (try readAnswer(fixed.allocator(), 201, "{\"client_id\":\"abc\"}")).client_secret);
    try std.testing.expectError(error.Refused, readAnswer(fixed.allocator(), 400, "{\"error\":\"invalid_redirect_uri\"}"));
    try std.testing.expectError(error.InvalidAnswer, readAnswer(fixed.allocator(), 201, "{\"client_id\":\"\"}"));
    try std.testing.expectError(error.InvalidAnswer, readAnswer(fixed.allocator(), 201, "{}"));
}
