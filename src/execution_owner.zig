const std = @import("std");
const execution = @import("execution.zig");
const action_attempt = @import("action_attempt.zig");
const host_reply = @import("host_reply.zig");
const session_report = @import("session_report.zig");
const server_host = @import("server_host.zig");
const server_mcp_relist = @import("server_mcp_relist.zig");
const store_module = @import("store.zig");

const Lifecycle = server_host.Lifecycle;
const Probes = server_host.Probes;

pub const Execution = struct {
    custody: execution.CustodyPool,
    relist: ?*server_mcp_relist.Relist,
    lifecycle: *Lifecycle,
    scratch_used: *const std.atomic.Value(u64),

    pub fn init(
        self: *Execution,
        records: []execution.CustodyRecord,
        relist: ?*server_mcp_relist.Relist,
        lifecycle: *Lifecycle,
        scratch_used: *const std.atomic.Value(u64),
        store: ?*store_module.Store,
    ) void {
        self.start(.initialize(records), relist, lifecycle, scratch_used, store);
    }

    pub fn initGrowing(
        self: *Execution,
        relist: *server_mcp_relist.Relist,
        lifecycle: *Lifecycle,
        scratch_used: *const std.atomic.Value(u64),
        store: *store_module.Store,
    ) !void {
        const budget = relist.capacity.?;
        self.start(try .growing(try budget.maximumCalls()), relist, lifecycle, scratch_used, store);
        budget.bind(&self.custody, lifecycle.dispatchWake().event);
    }

    fn start(
        self: *Execution,
        custody: execution.CustodyPool,
        relist: ?*server_mcp_relist.Relist,
        lifecycle: *Lifecycle,
        scratch_used: *const std.atomic.Value(u64),
        store: ?*store_module.Store,
    ) void {
        self.* = .{ .custody = custody, .relist = relist, .lifecycle = lifecycle, .scratch_used = scratch_used };
        if (store) |open| open.modelTimingSource().* = self.custody.timingSource();
    }

    pub fn deinit(self: *Execution, store: *store_module.Store) void {
        store.modelTimingSource().* = .{};
        if (self.relist) |owner| if (owner.capacity) |budget| budget.unbind();
        self.custody.deinit();
    }

    pub fn facts(self: *const Execution) session_report.Execution {
        return .{
            .dispatch_fenced = !self.lifecycle.launchAllowed(),
            .custody_occupied = self.custody.held(),
            .scratch_used_bytes = self.scratch_used.load(.acquire),
        };
    }

    pub fn askMcpLists(self: *Execution, allocator: std.mem.Allocator, only: ?[]const u8) ![]server_mcp_relist.Relist.Asked {
        const owner = self.relist orelse return &.{};
        const asks = try owner.askAll(allocator, only);
        if (asks.len != 0) self.lifecycle.wakeDispatch();
        return asks;
    }

    pub fn mcpStatuses(self: *const Execution, allocator: std.mem.Allocator) ![]host_reply.ToolServerStatus {
        const owner = self.relist orelse return &.{};
        owner.lock();
        defer owner.unlock();
        const rows = try allocator.alloc(host_reply.ToolServerStatus, owner.servers.len);
        for (owner.servers.slice(), 0..) |server, index| {
            rows[index] = .{ .server = server.label, .status = owner.status(index), .listen = owner.streamState(index) };
        }
        return rows;
    }

    pub fn attempts(self: *Execution, store: *store_module.Store, probes: *Probes, background_after_ms: ?u64) action_attempt.Parts {
        return .{ .store = store, .lifecycle = self.lifecycle, .probes = probes, .custody = &self.custody, .background_after_ms = background_after_ms };
    }

    pub fn capacity(self: *const Execution) usize {
        return self.custody.admissionLimit();
    }
};

test "EXR-98 facts count held custody, not an in-flight admission reservation, beside the fence and scratch in force" {
    var records: [2]execution.CustodyRecord = @splat(.{});
    var lifecycle = Lifecycle.init(std.testing.io, undefined, false, null, null);
    var scratch_used: std.atomic.Value(u64) = .init(0);
    var owner: Execution = undefined;
    owner.init(&records, null, &lifecycle, &scratch_used, null);
    const cleanup = owner.custody.reserve().?;
    var permit = store_module.DispatchPermit{ .binding = .{ .session = "abcdef".*, .turn_id = 1, .operation_id = 1, .attempt_ordinal = 1 } };
    _ = try owner.custody.attach(cleanup, &permit);
    try owner.custody.detach(cleanup);
    const probe = owner.custody.reserve().?;
    try std.testing.expectEqual(@as(usize, 1), owner.facts().custody_occupied);
    try std.testing.expectEqual(@as(usize, 2), owner.custody.occupied());
    try std.testing.expect(owner.custody.reserve() == null);
    try owner.custody.releaseUnused(probe);
    try std.testing.expectEqual(@as(usize, 1), owner.facts().custody_occupied);
    try owner.custody.cleanupComplete(cleanup);
    try std.testing.expectEqual(@as(usize, 0), owner.facts().custody_occupied);
    try std.testing.expect(!owner.facts().dispatch_fenced);
    scratch_used.store(4096, .release);
    try std.testing.expectEqual(@as(u64, 4096), owner.facts().scratch_used_bytes);
    try std.testing.expectEqual(@as(usize, 2), owner.capacity());
}

test "EXR-99 an MCP list ask wakes dispatch only when it asked a server" {
    const server_mcp_settings = @import("server_mcp_settings.zig");
    var docs: server_mcp_settings.Server = .{ .background_after_ms = null };
    try docs.label.set("docs");
    var notes: server_mcp_settings.Server = .{ .background_after_ms = null };
    try notes.label.set("notes");
    var servers = [_]server_mcp_settings.Server{ docs, notes };
    var relist = try server_mcp_relist.Relist.init(std.testing.allocator, &servers, 1);
    defer relist.deinit();
    var scratch_used: std.atomic.Value(u64) = .init(0);
    const Row = struct { relist: bool, only: ?[]const u8, asked: usize };
    for ([_]Row{
        .{ .relist = false, .only = null, .asked = 0 },
        .{ .relist = true, .only = "missing", .asked = 0 },
        .{ .relist = true, .only = "docs", .asked = 1 },
        .{ .relist = true, .only = null, .asked = 2 },
    }) |row| {
        var lifecycle = Lifecycle.init(std.testing.io, undefined, false, null, null);
        var owner: Execution = undefined;
        owner.init(&.{}, if (row.relist) &relist else null, &lifecycle, &scratch_used, null);
        const asks = try owner.askMcpLists(std.testing.allocator, row.only);
        defer std.testing.allocator.free(asks);
        const statuses = try owner.mcpStatuses(std.testing.allocator);
        defer std.testing.allocator.free(statuses);
        try std.testing.expectEqual(row.asked, asks.len);
        try std.testing.expectEqual(row.asked != 0, lifecycle.dispatchWakeIsSet());
        try std.testing.expectEqual(@as(usize, if (row.relist) servers.len else 0), statuses.len);
    }
}
