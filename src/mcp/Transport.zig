const std = @import("std");
const http = @import("http");
const Refusal = @import("auth_machine.zig").Refusal;

const Transport = @This();

client: http.Client,

pub const Options = struct {
    connect_timeout_ns: u64 = 30 * std.time.ns_per_s,
    stream_capacity: u32 = 2 * http.max_endpoints,
    trust: http.Trust = .system,
    proxy: ?http.Proxy = null,
};

pub const Authorization = struct {
    sign_in: *anyopaque,
    generation: u64,
    refused: *const fn (*anyopaque, u64, Refusal) void,

    pub fn report(self: Authorization, refusal: Refusal) void {
        self.refused(self.sign_in, self.generation, refusal);
    }
};

pub const Server = struct {
    auth: ?Authorization = null,
    transport: *Transport,
    endpoint: http.Endpoint,
    bearer_token: []const u8,
    label: []const u8 = "",
};

pub fn init(self: *Transport, allocator: std.mem.Allocator, io: std.Io, options: Options) http.InitError!void {
    try self.client.init(allocator, io, .{
        .stream_capacity = options.stream_capacity,
        .inactivity_ns = std.math.maxInt(u64),
        .connect_timeout_ns = options.connect_timeout_ns,
        .trust = options.trust,
        .proxy = options.proxy,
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

pub fn wait(self: *Transport, timeout_ms: u32) void {
    self.client.wait(timeout_ms) catch {};
}

pub fn testingServer(self: *Transport, port: u16, bearer_token: []const u8) !Server {
    if (!@import("builtin").is_test) @compileError("test-only server");
    var url: [64]u8 = undefined;
    return .{ .transport = self, .endpoint = try self.addServer(try std.fmt.bufPrint(&url, "http://127.0.0.1:{d}/mcp", .{port})), .bearer_token = bearer_token };
}
