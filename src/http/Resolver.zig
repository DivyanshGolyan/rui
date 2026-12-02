const std = @import("std");
const http = @import("http.zig");
const Waker = @import("os").Waker;
const job = @import("job.zig");
const Resolver = @This();

pub const Job = job.Job(Resolver);

pub const max_addresses = 8;

port: u16,
host: [http.max_host_bytes + 1]u8,
count: u8,
addresses: [max_addresses]Address,

pub const Address = struct {
    storage: std.c.sockaddr.in6,
    length: std.c.socklen_t,
    family: c_uint,

    pub fn literal(host: []const u8, port: u16) ?Address {
        if (std.Io.net.Ip4Address.parse(host, port)) |ip4| {
            var address: Address = .{ .storage = std.mem.zeroes(std.c.sockaddr.in6), .length = @sizeOf(std.c.sockaddr.in), .family = std.c.AF.INET };
            const v4: *std.c.sockaddr.in = @ptrCast(&address.storage);
            v4.family = std.c.AF.INET;
            v4.port = std.mem.nativeToBig(u16, port);
            v4.addr = @bitCast(ip4.bytes);
            if (@hasField(std.c.sockaddr.in, "len")) v4.len = @sizeOf(std.c.sockaddr.in);
            return address;
        } else |_| {}
        if (std.mem.indexOfScalar(u8, host, ':') == null) return null;
        const ip6 = std.Io.net.Ip6Address.parse(host, port) catch return null;
        var address: Address = .{ .storage = std.mem.zeroes(std.c.sockaddr.in6), .length = @sizeOf(std.c.sockaddr.in6), .family = std.c.AF.INET6 };
        address.storage.family = std.c.AF.INET6;
        address.storage.port = std.mem.nativeToBig(u16, port);
        address.storage.addr = ip6.bytes;
        if (@hasField(std.c.sockaddr.in6, "len")) address.storage.len = @sizeOf(std.c.sockaddr.in6);
        return address;
    }

    fn fromSockaddr(addr: *const std.c.sockaddr, length: std.c.socklen_t) ?Address {
        const family: c_uint = addr.family;
        if (family != std.c.AF.INET and family != std.c.AF.INET6) return null;
        if (length > @sizeOf(std.c.sockaddr.in6)) return null;
        var address: Address = .{ .storage = std.mem.zeroes(std.c.sockaddr.in6), .length = length, .family = family };
        @memcpy(std.mem.asBytes(&address.storage)[0..length], @as([*]const u8, @ptrCast(addr))[0..length]);
        return address;
    }
};

/// The addresses a host connects to without a lookup: an IP literal, or `localhost` as 127.0.0.1
/// then ::1. `len == 0` means the host needs a lookup.
pub const Pinned = struct {
    addresses: [2]Address = undefined,
    len: u8 = 0,

    pub fn of(host: []const u8, port: u16) Pinned {
        if (Address.literal(host, port)) |address| return .{ .addresses = .{ address, undefined }, .len = 1 };
        if (!http.isLoopbackHost(host)) return .{};
        return .{
            .addresses = .{ Address.literal("127.0.0.1", port).?, Address.literal("::1", port).? },
            .len = 2,
        };
    }

    pub fn get(self: *const Pinned, index: u8) ?Address {
        return if (index < self.len) self.addresses[index] else null;
    }
};

pub fn start(waker: *Waker, host: []const u8, port: u16) ?*Job {
    std.debug.assert(host.len <= http.max_host_bytes);
    var lookup: Resolver = .{ .port = port, .host = undefined, .count = 0, .addresses = undefined };
    @memcpy(lookup.host[0..host.len], host);
    lookup.host[host.len] = 0;
    return Job.start(waker, lookup);
}

pub fn answered(waker: *Waker, addresses: []const Address) ?*Job {
    std.debug.assert(addresses.len <= max_addresses);
    var lookup: Resolver = .{ .port = 0, .host = @splat(0), .count = @intCast(addresses.len), .addresses = undefined };
    @memcpy(lookup.addresses[0..addresses.len], addresses);
    return Job.finished(waker, lookup);
}

pub fn found(self: *const Resolver) []const Address {
    return self.addresses[0..self.count];
}

pub fn run(self: *Resolver) void {
    var port_text: [6]u8 = undefined;
    const service = std.fmt.bufPrintSentinel(&port_text, "{d}", .{self.port}, 0) catch unreachable;
    var hints = std.mem.zeroes(std.c.addrinfo);
    hints.family = std.c.AF.UNSPEC;
    hints.socktype = std.c.SOCK.STREAM;
    hints.flags = .{ .NUMERICSERV = true, .ADDRCONFIG = true };
    var list: ?*std.c.addrinfo = null;
    const status = std.c.getaddrinfo(@ptrCast(&self.host), service, &hints, &list);
    defer if (list) |head| std.c.freeaddrinfo(head);
    if (status != @as(std.c.EAI, @fromBackingInt(@intCast(0)))) return;
    // getaddrinfo's order (RFC 6724) within each family; the family of its
    // first answer leads.
    var families: [2]Family = .{ .{}, .{} };
    var next = list;
    while (next) |entry| : (next = entry.next) {
        const addr = entry.addr orelse continue;
        const address = Address.fromSockaddr(addr, entry.addrlen) orelse continue;
        const family = &families[@intFromBool(families[0].count > 0 and families[0].addresses[0].family != address.family)];
        if (family.count == max_addresses) continue;
        family.addresses[family.count] = address;
        family.count += 1;
    }
    self.count = @intCast(interleave(families[0].found(), families[1].found(), &self.addresses));
}

