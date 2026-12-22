const std = @import("std");
const Waker = @import("os").Waker;
const Self = @This();

pending: std.atomic.Value(bool) = .init(false),
descriptor: ?Waker = null,

pub fn fromIntake(pair: [2]std.c.fd_t) Self {
    return .{ .descriptor = .{ .read_fd = pair[1], .write_fd = pair[0] } };
}

pub fn init() !Self {
    return .{ .descriptor = try Waker.init() };
}

pub fn deinit(self: *Self) void {
    self.descriptor.?.deinit();
    self.* = undefined;
}

pub fn signal(self: *Self) void {
    if (self.pending.swap(true, .acq_rel)) return;
    if (self.descriptor) |*descriptor| descriptor.wake();
}

pub fn reset(self: *Self) void {
    if (self.descriptor) |*descriptor| descriptor.drain();
    _ = self.pending.swap(false, .acq_rel);
}

pub fn isSet(self: *Self) bool {
    return self.pending.load(.acquire);
}

pub fn nowNs() u64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &ts) != 0) unreachable;
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

pub fn afterMs(ms: u32) u64 {
    return nowNs() + @as(u64, ms) * std.time.ns_per_ms;
}

pub const Wait = struct {
    fds: [1 + @import("store_slice.zig").max_count]std.c.pollfd = undefined,
    len: usize = 0,
    deadline_ns: u64 = std.math.maxInt(u64),

    pub fn add(self: *Wait, fd: std.c.fd_t, events: i16, deadline_ns: u64) void {
        self.fds[self.len] = .{ .fd = fd, .events = events, .revents = 0 };
        self.len += 1;
        self.deadline_ns = @min(self.deadline_ns, deadline_ns);
    }

    pub fn poll(self: *Wait) error{ConnectionLost}!bool {
        std.debug.assert(self.len != 0);
        while (true) {
            const left = self.deadline_ns -| nowNs();
            const ms = std.math.divCeil(u64, left, std.time.ns_per_ms) catch unreachable;
            const ready = std.c.poll(&self.fds, @intCast(self.len), @intCast(@min(ms, std.math.maxInt(c_int))));
            if (ready > 0) return true;
            if (ready < 0 and std.posix.errno(ready) != .INTR) return error.ConnectionLost;
            if (nowNs() >= self.deadline_ns) return false;
        }
    }
};

pub fn waitUntil(self: *Self, deadline_ns: u64) Wait {
    var wait: Wait = .{};
    wait.add(self.descriptor.?.read_fd, std.c.POLL.IN, deadline_ns);
    return wait;
}

test "dispatch wake between scan and poll stays readable until the next sweep" {
    var wake = try init();
    defer wake.deinit();
    var other = try init();
    defer other.deinit();
    for ([_]usize{ 0, 1, 3 }) |count| {
        wake.reset();
        var wait = wake.waitUntil(nowNs());
        for (0..count) |_| wait.add(other.descriptor.?.read_fd, std.c.POLL.IN, nowNs());
        try std.testing.expect(!try wait.poll());
        wake.signal();
        wake.signal();
        try std.testing.expect(try wait.poll());
        try std.testing.expect(try wait.poll());
        wake.reset();
        try std.testing.expect(!try wait.poll());
        try std.testing.expect(!other.isSet());
    }
}
