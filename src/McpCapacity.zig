const std = @import("std");
const descriptor = @import("descriptor_capacity.zig");
const settings = @import("server_mcp_settings.zig");
const Custody = @import("execution.zig").CustodyPool;
const os = @import("os");
const Self = @This();

pub const Use = enum { child, http, startup_http, auth };
const Counts = std.EnumArray(Use, usize);

io: std.Io,
room: usize,
counts: Counts = .initFill(0),
mutex: std.Io.Mutex = .init,
custody: ?*Custody = null,
lifecycle: ?*@import("server_host.zig").Lifecycle = null,
refresh: bool = false,

pub fn init(io: std.Io, room: usize, servers: []const settings.Server) Self {
    var self = Self{ .io = io, .room = room };
    for (servers) |server| self.counts.getPtr(if (server.transport == .stdio) .child else .startup_http).* += 1;
    return self;
}

pub fn descriptors(self: *const Self) usize {
    const auth = descriptor.authenticationDescriptors(os.tag) catch unreachable;
    const children = self.counts.get(.child);
    const local = if (children == 0) 0 else children * settings.pollfds_per_child + settings.spawn_transient_fds;
    const base = local + self.counts.get(.auth) * auth;
    const live = self.counts.get(.http);
    const remote = live + self.counts.get(.startup_http);
    if (remote == 0) return base;
    const wake: usize = if (os.tag == .macos) 2 else 1;
    const streams = @import("server_mcp_tasks.zig").max_running + 2 * remote;
    const refresh = if (self.refresh) auth else 0;
    return base + refresh + live * wake + streams * @import("http").max_dial_attempts;
}

fn resize(self: *Self) bool {
    const custody = self.custody orelse return true;
    const calls = descriptor.fitCalls(self.descriptors(), self.room) catch return false;
    return custody.setAdmissionLimit(@min(custody.capacity(), calls));
}

pub fn acquire(self: *Self, use: Use) error{McpCapacityBusy}!void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    self.counts.getPtr(use).* += 1;
    if (!self.resize()) {
        self.counts.getPtr(use).* -= 1;
        return error.McpCapacityBusy;
    }
}

pub fn release(self: *Self, use: Use) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    self.counts.getPtr(use).* -= 1;
    if (!self.resize()) unreachable;
    if (self.lifecycle) |lifecycle| lifecycle.wakeDispatch();
}

test "live MCP capacity follows targets, draining children and authentication jobs" {
    const room = try descriptor.callDescriptors(27);
    var budget = init(std.testing.io, room, &.{});
    var records: [27]@import("execution.zig").CustodyRecord = @splat(.{});
    var custody = Custody.initialize(&records);
    budget.custody = &custody;
    try std.testing.expectEqual(0, budget.descriptors());
    try budget.acquire(.child);
    const one = custody.admissionLimit();
    try std.testing.expectEqual(try descriptor.fitCalls(settings.pollfds_per_child + settings.spawn_transient_fds, room), one);
    try budget.acquire(.child);
    try budget.acquire(.http);
    const both = custody.admissionLimit();
    try std.testing.expect(both < one);
    try budget.acquire(.auth);
    try std.testing.expect(custody.admissionLimit() < both);
    budget.release(.auth);
    budget.release(.http);
    budget.release(.child);
    try std.testing.expectEqual(one, custody.admissionLimit());
    budget.release(.child);
    try std.testing.expectEqual(27, custody.admissionLimit());
    budget.room = try descriptor.callDescriptors(1);
    try std.testing.expectError(error.McpCapacityBusy, budget.acquire(.child));
    try std.testing.expectEqual(0, budget.descriptors());
}