const Family = struct {
    addresses: [max_addresses]Address = undefined,
    count: u8 = 0,

    fn found(self: *const Family) []const Address {
        return self.addresses[0..self.count];
    }
};

fn interleave(first: []const Address, second: []const Address, out: []Address) usize {
    var count: usize = 0;
    var index: usize = 0;
    while (count < out.len and index < @max(first.len, second.len)) : (index += 1) {
        for ([_][]const Address{ first, second }) |family| {
            if (index >= family.len or count == out.len) continue;
            out[count] = family[index];
            count += 1;
        }
    }
    return count;
}

test "a lookup of an IP literal returns it, and a released lookup frees itself" {
    var waker = try Waker.init();
    defer waker.deinit();
    const lookup = start(&waker, "127.0.0.1", 443) orelse return error.SkipZigTest;
    var poll = [_]std.c.pollfd{.{ .fd = waker.read_fd, .events = std.c.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(@as(c_int, 1), std.c.poll(&poll, 1, 5000));
    const addresses = lookup.result().?.found();
    try std.testing.expectEqual(@as(usize, 1), addresses.len);
    try std.testing.expectEqual(@as(c_uint, std.c.AF.INET), addresses[0].family);
    lookup.release();

    const abandoned = start(&waker, "localhost", 443) orelse return error.SkipZigTest;
    abandoned.release();
}

test "literal addresses" {
    const v4 = Address.literal("127.0.0.1", 8443).?;
    try std.testing.expectEqual(@as(c_uint, std.c.AF.INET), v4.family);
    const v6 = Address.literal("::1", 8443).?;
    try std.testing.expectEqual(@as(c_uint, std.c.AF.INET6), v6.family);
    try std.testing.expectEqual(@as(u8, 1), v6.storage.addr[15]);
    try std.testing.expect(Address.literal("localhost", 443) == null);
    try std.testing.expect(Address.literal("api.openai.com", 443) == null);

    const pinned_v4 = Pinned.of("127.0.0.1", 8443);
    try std.testing.expectEqual(@as(u8, 1), pinned_v4.len);
    try std.testing.expectEqual(@as(c_uint, std.c.AF.INET), pinned_v4.get(0).?.family);
    try std.testing.expect(pinned_v4.get(1) == null);
    const pinned_v6 = Pinned.of("::1", 8443);
    try std.testing.expectEqual(@as(u8, 1), pinned_v6.len);
    try std.testing.expectEqual(@as(c_uint, std.c.AF.INET6), pinned_v6.get(0).?.family);
    try std.testing.expect(pinned_v6.get(1) == null);
    for ([_][]const u8{ "localhost", "LOCALHOST" }) |host| {
        const pinned = Pinned.of(host, 8443);
        try std.testing.expectEqual(@as(u8, 2), pinned.len);
        try std.testing.expectEqual(@as(c_uint, std.c.AF.INET), pinned.get(0).?.family);
        try std.testing.expectEqual(@as(c_uint, std.c.AF.INET6), pinned.get(1).?.family);
        try std.testing.expectEqual(@as(u16, 8443), std.mem.bigToNative(u16, pinned.get(0).?.storage.port));
        try std.testing.expectEqual(@as(u16, 8443), std.mem.bigToNative(u16, pinned.get(1).?.storage.port));
        try std.testing.expect(pinned.get(2) == null);
    }
    try std.testing.expectEqual(@as(u8, 0), Pinned.of("api.openai.com", 443).len);
    try std.testing.expectEqual(@as(u8, 0), Pinned.of("api.localhost", 443).len);
}

test "families alternate, the first answer's family leading, and both fit" {
    var six: [max_addresses]Address = undefined;
    for (&six, 0..) |*address, index| address.* = Address.literal("::1", @intCast(index)).?;
    const four = [_]Address{ Address.literal("127.0.0.1", 100).?, Address.literal("127.0.0.1", 101).? };
    var out: [max_addresses]Address = undefined;
    const count = interleave(&six, &four, &out);
    try std.testing.expectEqual(@as(usize, max_addresses), count);
    const families = [_]c_uint{ std.c.AF.INET6, std.c.AF.INET, std.c.AF.INET6, std.c.AF.INET, std.c.AF.INET6, std.c.AF.INET6, std.c.AF.INET6, std.c.AF.INET6 };
    for (out, families) |address, family| try std.testing.expectEqual(family, address.family);
    try std.testing.expectEqual(@as(u16, 1), std.mem.bigToNative(u16, out[2].storage.port));
    try std.testing.expectEqual(@as(u16, 101), std.mem.bigToNative(u16, out[3].storage.port));

    try std.testing.expectEqual(@as(usize, 4), interleave(&four, six[0..2], &out));
    try std.testing.expectEqual(@as(c_uint, std.c.AF.INET), out[0].family);
    try std.testing.expectEqual(@as(c_uint, std.c.AF.INET6), out[1].family);
    try std.testing.expectEqual(@as(usize, 2), interleave(&four, &.{}, &out));
}
