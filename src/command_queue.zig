const std = @import("std");
const Class = @import("ticket_ledger.zig").Class;

pub const Rule = struct {
    class: Class,
    urgent: bool = false,
    coalesces: bool = false,
    saves: bool = false,
    launch_failure: enum { propagate, deliver } = .propagate,
};

pub fn Queue(comptime Command: type, comptime capacity: usize, comptime rules: std.enums.EnumFieldStruct(std.meta.Tag(Command), Rule, null)) type {
    return struct {
        const Self = @This();
        pub const Kind = std.meta.Tag(Command);

        items: [capacity]Command = undefined,
        len: usize = 0,

        const table = std.enums.EnumArray(Kind, Rule).init(rules);

        pub fn rule(kind: Kind) Rule {
            return table.get(kind);
        }

        pub fn full(self: *const Self) bool {
            return self.len == capacity;
        }

        pub fn empty(self: *const Self) bool {
            return self.len == 0;
        }

        pub fn waitingAcrossThreads(self: *const Self) bool {
            return @atomicLoad(usize, &self.len, .monotonic) != 0;
        }

        pub fn holds(self: *const Self, kind: Kind) bool {
            return self.find(kind) != null;
        }

        pub fn custody(self: *const Self, running: ?Command, kind: Kind) ?Command {
            if (running) |command| if (std.meta.activeTag(command) == kind) return command;
            return if (self.find(kind)) |index| self.items[index] else null;
        }

        pub fn add(self: *Self, command: Command) error{CommandQueueFull}!void {
            const kind = std.meta.activeTag(command);
            if (rule(kind).coalesces) if (self.find(kind)) |index| {
                Command.coalesce(&self.items[index], command);
                return;
            };
            if (self.full()) return error.CommandQueueFull;
            self.items[self.len] = command;
            @atomicStore(usize, &self.len, self.len + 1, .monotonic);
        }

        pub const Mode = enum { all, lent, leaving };

        pub fn next(self: *Self, mode: Mode) ?Command {
            if (mode != .all) for (self.items[0..self.len], 0..) |command, index| {
                const policy = rule(std.meta.activeTag(command));
                const eligible = if (mode == .lent) policy.urgent else policy.saves;
                if (eligible) return self.take(index);
            };
            return if (self.empty() or mode == .leaving) null else self.take(0);
        }

        pub fn queued(self: *const Self) []const Command {
            return self.items[0..self.len];
        }

        pub fn withdraw(self: *Self, index: usize) Command {
            return self.take(index);
        }

        fn find(self: *const Self, kind: Kind) ?usize {
            for (self.items[0..self.len], 0..) |command, index| {
                if (std.meta.activeTag(command) == kind) return index;
            }
            return null;
        }

        fn take(self: *Self, index: usize) Command {
            const command = self.items[index];
            std.mem.copyForwards(Command, self.items[index .. self.len - 1], self.items[index + 1 .. self.len]);
            @atomicStore(usize, &self.len, self.len - 1, .monotonic);
            return command;
        }
    };
}

const Test = union(enum) {
    read: u8,
    host: ?u8,
    stop: u8,
    save: u8,

    fn coalesce(queued: *Test, later: Test) void {
        if (later.host) |ticket| queued.host = ticket;
    }
};

const TestQueue = Queue(Test, 4, .{
    .read = .{ .class = .read },
    .host = .{ .class = .read, .coalesces = true },
    .stop = .{ .class = .mutation, .urgent = true },
    .save = .{ .class = .mutation, .saves = true },
});

test "a Command queue runs the oldest first, an urgent one first while lent, and keeps every rule over every pair of kinds" {
    const kinds = std.enums.values(std.meta.Tag(Test));
    for (kinds) |first| for (kinds) |second| for ([_]bool{ false, true }) |lent| {
        var queue: TestQueue = .{};
        try queue.add(sample(first, 1));
        try queue.add(sample(second, 2));
        const folded = first == second and TestQueue.rule(first).coalesces;
        const mode: TestQueue.Mode = if (lent) .lent else .all;
        const taken = queue.next(mode).?;
        const urgent_second = lent and !TestQueue.rule(first).urgent and TestQueue.rule(second).urgent;
        try std.testing.expectEqual(if (urgent_second) second else first, std.meta.activeTag(taken));
        if (folded) {
            try std.testing.expectEqual(@as(?u8, 2), taken.host);
            try std.testing.expect(queue.empty());
            continue;
        }
        const rest = queue.next(mode).?;
        try std.testing.expectEqual(if (urgent_second) first else second, std.meta.activeTag(rest));
        try std.testing.expect(queue.next(mode) == null);
    };
}

test "a Command queue refuses past its capacity, and keeps saves for leaving" {
    var queue: TestQueue = .{};
    try queue.add(.{ .read = 1 });
    try queue.add(.{ .save = 2 });
    try queue.add(.{ .host = null });
    try queue.add(.{ .stop = 3 });
    try std.testing.expect(queue.full());
    try std.testing.expectError(error.CommandQueueFull, queue.add(.{ .read = 4 }));
    try queue.add(.{ .host = 5 });
    try std.testing.expect(queue.holds(.host));

    try std.testing.expectEqual(@as(u8, 2), queue.next(.leaving).?.save);
    try std.testing.expect(queue.next(.leaving) == null);
    try std.testing.expectEqual(@as(usize, 3), queue.queued().len);
    try std.testing.expectEqual(@as(u8, 1), queue.next(.all).?.read);
    try std.testing.expectEqual(@as(?u8, 5), queue.next(.all).?.host);
    try std.testing.expectEqual(@as(u8, 3), queue.next(.all).?.stop);
    try std.testing.expect(queue.empty());
}

test "a withdrawn Command leaves the rest in order" {
    var queue: TestQueue = .{};
    try queue.add(.{ .read = 1 });
    try queue.add(.{ .read = 2 });
    try queue.add(.{ .stop = 3 });
    try std.testing.expectEqual(@as(u8, 2), queue.withdraw(1).read);
    try std.testing.expectEqual(@as(u8, 1), queue.next(.all).?.read);
    try std.testing.expectEqual(@as(u8, 3), queue.next(.all).?.stop);
    try std.testing.expect(queue.empty());
}

fn sample(kind: std.meta.Tag(Test), value: u8) Test {
    return switch (kind) {
        .read => .{ .read = value },
        .host => .{ .host = value },
        .stop => .{ .stop = value },
        .save => .{ .save = value },
    };
}

test "a Command is in custody while the worker runs it or it waits in the queue, and the running one comes first" {
    const Case = struct { running: ?Test, queued: []const Test, expected: ?Test };
    for ([_]Case{
        .{ .running = null, .queued = &.{}, .expected = null },
        .{ .running = .{ .read = 1 }, .queued = &.{}, .expected = null },
        .{ .running = .{ .stop = 1 }, .queued = &.{}, .expected = .{ .stop = 1 } },
        .{ .running = null, .queued = &.{ .{ .read = 2 }, .{ .stop = 3 }, .{ .stop = 4 } }, .expected = .{ .stop = 3 } },
        .{ .running = .{ .read = 1 }, .queued = &.{.{ .stop = 3 }}, .expected = .{ .stop = 3 } },
        .{ .running = .{ .stop = 1 }, .queued = &.{.{ .stop = 3 }}, .expected = .{ .stop = 1 } },
    }) |case| {
        var queue: TestQueue = .{};
        for (case.queued) |command| try queue.add(command);
        try std.testing.expectEqualDeep(case.expected, queue.custody(case.running, .stop));
    }
}
