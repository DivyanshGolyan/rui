//! Finds where to sign in to an OAuth-protected resource: its Protected Resource
//! Metadata (RFC 9728), then its authorization server's metadata (RFC 8414 or
//! OpenID Connect Discovery), in the order the MCP 2026-07-28 authorization spec sets.
//! Pure: callers fetch each address in turn and hand the bodies back.
const std = @import("std");
const url_value = @import("url");

pub const max_candidates = 3;

/// Addresses to fetch, best first; the first that answers 200 with valid metadata wins.
pub const Candidates = struct {
    bytes: [max_candidates][url_value.max_url_bytes]u8 = undefined,
    lens: [max_candidates]usize = @splat(0),
    len: usize = 0,

    pub fn get(self: *const Candidates, index: usize) []const u8 {
        return self.bytes[index][0..self.lens[index]];
    }

    fn add(self: *Candidates, comptime format: []const u8, args: anytype) error{InvalidUrl}!void {
        const text = std.fmt.bufPrint(&self.bytes[self.len], format, args) catch return error.InvalidUrl;
        self.lens[self.len] = text.len;
        self.len += 1;
    }
};

/// The resource's metadata addresses when its 401 named none: under the
/// resource's path, then at the root (RFC 9728 §3.1).
pub fn resourceMetadataUrls(resource: []const u8) error{InvalidUrl}!Candidates {
    const parsed = try parse(resource);
    var found: Candidates = .{};
    const path = pathOf(parsed);
    if (path.len != 0) try found.add("{s}://{s}/.well-known/oauth-protected-resource{s}", .{ @tagName(parsed.scheme), parsed.authority, path });
    try found.add("{s}://{s}/.well-known/oauth-protected-resource", .{ @tagName(parsed.scheme), parsed.authority });
    return found;
}

/// The issuer's metadata addresses: RFC 8414 path insertion, then OpenID
/// Connect's insertion and appending; an issuer at the root has two.
pub fn serverMetadataUrls(issuer: []const u8) error{InvalidUrl}!Candidates {
    const parsed = try parse(issuer);
    if (std.mem.indexOfScalar(u8, parsed.path, '?') != null) return error.InvalidUrl;
    const scheme = @tagName(parsed.scheme);
    const path = pathOf(parsed);
    var found: Candidates = .{};
    try found.add("{s}://{s}/.well-known/oauth-authorization-server{s}", .{ scheme, parsed.authority, path });
    try found.add("{s}://{s}/.well-known/openid-configuration{s}", .{ scheme, parsed.authority, path });
    if (path.len != 0) try found.add("{s}://{s}{s}/.well-known/openid-configuration", .{ scheme, parsed.authority, path });
    return found;
}

/// A path without its trailing slash; empty at the root.
fn pathOf(parsed: url_value.Url) []const u8 {
    return std.mem.trimEnd(u8, parsed.path, "/");
}

fn parse(text: []const u8) error{InvalidUrl}!url_value.Url {
    return url_value.parseUrl(text) catch return error.InvalidUrl;
}

pub const Resource = struct {
    /// The resource identifier to send as `resource` (RFC 8707).
    resource: []const u8,
    /// The first listed authorization server; Rui signs in with one.
    issuer: []const u8,
    scopes_supported: ?[]const []const u8,
};

pub const MetadataError = error{ InvalidMetadata, ResourceMismatch, Unreachable, OutOfMemory };

/// Reads Protected Resource Metadata for `configured`, the server URL in settings.
/// Its `resource` must name that server (RFC 9728 §3.3); scheme and host case
/// and a trailing slash are not differences. Every address in it must be one
/// Rui may fetch from that server (see `reachable`). Values borrow `arena`.
pub fn readResource(arena: std.mem.Allocator, configured: []const u8, json: []const u8) MetadataError!Resource {
    const Wire = struct {
        resource: []const u8,
        authorization_servers: []const []const u8,
        scopes_supported: ?[]const []const u8 = null,
    };
    const wire = std.json.parseFromSliceLeaky(Wire, arena, json, .{ .ignore_unknown_fields = true }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidMetadata,
    };
    if (!sameResource(wire.resource, configured)) return error.ResourceMismatch;
    if (wire.authorization_servers.len == 0) return error.InvalidMetadata;
    const issuer = wire.authorization_servers[0];
    try reachable(configured, issuer);
    return .{ .resource = wire.resource, .issuer = issuer, .scopes_supported = wire.scopes_supported };
}

