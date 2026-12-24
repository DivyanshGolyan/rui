const std = @import("std");
const Id = @import("../change_ring.zig").Id;
const lanes = @import("../store_slice.zig");
const stderr = @import("../stderr.zig");
const Pair = @import("session_mail.zig").Pair;

pub const credit = 16;

pub const Key = struct {
    sender: Id,
    target: Id,

    pub fn of(pair: Pair) Key {
        return .{ .sender = pair.from.ref, .target = pair.to.ref };
    }

    pub fn results(target: Id) Key {
        return .{ .sender = @splat(0), .target = target };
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

pub const Outcome = enum { cleaned, empty, blocked, damaged, retry };

pub const LeftOut = struct {
    keys: std.AutoHashMapUnmanaged(Key, void) = .empty,

    pub fn add(self: *LeftOut, key: Key) !void {
        try self.keys.put(std.heap.c_allocator, key, {});
        if (std.meta.eql(key, Key.results(key.target))) {
            stderr.print("rui: held results for Session {s} are left out until Rui restarts\n", .{&key.target});
        } else stderr.print("rui: mail from Session {s} to Session {s} is left out until Rui restarts\n", .{ &key.sender, &key.target });
    }

    pub fn deinit(self: *LeftOut) void {
        self.keys.deinit(std.heap.c_allocator);
    }
};

pub const Ready = struct {
    count: u8,
    start: u8 = 0,
    queues: [lanes.max_count]Queue = @splat(.{}),
    members: std.AutoHashMapUnmanaged(Key, Entry) = .empty,
    queued: usize = 0,
    blocked: usize = 0,

    pub fn init(count: u8) Ready {
        std.debug.assert(count > 0 and count <= lanes.max_count);
        return .{ .count = count };
    }

    pub fn deinit(self: *Ready, allocator: std.mem.Allocator) void {
        self.members.deinit(allocator);
    }

    pub const Pending = struct { queued: bool, blocked: bool };

    pub fn pending(self: *const Ready) Pending {
        return .{ .queued = self.queued != 0, .blocked = self.blocked != 0 };
    }

    pub fn notice(self: *Ready, allocator: std.mem.Allocator, key: Key) !void {
        const member = try self.members.getOrPut(allocator, key);
        if (member.found_existing) switch (member.value_ptr.state) {
            .queued, .changed => return,
            .serving => {
                member.value_ptr.state = .changed;
                return;
            },
            .blocked => self.blocked -= 1,
        };
        self.enqueue(key);
    }

    fn enqueue(self: *Ready, key: Key) void {
        self.members.getPtr(key).?.* = .{};
        self.queued += 1;
        self.link(key);
    }

    fn link(self: *Ready, key: Key) void {
        const queue = &self.queues[lanes.home(&key.target, self.count)];
        self.members.getPtr(key).?.next = null;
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
                self.link(key);
                if (std.meta.eql(last, key)) break;
                continue;
            }
            entry.* = .{ .state = .serving };
            self.queued -= 1;
            batch.keys[batch.len] = key;
            batch.len += 1;
            return true;
        }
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
            .blocked => {
                entry.state = .blocked;
                self.blocked += 1;
            },
            .empty, .damaged => std.debug.assert(self.members.remove(key)),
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
        try std.testing.expect(!ready.pending().blocked);
        for ([_]Key{ a, b, c }) |key| try ready.notice(std.testing.allocator, key);
        try std.testing.expect(ready.pending().queued);
        const first = ready.poll();
        try std.testing.expectEqualSlices(Key, &.{ a, c }, first.by_lane[0].slice());
        try std.testing.expect(ready.pending().queued);
        ready.finish(c, .empty);
        ready.finish(a, .blocked);
        try std.testing.expect(ready.pending().blocked);
        const second = ready.poll();
        try std.testing.expectEqualSlices(Key, &.{b}, second.by_lane[0].slice());
        try std.testing.expect(!ready.pending().queued);
        try std.testing.expect(ready.pending().blocked);
        try ready.notice(std.testing.allocator, b);
        try std.testing.expect(!ready.pending().queued);
        ready.finish(b, stale);
        try std.testing.expect(ready.pending().queued);
        try std.testing.expectEqual(1, ready.poll().count);
        ready.finish(b, .empty);
        try std.testing.expectEqual(0, ready.poll().count);
        try std.testing.expect(!ready.pending().queued);
        try std.testing.expect(ready.pending().blocked);
        try ready.notice(std.testing.allocator, a);
        try std.testing.expect(!ready.pending().blocked);
        try std.testing.expect(ready.pending().queued);
        try std.testing.expectEqual(a, ready.poll().by_lane[0].keys[0]);
        try std.testing.expect(!ready.pending().queued);
    }
}
