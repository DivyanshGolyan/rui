const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Step = enum { waiting, progressed, retired, halt };

pub fn Table(comptime Active: type, comptime order: enum { first_free, custody }) type {
    return struct {
        const Self = @This();
        const Entry = struct { slot: usize, active: *Active };

        entries: std.ArrayList(Entry) = .empty,

        pub fn any(self: *const Self) bool {
            return self.entries.items.len != 0;
        }

        pub fn contains(self: *const Self, action: u64) bool {
            for (self.entries.items) |entry| {
                if (entry.active.attempt.binding.action_id == action) return true;
            }
            return false;
        }

        pub fn reserveOne(self: *Self, allocator: Allocator) Allocator.Error!void {
            try self.entries.ensureUnusedCapacity(allocator, 1);
        }

        pub fn install(self: *Self, active: *Active) void {
            const custody: ?usize = switch (order) {
                .first_free => null,
                .custody => active.attempt.token.index,
            };
            var at: usize = 0;
            for (self.entries.items) |entry| {
                if (entry.slot > (custody orelse at)) break;
                if (custody) |slot| std.debug.assert(entry.slot != slot);
                at += 1;
            }
            self.entries.insertAssumeCapacity(at, .{ .slot = custody orelse at, .active = active });
        }

        pub fn service(self: *Self, allocator: Allocator, context: anytype, comptime step: anytype) bool {
            var progress = false;
            var halted = false;
            var retained: usize = 0;
            for (self.entries.items, 0..) |entry, index| {
                if (!halted) switch (step(entry.active, context)) {
                    .waiting => {},
                    .progressed => progress = true,
                    .retired => {
                        progress = true;
                        continue;
                    },
                    .halt => halted = true,
                };
                if (retained != index) self.entries.items[retained] = entry;
                retained += 1;
            }
            if (retained != self.entries.items.len) self.compact(allocator, retained);
            return progress;
        }

        fn compact(self: *Self, allocator: Allocator, retained: usize) void {
            const capacity = self.entries.capacity;
            if (capacity * @sizeOf(Entry) < std.heap.pageSize() or retained > capacity / 4) {
                self.entries.shrinkRetainingCapacity(retained);
            } else if (retained == 0) {
                self.entries.clearAndFree(allocator);
            } else {
                self.entries.shrinkAndFree(allocator, retained);
            }
        }

        pub fn deinit(self: *Self, allocator: Allocator) void {
            self.entries.clearAndFree(allocator);
        }
    };
}

const TestCall = struct {
    attempt: struct { token: struct { index: usize }, binding: struct { action_id: u64 } },
    outcome: Step = .waiting,
    visits: usize = 0,

    fn init(id: u64, index: usize) TestCall {
        return .{ .attempt = .{ .token = .{ .index = index }, .binding = .{ .action_id = id } } };
    }

    fn visit(self: *TestCall, seen: *std.ArrayList(*TestCall)) Step {
        self.visits += 1;
        seen.appendAssumeCapacity(self);
        return self.outcome;
    }
};

test "hosted calls reuse low slots in service order and preserve unvisited calls across a halt" {
    const allocator = std.testing.allocator;
    inline for (.{ .first_free, .custody }) |order| {
        var calls: Table(TestCall, order) = .{};
        defer calls.deinit(allocator);
        var buffer: [4]*TestCall = undefined;
        var seen: std.ArrayList(*TestCall) = .initBuffer(&buffer);
        var a = TestCall.init(10, 1);
        var b = TestCall.init(20, 0);
        var c = TestCall.init(30, 2);
        for ([_]*TestCall{ &a, &b, &c }) |call| {
            try calls.reserveOne(allocator);
            calls.install(call);
        }
        const low = if (order == .first_free) &a else &b;
        const high = if (order == .first_free) &b else &a;
        low.outcome = .retired;
        high.outcome = .halt;
        try std.testing.expect(calls.service(allocator, &seen, TestCall.visit));
        try std.testing.expectEqualSlices(*TestCall, &.{ low, high }, seen.items);
        try std.testing.expect(!calls.contains(low.attempt.binding.action_id) and calls.contains(30));
        var replacement = TestCall.init(40, low.attempt.token.index);
        try calls.reserveOne(allocator);
        calls.install(&replacement);
        seen.clearRetainingCapacity();
        high.outcome = .waiting;
        try std.testing.expect(!calls.service(allocator, &seen, TestCall.visit));
        try std.testing.expectEqualSlices(*TestCall, &.{ &replacement, high, &c }, seen.items);
        for (seen.items) |call| call.outcome = .retired;
        seen.clearRetainingCapacity();
        try std.testing.expect(calls.service(allocator, &seen, TestCall.visit));
        try std.testing.expect(!calls.any());
        try std.testing.expect(!calls.service(allocator, &seen, TestCall.visit));
        try std.testing.expectEqualSlices(*TestCall, &.{ &replacement, high, &c }, seen.items);
        try std.testing.expectEqual(1, low.visits);
    }
}

test "hosted calls keep admitted work through growth failure and retire a burst once even if shrinking fails" {
    const allocator = std.testing.allocator;
    const count = std.heap.pageSize() / @sizeOf(usize);
    const batch = try allocator.alloc(TestCall, count);
    defer allocator.free(batch);
    var seen: std.ArrayList(*TestCall) = try .initCapacity(allocator, count);
    defer seen.deinit(allocator);
    for ([_]bool{ false, true }) |refuse_shrink| {
        var account: std.testing.FailingAllocator = .init(allocator, .{ .resize_fail_index = 0, .fail_index = 1 });
        const tracked = account.allocator();
        var calls: Table(TestCall, .custody) = .{};
        defer calls.deinit(tracked);
        for (batch, 0..) |*call, i| {
            call.* = .init(i + 1, 87_288 + i);
            call.outcome = .retired;
            calls.reserveOne(tracked) catch {
                try std.testing.expect(i > 0 and calls.contains(1) and !calls.contains(i + 1));
                try std.testing.expect(account.allocated_bytes < std.heap.pageSize());
                account.fail_index = std.math.maxInt(usize);
                try calls.reserveOne(tracked);
            };
            calls.install(call);
        }
        try std.testing.expect(account.has_induced_failure);
        const survivor = &batch[count - 1];
        survivor.outcome = .progressed;
        if (refuse_shrink) account.fail_index = account.alloc_index;
        seen.clearRetainingCapacity();
        try std.testing.expect(calls.service(tracked, &seen, TestCall.visit));
        try std.testing.expectEqual(count, seen.items.len);
        for (batch, seen.items) |*expected, actual| {
            try std.testing.expect(expected == actual);
            try std.testing.expectEqual(1, actual.visits);
        }
        try std.testing.expect(calls.contains(count) and !calls.contains(1));
        const retained = account.allocated_bytes - account.freed_bytes;
        try std.testing.expectEqual(refuse_shrink, retained >= std.heap.pageSize());
        survivor.outcome = .retired;
        seen.clearRetainingCapacity();
        try std.testing.expect(calls.service(tracked, &seen, TestCall.visit));
        try std.testing.expectEqualSlices(*TestCall, &.{survivor}, seen.items);
        try std.testing.expect(!calls.any());
        try std.testing.expect(account.allocated_bytes - account.freed_bytes < std.heap.pageSize());
    }
}
