const std = @import("std");
const http = @import("http.zig");
const policy = @import("policy.zig");
const proxy = @import("proxy.zig");
const Resolver = @import("Resolver.zig");
const Waker = @import("os").Waker;
const Origin = @This();

pub const Target = struct { host: []const u8, port: u16, pinned: Resolver.Pinned };

pub const Route = struct {
    settings_copy: []u8,
    host: []const u8,
    port: u16,
    pinned: Resolver.Pinned,
    no_proxy: []const u8,
    credentials: ?[]u8,

    pub fn init(allocator: std.mem.Allocator, settings: http.Proxy) http.InitError!Route {
        const text = try allocator.alloc(u8, settings.url.len + settings.no_proxy.len);
        errdefer {
            std.crypto.secureZero(u8, text);
            allocator.free(text);
        }
        @memcpy(text[0..settings.url.len], settings.url);
        @memcpy(text[settings.url.len..], settings.no_proxy);
        const url = try proxy.splitUrl(text[0..settings.url.len]);
        const host, const port = http.parseHostPort(url.authority, 80) catch return error.HttpsProxyInvalid;
        return .{
            .settings_copy = text,
            .host = host,
            .port = port,
            .pinned = Resolver.Pinned.of(host, port),
            .no_proxy = text[settings.url.len..],
            .credentials = if (url.user_info) |user_info| try proxy.basicCredentials(allocator, user_info) else null,
        };
    }

    pub fn deinit(self: *Route, allocator: std.mem.Allocator) void {
        if (self.credentials) |credentials| {
            std.crypto.secureZero(u8, credentials);
            allocator.free(credentials);
        }
        std.crypto.secureZero(u8, self.settings_copy);
        allocator.free(self.settings_copy);
    }

    pub fn tunnels(self: *const Route, scheme: http.Scheme, server_name: []const u8) bool {
        return scheme == .https and !proxy.isLoopback(server_name) and !proxy.bypasses(self.no_proxy, server_name);
    }
};

pub const SharedLookup = struct {
    job: ?*Resolver.Job = null,
    users: u32 = 0,

    pub fn acquire(self: *SharedLookup, waker: *Waker, target: Target) bool {
        if (self.job) |job| if (self.users == 0 and job.result() != null) {
            job.release();
            self.job = null;
        };
        if (self.job == null) self.job = Resolver.start(waker, target.host, target.port) orelse return false;
        self.users += 1;
        return true;
    }

    pub fn release(self: *SharedLookup) void {
        self.users -= 1;
        const job = self.job.?;
        if (self.users == 0 and job.result() != null) {
            job.release();
            self.job = null;
        }
    }

    pub fn result(self: *const SharedLookup) ?*const Resolver {
        return self.job.?.result();
    }

    pub fn deinit(self: *SharedLookup) void {
        if (self.job) |job| job.release();
    }
};

scheme: http.Scheme,
host: []const u8,
server_name: []const u8,
authority: []const u8,
port: u16,
literal: ?Resolver.Address,
learned: policy.Learned = .nothing,
via: ?*const Route,
target: Target,
lookup: SharedLookup = .{},

pub fn init(url: http.Url, via: ?*const Route) Origin {
    const literal = Resolver.Address.literal(url.host, url.port);
    var tunnel: ?*const Route = null;
    if (via) |route| {
        if (route.tunnels(url.scheme, url.server_name)) tunnel = route;
    }
    return .{
        .scheme = url.scheme,
        .host = url.host,
        .server_name = url.server_name,
        .authority = url.authority,
        .port = url.port,
        .literal = literal,
        .via = tunnel,
        .target = if (tunnel) |route|
            .{ .host = route.host, .port = route.port, .pinned = route.pinned }
        else
            .{ .host = url.host, .port = url.port, .pinned = Resolver.Pinned.of(url.host, url.port) },
    };
}

pub fn learn(self: *Origin, fact: policy.Learned) void {
    self.learned = fact;
}

pub fn maxStreams(self: *const Origin) ?u32 {
    return switch (self.learned) {
        .nothing => null,
        .h2 => |streams| streams,
        .http1 => 1,
    };
}

pub fn cleartextProtocol(self: *const Origin) policy.Protocol {
    return if (self.learned == .http1) .http1 else .h2;
}

pub fn address(self: *const Origin, index: u8) ?Resolver.Address {
    if (self.target.pinned.len != 0) return self.target.pinned.get(index);
    const addresses = self.lookup.result().?.found();
    return if (index < addresses.len) addresses[index] else null;
}

fn awaitFinished(waker: *Waker, job: *Resolver.Job) !void {
    var poll = [_]std.c.pollfd{.{ .fd = waker.read_fd, .events = std.c.POLL.IN, .revents = 0 }};
    var rounds: u32 = 0;
    while (job.result() == null) : (rounds += 1) {
        if (rounds == 10_000) return error.TimedOut;
        _ = std.c.poll(&poll, 1, 5);
    }
}

fn sameAddress(a: Resolver.Address, b: Resolver.Address) bool {
    return a.family == b.family and a.length == b.length and
        std.mem.eql(u8, std.mem.asBytes(&a.storage)[0..a.length], std.mem.asBytes(&b.storage)[0..b.length]);
}

test "localhost connects to the loopback pair, never through a lookup" {
    const origin = Origin.init(try http.parseUrl("http://localhost:9/v1"), null);
    try std.testing.expect(origin.lookup.job == null);
    try std.testing.expect(sameAddress(origin.address(0).?, Resolver.Address.literal("127.0.0.1", 9).?));
    try std.testing.expect(sameAddress(origin.address(1).?, Resolver.Address.literal("::1", 9).?));
    try std.testing.expect(origin.address(2) == null);
    try std.testing.expect(origin.lookup.job == null);
    try std.testing.expect(origin.literal == null);
}