fn sameResource(stated: []const u8, configured: []const u8) bool {
    var lowered: [url_value.max_url_bytes]u8 = undefined;
    const a = parse(lowerScheme(stated, &lowered) orelse return false) catch return false;
    const b = parse(configured) catch return false;
    return a.scheme == b.scheme and std.ascii.eqlIgnoreCase(a.authority, b.authority) and
        std.mem.eql(u8, pathOf(a), pathOf(b));
}

/// `text` with its scheme lowercased, since RFC 3986 §3.1 treats scheme case as noise.
fn lowerScheme(text: []const u8, buffer: *[url_value.max_url_bytes]u8) ?[]const u8 {
    if (text.len > buffer.len) return null;
    const end = std.mem.indexOf(u8, text, "://") orelse return null;
    _ = std.ascii.lowerString(buffer[0..end], text[0..end]);
    @memcpy(buffer[end..text.len], text[end..]);
    return buffer[0..text.len];
}

pub const Server = struct {
    issuer: []const u8,
    authorization_endpoint: []const u8,
    token_endpoint: []const u8,
    registration_endpoint: ?[]const u8,
    revocation_endpoint: ?[]const u8,
    /// Accepts an HTTPS URL as client_id (Client ID Metadata Documents).
    client_id_metadata: bool,
    /// Promises `iss` on every authorization response (RFC 9207 §2.3).
    iss_in_response: bool,
    /// How a client with a secret authenticates; absent means `client_secret_basic` (RFC 8414 §2).
    auth_methods: []const []const u8,
    /// Whether `offline_access` may be asked for, so a refresh token may come.
    offline_access: bool,
};

/// Reads authorization server metadata fetched for `issuer`. Its `issuer` must be
/// identical (RFC 8414 §3.3), it must offer S256 PKCE (MCP refuses a server
/// that lists none), and its endpoints must be reachable from `configured`.
pub fn readServer(arena: std.mem.Allocator, configured: []const u8, issuer: []const u8, json: []const u8) MetadataError!Server {
    const Wire = struct {
        issuer: []const u8,
        authorization_endpoint: []const u8,
        token_endpoint: []const u8,
        registration_endpoint: ?[]const u8 = null,
        revocation_endpoint: ?[]const u8 = null,
        code_challenge_methods_supported: []const []const u8 = &.{},
        client_id_metadata_document_supported: bool = false,
        authorization_response_iss_parameter_supported: bool = false,
        token_endpoint_auth_methods_supported: []const []const u8 = &.{"client_secret_basic"},
        scopes_supported: []const []const u8 = &.{},
    };
    const wire = std.json.parseFromSliceLeaky(Wire, arena, json, .{ .ignore_unknown_fields = true }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidMetadata,
    };
    if (!std.mem.eql(u8, wire.issuer, issuer)) return error.InvalidMetadata;
    if (!listed(wire.code_challenge_methods_supported, "S256")) return error.InvalidMetadata;
    try reachable(configured, wire.authorization_endpoint);
    try reachable(configured, wire.token_endpoint);
    if (wire.registration_endpoint) |at| try reachable(configured, at);
    if (wire.revocation_endpoint) |at| try reachable(configured, at);
    return .{
        .issuer = wire.issuer,
        .authorization_endpoint = wire.authorization_endpoint,
        .token_endpoint = wire.token_endpoint,
        .registration_endpoint = wire.registration_endpoint,
        .revocation_endpoint = wire.revocation_endpoint,
        .client_id_metadata = wire.client_id_metadata_document_supported,
        .iss_in_response = wire.authorization_response_iss_parameter_supported,
        .auth_methods = wire.token_endpoint_auth_methods_supported,
        .offline_access = listed(wire.scopes_supported, "offline_access"),
    };
}

fn listed(values: []const []const u8, wanted: []const u8) bool {
    for (values) |value| if (std.mem.eql(u8, value, wanted)) return true;
    return false;
}

/// Whether Rui may fetch `address`, named by metadata that `configured`'s server
/// served. A server could name any address, so: HTTPS to a name or a public
/// address; plain HTTP or a loopback address only when the server itself is on
/// this machine; never a private, link-local or unspecified address literal.
pub fn reachable(configured: []const u8, address: []const u8) error{Unreachable}!void {
    const server = parse(configured) catch return error.Unreachable;
    const target = parse(address) catch return error.Unreachable;
    const local_server = url_value.isLoopbackHost(server.host);
    if (target.scheme == .http and !local_server) return error.Unreachable;
    // "localhost." and "10.0.0.1." resolve as their undotted forms.
    const host = std.mem.trimEnd(u8, target.host, ".");
    if (url_value.isLoopbackHost(host)) {
        if (!local_server) return error.Unreachable;
        return;
    }
    if (!plainName(host) and !publicLiteral(host)) return error.Unreachable;
}

