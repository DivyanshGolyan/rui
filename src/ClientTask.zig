const timing = @import("profile.zig");
const std = @import("std");
const stall = @import("tui_stall.zig");
const client = @import("client.zig");
const protocol_reply = @import("protocol_reply.zig");
const signal_stack = @import("signal_stack.zig");
const Self = @This();

pub const Run = *const fn (*anyopaque, *Self) anyerror!void;
pub var running: std.atomic.Value(u32) = .init(0);
io: std.Io = undefined,
context: *anyopaque = undefined,
run: Run = undefined,
thread: ?std.Thread = null,
on_complete: ?struct {
    context: *anyopaque,
    notify: *const fn (*anyopaque, std.Io) void,
} = null,
cancellation: client.Cancellation = .{},
mutex: std.Io.Mutex = .init,
result: struct {
    started: u64 = 0,
    finished: u64 = 0,
    outcome: ?anyerror!void = null,
    failure_origin: client.FailureOrigin = .local,
    activity_instance: ?[16]u8 = null,
} = .{},
read_failure: ?protocol_reply.ReadFailure = null,

pub fn start(self: *Self, io: std.Io, context: *anyopaque, run: Run) !void {
    std.debug.assert(self.thread == null);
    self.io = io;
    self.context = context;
    self.run = run;
    self.cancellation = .{};
    self.result = .{ .started = timing.begin() };
    self.read_failure = null;
    self.thread = try signal_stack.spawn(.{}, execute, .{self});
    _ = running.fetchAdd(1, .monotonic);
}

fn execute(self: *Self) void {
    const result = self.run(self.context, self);
    self.mutex.lockUncancelable(self.io);
    self.result.finished = timing.begin();
    self.result.outcome = result;
    self.mutex.unlock(self.io);
    if (self.on_complete) |done| done.notify(done.context, self.io);
}

pub fn requests(self: *Self) client.Requests {
    return self.readContext().requests();
}

pub fn readContext(self: *Self) client.ReadContext {
    return .{ .io = self.io, .cancellation = &self.cancellation, .read_failure = &self.read_failure, .origin = &self.result.failure_origin, .activity_instance = &self.result.activity_instance };
}

pub fn completed(self: *Self) bool {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    return self.result.outcome != null;
}

pub fn cancel(self: *Self) void {
    self.cancellation.requestStop();
}

pub fn join(self: *Self) !void {
    if (self.thread == null) return;
    self.wait();
    try self.result.outcome.?;
}

pub const Joined = struct { outcome: anyerror!void, read_failure: ?protocol_reply.ReadFailure };

fn wait(self: *Self) void {
    std.debug.assert(self.thread != null);
    const prior = stall.mark(.host);
    defer _ = stall.mark(prior);
    self.thread.?.join();
    self.thread = null;
    _ = running.fetchSub(1, .monotonic);
    if (self.result.started != 0 and self.result.finished != 0) {
        const received = timing.begin();
        timing.span(self.result.started, .task_wait, 0, self.result.finished -| self.result.started);
        timing.span(self.result.finished, .task_receipt, 0, received -| self.result.finished);
    }
}

pub fn joinRead(self: *Self) Joined {
    self.wait();
    const failure = self.read_failure;
    self.read_failure = null;
    return .{ .outcome = self.result.outcome.?, .read_failure = failure };
}

