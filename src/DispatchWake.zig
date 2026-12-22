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

pub const Sender = struct {
    target: *Self,

    pub fn signal(self: Sender) void {
        self.target.signal();
    }
};

pub fn sender(self: *Self) Sender {
    return .{ .target = self };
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

pub const nowNs = Waker.nowNs;
pub const afterMs = Waker.afterMs;
pub const Wait = Waker.Wait;

pub fn waitUntil(self: *Self, deadline_ns: u64) Wait {
    return self.descriptor.?.waitUntil(deadline_ns);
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
