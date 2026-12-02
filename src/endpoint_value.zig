const std = @import("std");
const url = @import("url");

pub const max_endpoint_bytes = url.max_url_bytes;

pub const sign_in_issuer = "https://auth.openai.com";

pub fn validateEndpoint(endpoint: []const u8) !void {
    if (endpoint.len == 0 or endpoint.len > max_endpoint_bytes or
        std.mem.indexOfScalar(u8, endpoint, 0) != null or !std.unicode.utf8ValidateSlice(endpoint))
    {
        return error.InvalidProviderEndpoint;
    }
    const uri = std.Uri.parse(endpoint) catch return error.InvalidProviderEndpoint;
    if (uri.user != null or uri.password != null or uri.fragment != null) return error.InvalidProviderEndpoint;
    var host_buffer: [std.Io.net.HostName.max_len]u8 = undefined;
    const component = uri.host orelse return error.InvalidProviderEndpoint;
    const host = component.toRaw(&host_buffer) catch return error.InvalidProviderEndpoint;
    if (host.len == 0) return error.InvalidProviderEndpoint;
    if (std.mem.eql(u8, uri.scheme, "http")) {
        // std.Uri keeps the brackets of an IPv6 literal; the loopback test takes the bare address.
        const bare = if (std.mem.eql(u8, host, "[::1]")) "::1" else host;
        if (!url.isLoopbackHost(bare)) return error.InsecureProviderEndpoint;
    } else if (!std.mem.eql(u8, uri.scheme, "https")) return error.InvalidProviderEndpoint;
    _ = url.parseUrl(endpoint) catch |err| return switch (err) {
        error.CleartextNotLoopback => error.InsecureProviderEndpoint,
        error.InvalidUrl => error.InvalidProviderEndpoint,
    };
}

pub fn fixtureEndpoint(target: []const u8, ca_file: ?[]const u8) bool {
    return std.mem.startsWith(u8, target, "http://127.0.0.1:") or
        std.mem.startsWith(u8, target, "http://[::1]:") or
        (std.mem.startsWith(u8, target, "https://localhost:") and ca_file != null);
}

pub fn validateKeyEndpoint(target: []const u8, ca_file: ?[]const u8, fixture: bool) !void {
    if (fixture) {
        if (!fixtureEndpoint(target, ca_file)) return error.InvalidKeyFixtureEndpoint;
    } else if (!std.mem.startsWith(u8, target, "https://")) return error.InsecureKeyEndpoint;
}

pub fn validateEndpointUrl(target: []const u8) !void {
    try validateEndpoint(target);
    try validateKeyEndpoint(target, null, false);
}

/// Whether a base URL may name cleartext `http://` (only to a loopback host) or must be `https://`.
pub const Cleartext = enum { refused, loopback };

pub fn endpointUnder(allocator: std.mem.Allocator, base: []const u8, path: []const u8, cleartext: Cleartext) ![]const u8 {
    const uri = std.Uri.parse(base) catch return error.InvalidBaseUrl;
    if (uri.host == null or uri.host.?.isEmpty() or uri.query != null) return error.InvalidBaseUrl;
    const trimmed = std.mem.trimEnd(u8, base, "/");
    const under = try std.fmt.allocPrint(allocator, "{s}{s}", .{ trimmed, path });
    errdefer allocator.free(under);
    switch (cleartext) {
        .refused => validateEndpointUrl(under) catch return error.InvalidBaseUrl,
        .loopback => validateEndpoint(under) catch return error.InvalidBaseUrl,
    }
    return under;
}

