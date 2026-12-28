const std = @import("std");
const action_attempt = @import("action_attempt.zig");
const Manager = @import("mcp_management.zig").Manager;
const host = @import("server_host.zig");
const store = @import("store.zig");

pub const labels: action_attempt.Labels = .{
    .admission = "MCP management admission",
    .custody = "MCP management custody",
    .stop = "MCP management stop",
    .result = "MCP management result",
    .failure = "MCP management settlement",
};

const Result = struct {
    code: store.ActionResolutionCode = .failed,
    text: []const u8,
};

fn execute(manager: anytype, arena: std.mem.Allocator, list: bool, arguments: []const u8) Result {
    const command = if (list) blk: {
        const query = std.json.parseFromSliceLeaky(struct { name: ?[]const u8 = null }, arena, arguments, .{}) catch return .{ .text = "Give only an optional MCP server name." };
        const name = query.name orelse break :blk "{\"operation\":\"list\"}";
        if (name.len == 0) return .{ .text = "Give a nonempty MCP server name." };
        break :blk std.json.Stringify.valueAlloc(arena, .{ .operation = "get", .name = name }, .{}) catch return .{ .text = "Could not prepare the MCP server query." };
    } else arguments;
    const reply = manager.execute(arena, command) catch |err| return .{ .text = std.fmt.allocPrint(arena, "MCP management failed ({s}). Check the server status before retrying.", .{@errorName(err)}) catch "MCP management failed." };
    const status = std.json.parseFromSliceLeaky(struct { @"error": ?[]const u8 = null }, arena, reply, .{ .ignore_unknown_fields = true }) catch return .{ .text = "Could not read the Host reply. Check the server status before retrying." };
    return .{ .code = if (status.@"error" != null) .failed else .succeeded, .text = reply };
}

pub const Worker = struct {
    lifecycle: *host.Lifecycle,
    manager: *Manager,
    arena: std.heap.ArenaAllocator,
    list: bool,
    arguments: []const u8,
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = .init(false),
    result: Result = undefined,

    pub fn create(allocator: std.mem.Allocator, manager: *Manager, lifecycle: *host.Lifecycle, list: bool, arguments: []const u8) !*Worker {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        errdefer arena.deinit();
        const owned = try arena.allocator().dupe(u8, arguments);
        const worker = try allocator.create(Worker);
        worker.* = .{ .manager = manager, .lifecycle = lifecycle, .arena = arena, .list = list, .arguments = owned };
        return worker;
    }

    pub fn start(self: *Worker) !void {
        self.thread = try @import("signal_stack.zig").spawn(.{}, work, .{self});
    }

    fn work(self: *Worker) void {
        self.result = execute(self.manager, self.arena.allocator(), self.list, self.arguments);
        self.done.store(true, .release);
        self.lifecycle.wakeDispatch();
    }

    pub fn ready(self: *Worker) ?action_attempt.Resolution {
        if (!self.done.load(.acquire)) return null;
        return .{ .text = .{ .code = self.result.code, .text = self.result.text } };
    }

    pub fn release(self: *Worker) void {
        if (self.thread) |thread| thread.join();
        const allocator = self.arena.child_allocator;
        self.arena.deinit();
        allocator.destroy(self);
    }
};

test "MCP server listing cannot dispatch a mutation and configuration returns Host failures" {
    const Fake = struct {
        command: []const u8 = "",
        reply: []const u8 = "{\"servers\":[]}",
        fn execute(self: *@This(), _: std.mem.Allocator, command: []const u8) ![]const u8 {
            self.command = command;
            return self.reply;
        }
    };
    var manager: Fake = .{};
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const remove = "{\"operation\":\"remove\",\"name\":\"docs\"}";
    try std.testing.expectEqual(.failed, execute(&manager, alloc, true, remove).code);
    try std.testing.expectEqualStrings("", manager.command);
    try std.testing.expectEqual(.succeeded, execute(&manager, alloc, true, "{}").code);
    try std.testing.expectEqualStrings("{\"operation\":\"list\"}", manager.command);
    try std.testing.expectEqual(.succeeded, execute(&manager, alloc, true, "{\"name\":\"docs\"}").code);
    try std.testing.expectEqualStrings("{\"operation\":\"get\",\"name\":\"docs\"}", manager.command);
    manager.reply = "{\"servers\":[],\"error\":\"unknown server\"}";
    const failure = execute(&manager, alloc, false, remove);
    try std.testing.expectEqualStrings(remove, manager.command);
    try std.testing.expectEqual(.failed, failure.code);
    try std.testing.expectEqualStrings(manager.reply, failure.text);
}

