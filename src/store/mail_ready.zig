const std = @import("std");
const change_ring = @import("../change_ring.zig");
const Id = change_ring.Id;
const lanes = @import("../store_slice.zig");
const Pair = @import("session_mail.zig").Pair;

pub const credit = 16;

pub const Key = struct {
    sender: Id,
    target: Id,

    pub fn of(pair: Pair) Key {
        return .{ .sender = pair.from.ref, .target = pair.to.ref };
    }
};

pub const BlockedTargets = struct {
    refs: [credit]Id = undefined,
    len: u8 = 0,
    overflow: bool = false,

    pub fn add(self: *BlockedTargets, ref: Id) void {
        for (self.refs[0..self.len]) |stored| if (std.mem.eql(u8, &stored, &ref)) return;
        if (self.len == credit) {
            self.overflow = true;
            return;
        }
        self.refs[self.len] = ref;
        self.len += 1;
    }

    pub fn affected(self: *const BlockedTargets, touched: *const change_ring.Touched, scoped: bool) bool {
        if (self.len == 0) return false;
        if (self.overflow or !scoped or touched.everything or touched.count == 0) return true;
        for (touched.listed()) |entry| {
            for (self.refs[0..self.len]) |stored| if (std.mem.eql(u8, &stored, &entry.session)) return true;
        }
        return false;
    }
};

pub const Cohort = struct {
    keys: [credit]Key = undefined,
    len: usize = 0,

    pub fn slice(batch: *const Cohort) []const Key {
        return batch.keys[0..batch.len];
    }

    pub fn containsTarget(batch: *const Cohort, target: Id) bool {
        for (batch.slice()) |key| if (std.mem.eql(u8, &key.target, &target)) return true;
        return false;
    }
};

pub const Pass = struct {
    by_lane: [lanes.max_count]Cohort = @splat(.{}),
    count: usize = 0,

    pub fn lane(self: *const Pass, index: usize) []const Key {
        return self.by_lane[index].slice();
    }
};

const Queue = struct { first: ?Key = null, last: ?Key = null };
const Entry = struct {
    next: ?Key = null,
    state: enum { queued, serving, changed, blocked } = .queued,
};

pub const Outcome = enum { cleaned, empty, blocked, retry };

pub const Ready = struct {
    count: u8,
    start: u8 = 0,
    queues: [lanes.max_count]Queue = @splat(.{}),
    members: std.AutoHashMapUnmanaged(Key, Entry) = .empty,

    pub fn init(count: u8) Ready {
        std.debug.assert(count > 0 and count <= lanes.max_count);
        return .{ .count = count };
    }

    pub fn deinit(self: *Ready, allocator: std.mem.Allocator) void {
        self.members.deinit(allocator);
    }

    pub fn notice(self: *Ready, allocator: std.mem.Allocator, key: Key) !void {
        const member = try self.members.getOrPut(allocator, key);
        if (member.found_existing) switch (member.value_ptr.state) {
            .queued, .changed => return,
            .serving => {
                member.value_ptr.state = .changed;
                return;
            },
            .blocked => {},
        };
        self.enqueue(key);
    }

    fn enqueue(self: *Ready, key: Key) void {
        const queue = &self.queues[lanes.home(&key.target, self.count)];
        self.members.getPtr(key).?.* = .{};
        if (queue.last) |tail| self.members.getPtr(tail).?.next = key else queue.first = key;
        queue.last = key;
    }

    fn take(self: *Ready, lane: u8, batch: *Cohort) bool {
        const queue = &self.queues[lane];
        const last = queue.last orelse return false;
        for (0..credit) |_| {
            const key = queue.first.?;
            const entry = self.members.getPtr(key).?;
            queue.first = entry.next;
            if (queue.first == null) queue.last = null;
            if (batch.containsTarget(key.target)) {
                self.enqueue(key);
                if (std.meta.eql(last, key)) break;
                continue;
            }
            entry.* = .{ .state = .serving };
            batch.keys[batch.len] = key;
            batch.len += 1;
            return true;
        }
        return false;
    }

    pub fn hasQueued(self: *const Ready) bool {
        for (self.queues[0..self.count]) |queue| if (queue.first != null) return true;
        return false;
    }

    pub fn poll(self: *Ready) Pass {
        return self.takeUpTo(credit);
    }

    pub fn takeUpTo(self: *Ready, limit: usize) Pass {
        std.debug.assert(limit <= credit);
        var pass: Pass = .{};
        var idle: u8 = 0;
        while (pass.count < limit and idle < self.count) {
            const lane = self.start;
            self.start = (lane + 1) % self.count;
            idle += 1;
            if (!self.take(lane, &pass.by_lane[lane])) continue;
            pass.count += 1;
            idle = 0;
        }
        return pass;
    }

    pub fn finish(self: *Ready, key: Key, outcome: Outcome) void {
        const entry = self.members.getPtr(key).?;
        std.debug.assert(entry.state == .serving or entry.state == .changed);
        if (entry.state == .changed) return self.enqueue(key);
        switch (outcome) {
            .cleaned, .retry => self.enqueue(key),
            .blocked => entry.state = .blocked,
            .empty => std.debug.assert(self.members.remove(key)),
        }
    }
};

