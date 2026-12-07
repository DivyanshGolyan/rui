//! The Host's one HTTP client for MCP servers: TLS with the Host's trust, the
//! environment's proxy, HTTP/1.1 or HTTP/2. Each configured server is one endpoint;
//! each request is an `Exchange` whose stream this client drives.
const std = @import("std");
const http = @import("http");
const Exchange = @import("Exchange.zig");

const Transport = @This();

/// Calls, listings, task polls and listen streams that may be open at once.
pub const stream_capacity = 64;
const connect_timeout_ns = 30 * std.time.ns_per_s;

client: http.Client,

pub const Options = struct {
    trust: http.Trust = .system,
    proxy: ?http.Proxy = null,
};

/// A configured server, as the requests to it name it.
pub const Server = struct {
    transport: *Transport,
    endpoint: http.Endpoint,
    bearer_token: []const u8,
    label: []const u8 = "",
};

pub fn init(self: *Transport, allocator: std.mem.Allocator, io: std.Io, options: Options) http.InitError!void {
    try self.client.init(allocator, io, .{
        .stream_capacity = stream_capacity,
        // A call's own deadline bounds it; a listen stream may rightly stay quiet for hours.
        .inactivity_ns = std.math.maxInt(u64),
        .connect_timeout_ns = connect_timeout_ns,
        .trust = options.trust,
        .proxy = options.proxy,
        // Loopback MCP servers speak HTTP/1.1, and one HTTP/1.1 request per connection
        // keeps a call's "not sent" exact (see http.Options.http1_reuse).
        .cleartext = .http1,
        .http1_reuse = false,
    });
}

pub fn deinit(self: *Transport) void {
    self.client.deinit();
    self.* = undefined;
}

pub fn addServer(self: *Transport, url: []const u8) http.EndpointError!http.Endpoint {
    return self.client.addEndpoint(url);
}

/// Moves every open request as far as its bytes allow, without blocking.
pub fn drive(self: *Transport) void {
    self.client.drive(self) catch return;
    while (self.client.nextFinished()) |stream| Exchange.ofStream(stream).finished();
}

/// Blocks until a request may move or `timeout_ms` passes.
pub fn wait(self: *Transport, timeout_ms: u32) void {
    self.client.wait(timeout_ms) catch {};
}

pub fn observe(_: *Transport, stream: *http.Stream, event: http.Event) http.Verdict {
    return Exchange.ofStream(stream).observe(event);
}

/// A server on a loopback test port, for tests that drive this client.
pub fn testingServer(self: *Transport, port: u16, bearer_token: []const u8) !Server {
    if (!@import("builtin").is_test) @compileError("test-only server");
    var url: [64]u8 = undefined;
    return .{ .transport = self, .endpoint = try self.addServer(try std.fmt.bufPrint(&url, "http://127.0.0.1:{d}/mcp", .{port})), .bearer_token = bearer_token };
}
