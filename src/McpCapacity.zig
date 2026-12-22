const DispatchWake = @import("DispatchWake.zig");
const std = @import("std");
const descriptor = @import("descriptor_capacity.zig");
const settings = @import("server_mcp_settings.zig");
const Custody = @import("execution.zig").CustodyPool;
const os = @import("os");
const Self = @This();

pub const Use = enum {
    child,
    http,
    startup_http,
    auth,

    pub fn of(server: *const settings.Server) Use {
        if (server.transport != .http) return .child;
        return if (server.dynamic) .http else .startup_http;
    }
};
const wake: usize = if (os.tag == .macos) 2 else 1;
const Counts = std.EnumArray(Use, usize);

io: std.Io,
room: usize,
startup_wakes: usize,
counts: Counts = .initFill(0),
mutex: std.Io.Mutex = .init,
custody: ?*Custody = null,
dispatch: ?DispatchWake.Sender = null,
ceiling: ?usize = null,
refresh: bool = false,

fn init(io: std.Io, room: usize, hosts: settings.Population) Self {
    var self = Self{ .io = io, .room = room, .startup_wakes = settings.Population.batchCount(hosts.endpoints) * wake };
    self.counts.set(.child, hosts.children);
    self.counts.set(.startup_http, hosts.endpoints);
    return self;
}

pub fn forHost(io: std.Io, needs: *descriptor.Needs, limit: usize, ceiling: ?usize, sign_ins: bool, hosts: settings.Population) !Self {
    const reserve = (try needs.requirement(1)).total - try descriptor.callDescriptors(1);
    var self = init(io, limit -| reserve, hosts);
    self.ceiling = ceiling;
    self.refresh = !needs.authentication_configured and sign_ins;
    needs.extra_execution = self.descriptors();
    return self;
}

pub fn maximumCalls(self: *const Self) !usize {
    const fitted = try descriptor.fitCalls(self.startup_wakes, self.room);
    return @min(fitted, self.ceiling orelse fitted);
}

pub fn bind(self: *Self, custody: *Custody, dispatch: DispatchWake.Sender) void {
    self.custody = custody;
    self.dispatch = dispatch;
    if (!self.resize()) unreachable;
}

pub fn unbind(self: *Self) void {
    self.custody = null;
    self.dispatch = null;
}

fn catalogDescriptors(targets: usize) usize {
    if (targets == 0) return 0;
    const partial_replies = targets;
    const previous_generation = 1;
    const page_or_generation_writer = 1;
    const scratch_directory = 1;
    return partial_replies + previous_generation + page_or_generation_writer + scratch_directory;
}

fn descriptors(self: *const Self) usize {
    const auth = descriptor.authenticationDescriptors(os.tag) catch unreachable;
    const children = self.counts.get(.child);
    const local = if (children == 0) 0 else children * settings.pollfds_per_child + settings.spawn_transient_fds;
    const live = self.counts.get(.http);
    const remote = live + self.counts.get(.startup_http);
    const base = self.startup_wakes + local + self.counts.get(.auth) * auth + catalogDescriptors(children + remote);
    if (remote == 0) return base;
    const streams = settings.Population.backgroundStreams(remote);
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
    if (self.dispatch) |dispatch| dispatch.signal();
}

test "live MCP capacity follows targets, draining children and authentication jobs" {
    const room = try descriptor.callDescriptors(27);
    var budget = init(std.testing.io, room, .{});
    var records: [27]@import("execution.zig").CustodyRecord = @splat(.{});
    var custody = Custody.initialize(&records);
    budget.custody = &custody;
    try std.testing.expectEqual(0, budget.descriptors());
    try budget.acquire(.child);
    const one = custody.admissionLimit();
    try std.testing.expectEqual(try descriptor.fitCalls(settings.pollfds_per_child + settings.spawn_transient_fds + 4, room), one);
    try budget.acquire(.child);
    try budget.acquire(.http);
    const child_fds = 2 * settings.pollfds_per_child + settings.spawn_transient_fds;
    const remote_fds = wake + settings.Population.backgroundStreams(1) * @import("http").max_dial_attempts;
    try std.testing.expectEqual(child_fds + remote_fds + 6, budget.descriptors());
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

test "live MCP admission agrees with startup and keeps the shared transport charged after the last target closes" {
    const io = std.testing.io;
    const needs: descriptor.Needs = .{ .inherited = 3, .line_capacity = 32, .ordinary_exchanges = 100, .control_exchanges = 3, .transport = .{ .listings = 0 }, .authentication_configured = true, .os_tag = os.tag };
    const limit = (try needs.requirement(27)).total;
    for ([_]?usize{ null, 1, 0 }) |ceiling| {
        var current = needs;
        var budget = try forHost(io, &current, limit, ceiling, true, .{ .endpoints = 1 });
        const plan = try descriptor.plan(current, limit, ceiling);
        var custody = try Custody.growing(try budget.maximumCalls());
        defer custody.deinit();
        var dispatch: DispatchWake = .{};
        budget.bind(&custody, dispatch.sender());
        defer budget.unbind();
        try std.testing.expectEqual(plan.serving.calls, custody.admissionLimit());
        budget.release(.startup_http);
        try std.testing.expectEqual(wake, budget.descriptors());
        try std.testing.expectEqual(try budget.maximumCalls(), custody.admissionLimit());
        try std.testing.expect(dispatch.isSet());
    }
}