/// A DNS name: its last label starts with a letter, as no top-level domain starts
/// with a digit. Anything else the resolver would read as a number, including
/// forms like "127.1" or "0x7f000001", so it must be an address in canonical form.
fn plainName(host: []const u8) bool {
    const last = host[(std.mem.lastIndexOfScalar(u8, host, '.') orelse return false) + 1 ..];
    return last.len != 0 and std.ascii.isAlphabetic(last[0]) and std.mem.indexOfScalar(u8, host, ':') == null;
}

/// A canonical IPv4 or IPv6 literal outside every private, local or special range.
fn publicLiteral(host: []const u8) bool {
    if (std.Io.net.Ip4Address.parse(host, 0)) |_| {} else |_| if (std.Io.net.Ip6Address.parse(host, 0)) |_| {} else |_| return false;
    return !privateLiteral(host);
}

fn privateLiteral(host: []const u8) bool {
    if (std.Io.net.Ip4Address.parse(host, 0)) |ip| {
        const b = ip.bytes;
        return b[0] == 0 or b[0] == 10 or b[0] == 127 or (b[0] == 169 and b[1] == 254) or
            (b[0] == 172 and b[1] & 0xf0 == 16) or (b[0] == 192 and b[1] == 168) or
            (b[0] == 100 and b[1] & 0xc0 == 64) or b[0] >= 224;
    } else |_| {}
    if (std.Io.net.Ip6Address.parse(host, 0)) |ip| {
        const b = ip.bytes;
        const unspecified_or_loopback = std.mem.allEqual(u8, b[0..15], 0) and b[15] <= 1;
        const mapped = std.mem.allEqual(u8, b[0..10], 0) and b[10] == 0xff and b[11] == 0xff;
        return unspecified_or_loopback or mapped or b[0] & 0xfe == 0xfc or (b[0] == 0xfe and b[1] & 0xc0 == 0x80) or b[0] == 0xff;
    } else |_| {}
    return false;
}

/// The scope to ask for at first sign-in: the challenge's, else every scope the
/// resource lists, else none (MCP Scope Selection Strategy). Written into `writer`.
pub fn firstScope(writer: *std.Io.Writer, challenged: ?[]const u8, supported: ?[]const []const u8) std.Io.Writer.Error!void {
    if (challenged) |scope| return writer.writeAll(scope);
    for (supported orelse return, 0..) |scope, index| {
        if (index != 0) try writer.writeByte(' ');
        try writer.writeAll(scope);
    }
}

test "the resource's metadata is looked for under its path, then at its root" {
    const Case = struct { resource: []const u8, want: []const []const u8 };
    for ([_]Case{
        .{ .resource = "https://mcp.example.test/public/mcp", .want = &.{ "https://mcp.example.test/.well-known/oauth-protected-resource/public/mcp", "https://mcp.example.test/.well-known/oauth-protected-resource" } },
        .{ .resource = "https://mcp.example.test:8443/mcp/", .want = &.{ "https://mcp.example.test:8443/.well-known/oauth-protected-resource/mcp", "https://mcp.example.test:8443/.well-known/oauth-protected-resource" } },
        .{ .resource = "https://mcp.example.test", .want = &.{"https://mcp.example.test/.well-known/oauth-protected-resource"} },
        .{ .resource = "http://127.0.0.1:3000/", .want = &.{"http://127.0.0.1:3000/.well-known/oauth-protected-resource"} },
    }) |case| {
        const got = try resourceMetadataUrls(case.resource);
        try std.testing.expectEqual(case.want.len, got.len);
        for (case.want, 0..) |want, index| try std.testing.expectEqualStrings(want, got.get(index));
    }
    try std.testing.expectError(error.InvalidUrl, resourceMetadataUrls("mcp.example.test"));
}

test "an issuer's metadata is looked for in MCP's order, two places at the root and three under a path" {
    const tenant = try serverMetadataUrls("https://auth.example.test/tenant1");
    try std.testing.expectEqual(@as(usize, 3), tenant.len);
    try std.testing.expectEqualStrings("https://auth.example.test/.well-known/oauth-authorization-server/tenant1", tenant.get(0));
    try std.testing.expectEqualStrings("https://auth.example.test/.well-known/openid-configuration/tenant1", tenant.get(1));
    try std.testing.expectEqualStrings("https://auth.example.test/tenant1/.well-known/openid-configuration", tenant.get(2));
    const root = try serverMetadataUrls("https://auth.example.test");
    try std.testing.expectEqual(@as(usize, 2), root.len);
    try std.testing.expectEqualStrings("https://auth.example.test/.well-known/oauth-authorization-server", root.get(0));
    try std.testing.expectEqualStrings("https://auth.example.test/.well-known/openid-configuration", root.get(1));
    try std.testing.expectError(error.InvalidUrl, serverMetadataUrls("https://auth.example.test/?tenant=1"));
}