test "endpoint validation permits TLS and loopback fixture HTTP only" {
    try validateEndpoint("https://example.com/responses");
    try validateEndpoint("http://127.0.0.1:9876/fail");
    try validateEndpoint("http://localhost:42069/v1/responses");
    try std.testing.expectError(error.InsecureProviderEndpoint, validateEndpoint("http://example.com/fail"));
    try std.testing.expectError(error.InsecureProviderEndpoint, validateEndpoint("http://localhost.evil.com/x"));
    try std.testing.expectError(
        error.InvalidProviderEndpoint,
        validateEndpoint("http://127.0.0.1:80@example.com/fail"),
    );
    try std.testing.expectError(
        error.InvalidProviderEndpoint,
        validateEndpoint("http://127.0.0.1:80@127.0.0.1:9876/fail"),
    );
    try std.testing.expectError(error.InvalidProviderEndpoint, validateEndpoint("https://user@example.com/fail"));
    try std.testing.expectError(error.InvalidProviderEndpoint, validateEndpoint("http://[::1]evil:80/fail"));
    try validateEndpoint("http://[::1]:9/v1");
    try std.testing.expectError(error.InvalidProviderEndpoint, validateEndpoint("https://example.com?q=1"));
}

test "a base URL names the https endpoint at a path under it, or nothing" {
    const allocator = std.testing.allocator;
    for ([_][2][]const u8{
        .{ "https://api.openai.com/v1", "https://api.openai.com/v1/responses" },
        .{ "https://proxy.example:8443/openai/v1/", "https://proxy.example:8443/openai/v1/responses" },
        .{ "https://host//", "https://host/responses" },
        .{ "https://[::1]/v1", "https://[::1]/v1/responses" },
    }) |case| {
        const under = try endpointUnder(allocator, case[0], "/responses", .refused);
        defer allocator.free(under);
        try std.testing.expectEqualStrings(case[1], under);
    }
    for ([_][]const u8{
        "http://api.openai.com/v1", "http://127.0.0.1:9/v1",   "https://",            "https:///v1",
        "https://:443/v1",          "https://user:pw@host/v1", "https://host/v1?x=1", "https://host/v1#f",
        "ftp://host",               "api.openai.com/v1",
    }) |bad| try std.testing.expectError(error.InvalidBaseUrl, endpointUnder(allocator, bad, "/responses", .refused));
    const long = "https://h/" ++ @as([max_endpoint_bytes]u8, @splat('a'));
    try std.testing.expectError(error.InvalidBaseUrl, endpointUnder(allocator, long, "/responses", .refused));
}

test "a loopback cleartext base URL names its endpoint only at a loopback host" {
    const allocator = std.testing.allocator;
    for ([_][2][]const u8{
        .{ "http://localhost:42069/v1", "http://localhost:42069/v1/responses" },
        .{ "http://127.0.0.1:9/v1", "http://127.0.0.1:9/v1/responses" },
        .{ "http://[::1]:9/v1", "http://[::1]:9/v1/responses" },
        .{ "https://localhost/v1", "https://localhost/v1/responses" },
    }) |case| {
        const under = try endpointUnder(allocator, case[0], "/responses", .loopback);
        defer allocator.free(under);
        try std.testing.expectEqualStrings(case[1], under);
    }
    for ([_][]const u8{
        "http://gateway.example/v1", "http://localhost.evil.com/v1", "https://user:pw@localhost/v1", "https://localhost/v1?x=1",
    }) |bad| try std.testing.expectError(error.InvalidBaseUrl, endpointUnder(allocator, bad, "/responses", .loopback));
}

test "key admission preserves fixture opt-in and exclusive local CA" {
    try validateKeyEndpoint("https://example.com/responses", null, false);
    try std.testing.expectError(error.InsecureKeyEndpoint, validateKeyEndpoint("http://127.0.0.1:9/responses", null, false));
    try validateKeyEndpoint("http://127.0.0.1:9/responses", null, true);
    try validateKeyEndpoint("http://[::1]:9/responses", null, true);
    try std.testing.expectError(error.InvalidKeyFixtureEndpoint, validateKeyEndpoint("https://example.com/responses", null, true));
    try std.testing.expectError(error.InvalidKeyFixtureEndpoint, validateKeyEndpoint("https://localhost:9/responses", null, true));
    try validateKeyEndpoint("https://localhost:9/responses", "/ca.pem", true);
}