test "MCP server actions list without approval, require ask for changes and recover without replay" {
    const testing = store.testing;
    const protocol = @import("protocol.zig");
    const execution = @import("execution.zig");
    const mcp = @import("server_mcp.zig");
    const Relist = @import("server_mcp_relist.zig").Relist;
    const CoreTool = @import("tool_record.zig").CoreTool;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const reply = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"" ++ protocol.mcp_manage.reply_type ++ "\",\"servers\":[]}";
    for ([_][]const u8{ "ask", "bypass" }) |mode| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: store.Store = undefined;
        try testing.testingSqliteStore(&storage, &tmp, io);
        defer storage.close() catch unreachable;
        var root_buffer: [protocol.max_workspace_bytes]u8 = undefined;
        const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
        var config = try testing.completeConfiguration("mcp-config", "", root, "model-a");
        config.configuration.tools = try .of(&.{ "configure_mcp_server", "list_mcp_servers" });
        config.configuration.permission_mode.state = .value;
        try config.configuration.permission_mode.value.set(mode);
        const session = (try storage.configure(&config, .{})).accepted.session;
        try testing.submitTestMessage(&storage, &tmp, "mcp-input", "mcp-message", session.slice(), "List and reload servers.");
        const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        try store.settleCallsForTesting(&storage, &tmp, model, "mcp-calls", &.{
            .{ .item_id = "list", .name = "list_mcp_servers", .encoded_call_id = "list", .decoded_call_id = "list", .encoded_arguments = "{}", .decoded_arguments = "{}" },
            .{ .item_id = "reload", .name = "configure_mcp_server", .encoded_call_id = "reload", .decoded_call_id = "reload", .encoded_arguments = "{\\\"operation\\\":\\\"reload\\\"}", .decoded_arguments = "{\"operation\":\"reload\"}" },
        });
        const ask = std.mem.eql(u8, mode, "ask");
        const report = try store.testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, .current);
        defer allocator.free(report);
        try std.testing.expect(std.mem.indexOf(u8, report, "\"tool\":\"list_mcp_servers\",\"permission_revision\":\"1\",\"authorization\":\"core\"") != null);
        const auth = "\"tool\":\"configure_mcp_server\",\"permission_revision\":\"1\",\"authorization\":";
        try std.testing.expect(std.mem.indexOf(u8, report, if (ask) auth ++ "\"pending\"" else auth ++ "\"bypass\"") != null);
        var records: [1]execution.CustodyRecord = @splat(.{});
        var custody: execution.CustodyPool = .initialize(&records);
        var lifecycle: host.Lifecycle = .init(io, undefined, false, null, storage.launchGate());
        var probes: host.Probes = .{};
        const parts: action_attempt.Parts = .{ .store = &storage, .lifecycle = &lifecycle, .probes = &probes, .custody = &custody, .background_after_ms = null };
        const results: @import("tool_result.zig").Results = .{ .allocator = allocator, .io = io, .retention = undefined };
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        var env: std.process.Environ.Map = .init(allocator);
        defer env.deinit();
        const process: std.process.Init = .{ .minimal = .{ .args = .{ .vector = &.{} }, .environ = .empty }, .arena = &arena, .gpa = allocator, .io = io, .environ_map = &env, .preopens = .empty };
        var relist = try Relist.init(allocator, &.{}, 1);
        defer relist.deinit();
        const manager = (try Manager.start(process, root, false, &.{}, &relist, &lifecycle, null)).?;
        defer Manager.stop(manager);
        const capacity = execution.DispatchCapacity.fromFree(1, false);
        for ([_]CoreTool{ .list_mcp_servers, .configure_mcp_server }) |tool| {
            const reload = tool == .configure_mcp_server;
            if (reload and ask) {
                try std.testing.expect((try storage.nextCoreWork(capacity)) == null);
                var allow: protocol.PermissionDecisionCommand = .{ .session = session, .action_id = try testing.queryU64(&storage, "SELECT action_id FROM action_operation WHERE authorized=0", .{}), .decision = .allow_once };
                try allow.key.set("allow-reload");
                try std.testing.expect(storage.decidePermission(&allow, .{}) == .accepted);
            }
            const input = (try storage.nextCoreWork(capacity)).?.action;
            try std.testing.expectEqual(tool, input.tool);
            const interrupted = reload and !ask;
            var home: mcp.Home = .{};
            {
                const arguments = try arena.allocator().alloc(u8, @intCast(input.arguments.reference.length));
                try storage.readCoreArguments(&input, arguments);
                const drive = try mcp.TestDrive.attach(&home, parts, results, .{}, session.slice());
                defer drive.deinit();
                try home.manage(parts, results, manager, &input, arguments);
                @memset(arguments, 0);
                _ = try drive.wait(.hosted_check);
                try std.testing.expect(home.busy() and home.contains(input.binding.action_id));
                try std.testing.expectEqual(1, try home.calls.checkCustody(&custody));
                if (interrupted) {
                    _ = lifecycle.advance(.stopping);
                } else {
                    _ = try drive.wait(.action);
                    try std.testing.expect(!home.busy());
                    try std.testing.expectEqual(0, custody.occupied());
                }
            }
            if (interrupted) {
                try std.testing.expect(!home.busy());
                try std.testing.expectEqual(0, custody.occupied());
                try std.testing.expect(try storage.recoverOneUncertainAction(.empty()));
                try std.testing.expect((try storage.nextCoreWork(capacity)) == null);
                try std.testing.expectEqual(@as(u64, 1), try testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code='indeterminate'", .{input.binding.action_id}));
                continue;
            }
            var read: @import("action_read.zig").Read = undefined;
            try storage.readAction(&.{ .session = session, .action_id = input.binding.action_id }, &read);
            try std.testing.expectEqualStrings("succeeded", read.status.resolved.resolution.code.slice());
            try std.testing.expectEqualStrings(reply, read.status.resolved.window.text.slice());
        }
    }
}