test "resource metadata must name the configured server and an authorization server Rui may reach" {
    var memory: [4096]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&memory);
    const configured = "https://mcp.example.test/mcp";
    const got = try readResource(fixed.allocator(), configured,
        \\{"resource":"HTTPS://MCP.example.test/mcp/","authorization_servers":["https://auth.example.test","https://other.example.test"],"scopes_supported":["files:read"],"extra":1}
    );
    try std.testing.expectEqualStrings("https://auth.example.test", got.issuer);
    try std.testing.expectEqualStrings("files:read", got.scopes_supported.?[0]);
    const Case = struct { json: []const u8, err: MetadataError };
    for ([_]Case{
        .{ .json = "{\"resource\":\"https://mcp.example.test/other\",\"authorization_servers\":[\"https://auth.example.test\"]}", .err = error.ResourceMismatch },
        .{ .json = "{\"resource\":\"https://evil.example.test/mcp\",\"authorization_servers\":[\"https://auth.example.test\"]}", .err = error.ResourceMismatch },
        .{ .json = "{\"resource\":\"https://mcp.example.test/mcp\",\"authorization_servers\":[]}", .err = error.InvalidMetadata },
        .{ .json = "{\"resource\":\"https://mcp.example.test/mcp\"}", .err = error.InvalidMetadata },
        .{ .json = "not json", .err = error.InvalidMetadata },
        .{ .json = "{\"resource\":\"https://mcp.example.test/mcp\",\"authorization_servers\":[\"http://auth.example.test\"]}", .err = error.Unreachable },
        .{ .json = "{\"resource\":\"https://mcp.example.test/mcp\",\"authorization_servers\":[\"https://10.0.0.5\"]}", .err = error.Unreachable },
    }) |case| {
        fixed.reset();
        try std.testing.expectError(case.err, readResource(fixed.allocator(), configured, case.json));
    }
}

test "server metadata must be for the issuer asked, offer S256, and name reachable endpoints" {
    var memory: [8192]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&memory);
    const configured = "https://mcp.example.test/mcp";
    const issuer = "https://auth.example.test";
    const full =
        \\{"issuer":"https://auth.example.test","authorization_endpoint":"https://auth.example.test/authorize","token_endpoint":"https://auth.example.test/token",
        \\"registration_endpoint":"https://auth.example.test/register","code_challenge_methods_supported":["plain","S256"],
        \\"client_id_metadata_document_supported":true,"authorization_response_iss_parameter_supported":true,
        \\"token_endpoint_auth_methods_supported":["none"],"scopes_supported":["openid","offline_access"]}
    ;
    const got = try readServer(fixed.allocator(), configured, issuer, full);
    try std.testing.expect(got.client_id_metadata and got.iss_in_response and got.offline_access);
    try std.testing.expectEqualStrings("https://auth.example.test/register", got.registration_endpoint.?);
    try std.testing.expectEqualStrings("none", got.auth_methods[0]);
    fixed.reset();
    const bare = try readServer(fixed.allocator(), configured, issuer,
        \\{"issuer":"https://auth.example.test","authorization_endpoint":"https://auth.example.test/a","token_endpoint":"https://auth.example.test/t","code_challenge_methods_supported":["S256"]}
    );
    try std.testing.expect(!bare.client_id_metadata and !bare.iss_in_response and !bare.offline_access and bare.registration_endpoint == null);
    try std.testing.expectEqualStrings("client_secret_basic", bare.auth_methods[0]);
    const Case = struct { json: []const u8, err: MetadataError };
    for ([_]Case{
        .{ .json = "{\"issuer\":\"https://honest.example.test\",\"authorization_endpoint\":\"https://auth.example.test/a\",\"token_endpoint\":\"https://auth.example.test/t\",\"code_challenge_methods_supported\":[\"S256\"]}", .err = error.InvalidMetadata },
        .{ .json = "{\"issuer\":\"https://auth.example.test/\",\"authorization_endpoint\":\"https://auth.example.test/a\",\"token_endpoint\":\"https://auth.example.test/t\",\"code_challenge_methods_supported\":[\"S256\"]}", .err = error.InvalidMetadata },
        .{ .json = "{\"issuer\":\"https://auth.example.test\",\"authorization_endpoint\":\"https://auth.example.test/a\",\"token_endpoint\":\"https://auth.example.test/t\"}", .err = error.InvalidMetadata },
        .{ .json = "{\"issuer\":\"https://auth.example.test\",\"authorization_endpoint\":\"https://auth.example.test/a\",\"token_endpoint\":\"https://auth.example.test/t\",\"code_challenge_methods_supported\":[\"plain\"]}", .err = error.InvalidMetadata },
        .{ .json = "{\"issuer\":\"https://auth.example.test\",\"authorization_endpoint\":\"https://auth.example.test/a\",\"token_endpoint\":\"http://169.254.169.254/t\",\"code_challenge_methods_supported\":[\"S256\"]}", .err = error.Unreachable },
        .{ .json = "{\"issuer\":\"https://auth.example.test\",\"authorization_endpoint\":\"https://auth.example.test/a\",\"token_endpoint\":\"https://[::1]/t\",\"code_challenge_methods_supported\":[\"S256\"]}", .err = error.Unreachable },
    }) |case| {
        fixed.reset();
        try std.testing.expectError(case.err, readServer(fixed.allocator(), configured, issuer, case.json));
    }
}

