const std = @import("std");
const hs = @import("host_settings.zig");
const Target = @import("host_mcp_auth.zig").Target;
const flow = @import("mcp/sign_in_flow.zig");
const registration = @import("oauth/registration.zig");
const loopback = @import("oauth/loopback.zig");
const signal_stack = @import("signal_stack.zig");
const Failure = @import("start_report.zig").Failure;
const Auth = @This();
const Capacity = @import("McpCapacity.zig");

init: std.process.Init,
directory: []const u8,
host: Host,
jobs: std.ArrayList(*Job) = .empty,
capacity: ?*Capacity = null,

const Host = struct {
    relist: *@import("server_mcp_relist.zig").Relist,
    lifecycle: *@import("server_host.zig").Lifecycle,
};

pub const Status = enum(u8) { idle, pending, succeeded, failed };

const Job = struct {
    url: hs.Url,
    host: Host,
    capacity: ?*Capacity,
    thread: std.Thread = undefined,
    stop: std.atomic.Value(bool) = .init(false),
    state: std.atomic.Value(Status) = .init(.pending),

    threadlocal var current: *Job = undefined;

    fn cancelled() bool {
        return current.stop.load(.acquire);
    }

    fn run(self: *Job, init: std.process.Init, work: *Work) void {
        current = self;
        const result: Status = result: {
            defer work.destroy(init.gpa);
            defer work.listener.deinit(init.io);
            var net = work.target.net();
            net.cancelled = cancelled;
            flow.receive(init.io, &work.listener, work.target.recordPath(), net, .{
                .paste = .{ .read = noPaste },
                .cancelled = cancelled,
                .wait_ns = flow.wait_minutes * std.time.ns_per_min,
            }, &work.rooms, noDisplay) catch break :result .failed;
            break :result .succeeded;
        };
        if (self.capacity) |capacity| capacity.release(.auth);
        if (result == .succeeded) {
            self.host.relist.signInChanged(self.url.slice(), .signed_in);
            self.host.lifecycle.wakeDispatch();
        }
        self.state.store(result, .release);
    }

    fn noPaste(_: []u8) ?usize {
        return null;
    }

    fn noDisplay(_: flow.Shown) !void {
        unreachable;
    }
};

const Work = struct {
    target: Target,
    rooms: flow.Rooms,
    listener: std.Io.net.Server,

    fn destroy(self: *Work, gpa: std.mem.Allocator) void {
        std.crypto.secureZero(u8, std.mem.asBytes(self));
        gpa.destroy(self);
    }
};

pub fn signIn(self: *Auth, allocator: std.mem.Allocator, name: []const u8, server: *hs.McpServer, ca_file: ?[]const u8) ![]const u8 {
    const gpa = self.init.gpa;
    if (self.capacity) |capacity| try capacity.acquire(.auth);
    errdefer if (self.capacity) |capacity| capacity.release(.auth);
    const work = try gpa.create(Work);
    errdefer work.destroy(gpa);
    const target = &work.target;
    target.* = .{};
    var failure: Failure = undefined;
    try target.load(self.init, name, server, true, ca_file, self.directory, &failure);
    self.cancel(server.url.slice());
    try self.jobs.ensureUnusedCapacity(gpa, 1);
    const job = try gpa.create(Job);
    errdefer gpa.destroy(job);
    job.* = .{ .url = server.url, .host = self.host, .capacity = self.capacity };
    work.listener = loopback.listen(self.init.io, &registration.redirect_ports) orelse return error.NoAnswerSource;
    errdefer work.listener.deinit(self.init.io);
    const requested = self.host.relist.requestedScope(name, target.endpoint());
    const link = try flow.prepare(self.init.io, target.endpoint(), target.client(), target.stepUp(requested.slice()), work.listener.socket.address.getPort(), target.net(), &work.rooms);
    const owned = try allocator.dupe(u8, link);
    errdefer allocator.free(owned);
    job.thread = try signal_stack.spawn(.{}, Job.run, .{ job, self.init, work });
    self.jobs.appendAssumeCapacity(job);
    return owned;
}

pub fn status(self: *const Auth, url: []const u8) Status {
    for (self.jobs.items) |job| {
        if (std.mem.eql(u8, job.url.slice(), url)) return job.state.load(.acquire);
    }
    return .idle;
}

pub fn cancel(self: *Auth, url: []const u8) void {
    for (self.jobs.items, 0..) |job, index| {
        if (std.mem.eql(u8, job.url.slice(), url)) return self.join(self.jobs.swapRemove(index));
    }
}

fn join(self: *Auth, job: *Job) void {
    job.stop.store(true, .release);
    job.thread.join();
    self.init.gpa.destroy(job);
}

pub fn deinit(self: *Auth) void {
    for (self.jobs.items) |job| self.join(job);
    self.jobs.deinit(self.init.gpa);
}

pub fn signOut(self: *Auth, server: *const hs.McpServer, ca_file: ?[]const u8) !flow.SignedOut {
    if (self.capacity) |capacity| try capacity.acquire(.auth);
    defer if (self.capacity) |capacity| capacity.release(.auth);
    var target: Target = .{};
    var failure: Failure = undefined;
    var copy = server.*;
    try target.load(self.init, "", &copy, false, ca_file, self.directory, &failure);
    self.cancel(server.url.slice());
    const room = try self.init.gpa.create(flow.Room);
    defer self.init.gpa.destroy(room);
    const result = try flow.signOut(self.init.io, target.recordPath(), target.net(), room);
    self.host.relist.signInChanged(target.endpoint(), .signed_out);
    return result;
}