test "ClientTask read diagnostic survives join with isolated borrowers and resets on reuse" {
    const Worker = struct {
        fn run(raw: *anyopaque, owner: *Self) !void {
            const code: *[]const u8 = @ptrCast(@alignCast(raw));
            if (code.*.len == 0) return;
            var failure: protocol_reply.ReadFailure = .{ .status = 503, .diagnostic = .{ .type = .{}, .code = .{} } };
            try failure.diagnostic.type.set("busy");
            try failure.diagnostic.code.set(code.*);
            const borrower = owner.requests();
            try std.testing.expectEqual(error.HostInvocationFailed, borrower.failRead(failure));
            failure.status = 500;
            try failure.diagnostic.code.set("canonical_store_failure");
            return borrower.failRead(failure);
        }
    };
    var first: Self = .{};
    var second: Self = .{};
    var first_code: []const u8 = "classification_capacity_exhausted";
    var second_code: []const u8 = "other\x1b\n";
    try first.start(std.testing.io, @ptrCast(&first_code), Worker.run);
    try second.start(std.testing.io, @ptrCast(&second_code), Worker.run);
    const first_joined = first.joinRead();
    const second_joined = second.joinRead();
    try std.testing.expectError(error.CanonicalStoreFailure, first_joined.outcome);
    try std.testing.expectError(error.CanonicalStoreFailure, second_joined.outcome);
    const failures = [_]protocol_reply.ReadFailure{ first_joined.read_failure.?, second_joined.read_failure.? };
    for (failures, [_][]const u8{ first_code, second_code }) |failure, code| {
        try std.testing.expectEqual(@as(u16, 503), failure.status);
        try std.testing.expectEqualStrings("busy", failure.diagnostic.type.slice());
        try std.testing.expectEqualStrings(code, failure.diagnostic.code.slice());
    }
    try std.testing.expect(first.read_failure == null and second.read_failure == null);
    first_code = "";
    try first.start(std.testing.io, @ptrCast(&first_code), Worker.run);
    const reused = first.joinRead();
    try reused.outcome;
    try std.testing.expect(reused.read_failure == null);
    try std.testing.expect(first.read_failure == null);
}

test "ClientTask requests report cancellation until the next launch resets it" {
    const Worker = struct {
        fn run(_: *anyopaque, task: *Self) !void {
            try task.requests().check();
        }
    };
    var context: u8 = 0;
    var task: Self = .{};
    try task.requests().check();
    task.cancel();
    try std.testing.expectError(error.Cancelled, task.requests().check());
    try task.start(std.testing.io, &context, Worker.run);
    try task.join();
}

test "ClientTask worker that cancels itself joins as Cancelled" {
    const Worker = struct {
        fn run(_: *anyopaque, task: *Self) !void {
            task.cancel();
            try task.requests().check();
        }
    };
    var context: u8 = 0;
    var task: Self = .{};
    try task.start(std.testing.io, &context, Worker.run);
    try std.testing.expectError(error.Cancelled, task.join());
}

test "ClientTask read context binds the joined result and resets origin for each launch" {
    const Worker = struct {
        fn failed(_: *anyopaque, task: *Self) !void {
            const read = task.readContext();
            const borrower = read.requests();
            try std.testing.expect(borrower.failure_origin.? == &task.result.failure_origin);
            read.origin.* = .host_transport;
            borrower.activity_instance.?.* = @splat(1);
            return error.HostStopping;
        }
        fn done(_: *anyopaque, task: *Self) !void {
            try std.testing.expectEqual(client.FailureOrigin.local, task.result.failure_origin);
        }
    };
    var context: u8 = 0;
    var task: Self = .{};
    try task.start(std.testing.io, &context, Worker.failed);
    try std.testing.expectError(error.HostStopping, task.join());
    try std.testing.expectEqual(client.FailureOrigin.host_transport, task.result.failure_origin);
    try std.testing.expectEqual(@as([16]u8, @splat(1)), task.result.activity_instance.?);
    try task.start(std.testing.io, &context, Worker.done);
    try task.join();
    try std.testing.expect(task.result.activity_instance == null);
    try std.testing.expectEqual(client.FailureOrigin.local, task.result.failure_origin);
}

test "TUI profile splits ClientTask worker and receipt once per join including cancellation" {
    timing.testStart();
    defer timing.testStop();
    const Worker = struct {
        fn run(_: *anyopaque, _: *Self) !void {
            return error.Cancelled;
        }
    };
    var context: u8 = 0;
    var task: Self = .{};
    try task.start(std.testing.io, &context, Worker.run);
    try std.testing.expectError(error.Cancelled, task.join());
    try task.join();
    try task.start(std.testing.io, &context, Worker.run);
    try std.testing.expectError(error.Cancelled, task.joinRead().outcome);
    try std.testing.expectEqual(2, timing.testCount(.task_wait));
    try std.testing.expectEqual(2, timing.testCount(.task_receipt));
}