test "metadata may name only addresses a server's location makes safe to fetch" {
    const hosted = "https://mcp.example.test/mcp";
    const local = "http://127.0.0.1:3000/mcp";
    const Case = struct { server: []const u8, address: []const u8, ok: bool };
    for ([_]Case{
        .{ .server = hosted, .address = "https://auth.example.test/token", .ok = true },
        .{ .server = hosted, .address = "https://203.0.113.7/token", .ok = true },
        .{ .server = hosted, .address = "http://auth.example.test/token", .ok = false },
        .{ .server = hosted, .address = "https://127.0.0.1/token", .ok = false },
        .{ .server = hosted, .address = "https://localhost/token", .ok = false },
        .{ .server = hosted, .address = "https://192.168.1.1/token", .ok = false },
        .{ .server = hosted, .address = "https://172.20.0.1/token", .ok = false },
        .{ .server = hosted, .address = "https://100.64.0.1/token", .ok = false },
        .{ .server = hosted, .address = "https://0.0.0.0/token", .ok = false },
        .{ .server = hosted, .address = "https://[fd00::1]/token", .ok = false },
        .{ .server = hosted, .address = "https://[fe80::1]/token", .ok = false },
        .{ .server = hosted, .address = "https://[::ffff:10.0.0.1]/token", .ok = false },
        .{ .server = hosted, .address = "ftp://auth.example.test/token", .ok = false },
        .{ .server = hosted, .address = "https://2130706433/token", .ok = false },
        .{ .server = hosted, .address = "https://0x7f000001/token", .ok = false },
        .{ .server = hosted, .address = "https://127.1/token", .ok = false },
        .{ .server = hosted, .address = "https://10.1/token", .ok = false },
        .{ .server = hosted, .address = "https://169.254.43518/token", .ok = false },
        .{ .server = hosted, .address = "https://localhost./token", .ok = false },
        .{ .server = hosted, .address = "https://10.0.0.1./token", .ok = false },
        .{ .server = hosted, .address = "https://auth.example.test./token", .ok = true },
        .{ .server = hosted, .address = "https://auth/token", .ok = false },
        .{ .server = local, .address = "http://127.0.0.1:3001/token", .ok = true },
        .{ .server = local, .address = "https://auth.example.test/token", .ok = true },
        .{ .server = local, .address = "http://10.0.0.1/token", .ok = false },
    }) |case| {
        if (case.ok) try reachable(case.server, case.address) else try std.testing.expectError(error.Unreachable, reachable(case.server, case.address));
    }
}

test "first sign-in asks for the challenge's scope, else all the resource lists, else none" {
    var buffer: [64]u8 = undefined;
    const Case = struct { challenged: ?[]const u8, supported: ?[]const []const u8, want: []const u8 };
    for ([_]Case{
        .{ .challenged = "files:write", .supported = &.{ "files:read", "repo" }, .want = "files:write" },
        .{ .challenged = null, .supported = &.{ "files:read", "repo" }, .want = "files:read repo" },
        .{ .challenged = null, .supported = null, .want = "" },
    }) |case| {
        var writer: std.Io.Writer = .fixed(&buffer);
        try firstScope(&writer, case.challenged, case.supported);
        try std.testing.expectEqualStrings(case.want, writer.buffered());
    }
}
