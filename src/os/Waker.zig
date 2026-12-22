const std = @import("std");
const builtin = @import("builtin");
const Waker = @This();

read_fd: std.posix.fd_t,
write_fd: std.posix.fd_t,

pub fn init() error{SystemResources}!Waker {
    if (builtin.os.tag == .linux) {
        const fd = std.c.eventfd(0, std.os.linux.EFD.CLOEXEC | std.os.linux.EFD.NONBLOCK);
        if (fd < 0) return error.SystemResources;
        return .{ .read_fd = fd, .write_fd = fd };
    }
    var fds: [2]std.posix.fd_t = undefined;
    if (std.c.pipe(&fds) != 0) return error.SystemResources;
    errdefer for (fds) |fd| {
        _ = std.c.close(fd);
    };
    for (fds) |fd| {
        if (std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC)) < 0) return error.SystemResources;
        const flags = std.c.fcntl(fd, std.c.F.GETFL);
        const nonblock: c_int = @bitCast(std.c.O{ .NONBLOCK = true });
        if (flags < 0 or std.c.fcntl(fd, std.c.F.SETFL, flags | nonblock) < 0) return error.SystemResources;
    }
    return .{ .read_fd = fds[0], .write_fd = fds[1] };
}

pub fn deinit(self: *Waker) void {
    _ = std.c.close(self.read_fd);
    if (self.write_fd != self.read_fd) _ = std.c.close(self.write_fd);
    self.* = undefined;
}

pub fn wake(self: *Waker) void {
    const one: u64 = 1;
    const bytes = std.mem.asBytes(&one);
    while (true) {
        const result = std.c.write(self.write_fd, bytes, if (self.write_fd == self.read_fd) bytes.len else 1);
        if (result >= 0 or std.posix.errno(result) != .INTR) return;
    }
}

pub fn drain(self: *Waker) void {
    var buffer: [64]u8 = undefined;
    while (std.c.read(self.read_fd, &buffer, buffer.len) > 0) {}
}

pub fn nowNs() u64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &ts) != 0) unreachable;
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

pub fn afterMs(ms: u32) u64 {
    return nowNs() + @as(u64, ms) * std.time.ns_per_ms;
}

pub const max_sockets = 16;

pub const Wait = struct {
    fds: [1 + max_sockets]std.c.pollfd = undefined,
    len: usize = 0,
    deadline_ns: u64 = std.math.maxInt(u64),

    pub fn add(self: *Wait, fd: std.c.fd_t, events: i16, deadline_ns: u64) void {
        self.fds[self.len] = .{ .fd = fd, .events = events, .revents = 0 };
        self.len += 1;
        self.deadline_ns = @min(self.deadline_ns, deadline_ns);
    }

    pub fn isReady(self: *const Wait, fd: std.c.fd_t) bool {
        for (self.fds[0..self.len]) |entry| {
            if (entry.fd == fd) return entry.revents != 0;
        }
        unreachable;
    }

    fn timeoutMs(self: *const Wait) c_int {
        const left = self.deadline_ns -| nowNs();
        const ms = std.math.divCeil(u64, left, std.time.ns_per_ms) catch unreachable;
        return @intCast(@min(ms, std.math.maxInt(c_int)));
    }

    pub fn poll(self: *Wait) error{ConnectionLost}!bool {
        std.debug.assert(self.len != 0);
        while (true) {
            const ready = std.c.poll(&self.fds, @intCast(self.len), self.timeoutMs());
            if (ready > 0) return true;
            if (ready < 0 and std.posix.errno(ready) != .INTR) return error.ConnectionLost;
            if (nowNs() >= self.deadline_ns) return false;
        }
    }
};

pub fn waitUntil(self: *const Waker, deadline_ns: u64) Wait {
    var wait: Wait = .{};
    wait.add(self.read_fd, std.c.POLL.IN, deadline_ns);
    return wait;
}

test "a wake makes the descriptor readable until drained" {
    var waker = try init();
    defer waker.deinit();
    var poll = [_]std.c.pollfd{.{ .fd = waker.read_fd, .events = std.c.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(@as(c_int, 0), std.c.poll(&poll, 1, 0));
    waker.wake();
    waker.wake();
    try std.testing.expectEqual(@as(c_int, 1), std.c.poll(&poll, 1, 0));
    waker.drain();
    try std.testing.expectEqual(@as(c_int, 0), std.c.poll(&poll, 1, 0));
}

test "a wake identifies ready descriptors independently of registration order" {
    var first = try init();
    defer first.deinit();
    var second = try init();
    defer second.deinit();
    var wait = first.waitUntil(0);
    wait.add(second.read_fd, std.c.POLL.IN, 0);
    second.wake();
    try std.testing.expect(try wait.poll());
    try std.testing.expect(!wait.isReady(first.read_fd));
    try std.testing.expect(wait.isReady(second.read_fd));
    first.wake();
    try std.testing.expect(try wait.poll());
    try std.testing.expect(wait.isReady(first.read_fd));
    try std.testing.expect(wait.isReady(second.read_fd));
}