fn keyFor(index: usize) Key {
    var target: Id = "aaaaaa".*;
    target[5] = @intCast(index);
    return .{ .sender = "sender".*, .target = target };
}

test "Session mail rotates busy lanes with sixteen credits, serving every cold pair across retries" {
    for ([_]u8{ 1, 2, 3, 16 }) |count| {
        var ready = Ready.init(count);
        defer ready.deinit(std.testing.allocator);
        for (0..32) |i| {
            try ready.notice(std.testing.allocator, keyFor(i));
            try ready.notice(std.testing.allocator, keyFor(i));
        }
        var seen: [32]bool = @splat(false);
        for (0..3) |_| {
            const pass = ready.poll();
            try std.testing.expectEqual(credit, pass.count);
            for (pass.by_lane[0..count], 0..) |*batch, lane| {
                try std.testing.expect(batch.len > 0);
                for (batch.slice()) |key| {
                    try std.testing.expectEqual(lane, lanes.home(&key.target, count));
                    seen[key.target[5]] = true;
                    ready.finish(key, .cleaned);
                }
            }
        }
        for (seen) |served| try std.testing.expect(served);
    }
}

test "Session mail parks a blocked pair, rotates senders and retains notices during service" {
    for ([_]Outcome{ .empty, .blocked }) |stale| {
        var ready = Ready.init(1);
        defer ready.deinit(std.testing.allocator);
        const a = keyFor(0);
        const b: Key = .{ .sender = "other0".*, .target = a.target };
        const c = keyFor(1);
        for ([_]Key{ a, b, c }) |key| try ready.notice(std.testing.allocator, key);
        const first = ready.poll();
        try std.testing.expectEqualSlices(Key, &.{ a, c }, first.by_lane[0].slice());
        ready.finish(c, .empty);
        ready.finish(a, .blocked);
        const second = ready.poll();
        try std.testing.expectEqualSlices(Key, &.{b}, second.by_lane[0].slice());
        try ready.notice(std.testing.allocator, b);
        ready.finish(b, stale);
        try std.testing.expectEqual(1, ready.poll().count);
        ready.finish(b, .empty);
        try std.testing.expectEqual(0, ready.poll().count);
        try ready.notice(std.testing.allocator, a);
        try std.testing.expectEqual(a, ready.poll().by_lane[0].keys[0]);
    }
}

test "Blocked targets wake only for a touched parked session, and saturate without evicting" {
    const parked = keyFor(0).target;
    const other = keyFor(1).target;
    var blocked: BlockedTargets = .{};
    var touched: change_ring.Touched = .{};
    try std.testing.expect(!blocked.affected(&touched, true));
    blocked.add(parked);
    blocked.add(parked);
    try std.testing.expectEqual(1, blocked.len);
    touched.add(.{ .session = other, .workspace = 1 });
    try std.testing.expect(!blocked.affected(&touched, true));
    touched = .{};
    touched.add(.{ .session = other, .workspace = 1 });
    touched.add(.{ .session = parked, .workspace = 1 });
    try std.testing.expect(blocked.affected(&touched, true));
    try std.testing.expect(blocked.affected(&touched, false));
    touched = .{};
    try std.testing.expect(blocked.affected(&touched, true));
    touched = .{ .everything = true };
    try std.testing.expect(blocked.affected(&touched, true));
    blocked = .{};
    try std.testing.expect(!blocked.affected(&touched, true));

    var full: BlockedTargets = .{};
    for (0..credit + 1) |i| full.add(keyFor(i).target);
    const first = keyFor(0).target;
    try std.testing.expect(full.overflow);
    try std.testing.expectEqual(credit, full.len);
    try std.testing.expectEqualSlices(u8, &first, &full.refs[0]);
    touched = .{};
    touched.add(.{ .session = other, .workspace = 1 });
    try std.testing.expect(full.affected(&touched, true));
    full = .{};
    try std.testing.expect(!full.overflow);
    try std.testing.expect(!full.affected(&touched, true));
}
