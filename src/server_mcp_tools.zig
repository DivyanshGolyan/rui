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

pub const Input = struct {
    manager: *Manager,
    list: bool,
    arguments: []const u8,
};

pub const Worker = struct {
    attempt: action_attempt.Attempt = undefined,
    manager: *Manager,
    arena: std.heap.ArenaAllocator,
    list: bool,
    arguments: []const u8,
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = .init(false),
    result: Result = undefined,

    pub fn init(allocator: std.mem.Allocator, input: Input) !Worker {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        errdefer arena.deinit();
        const arguments = try arena.allocator().dupe(u8, input.arguments);
        return .{ .manager = input.manager, .list = input.list, .arguments = arguments, .arena = arena };
    }

    pub const stopped = @import("server_mcp_result.zig").stopResolution(false);

    pub fn launch(self: *Worker, io: std.Io, ticket: store.Ticket) !?action_attempt.Resolution {
        switch (self.attempt.launchDurable(.effect, .now(io, .awake), ticket, self, start)) {
            .started => return null,
            .authority, .handoff => |err| switch (err) {
                error.SupersededByControl => return stopped,
                error.McpWorkerStartFailed => return .{ .text = .{ .code = .failed, .text = "Unable to start the MCP management worker." } },
                else => return err,
            },
        }
    }

    fn start(self: *Worker) !void {
        self.thread = @import("signal_stack.zig").spawn(.{}, work, .{self}) catch return error.McpWorkerStartFailed;
    }

    fn work(self: *Worker) void {
        self.result = execute(self.manager, self.arena.allocator(), self.list, self.arguments);
        self.done.store(true, .release);
        self.attempt.parts.lifecycle.wakeDispatch();
    }

    pub fn ready(self: *Worker) ?action_attempt.Resolution {
        if (!self.done.load(.acquire)) return null;
        return .{ .text = .{ .code = self.result.code, .text = self.result.text } };
    }

    pub fn destroy(self: *Worker, results: @import("tool_result.zig").Results) void {
        const closing = self.attempt.close();
        if (self.thread) |thread| thread.join();
        self.arena.deinit();
        results.allocator.destroy(self);
        closing.finish();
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
    const Local = @import("server_hosted_actions.zig").Local;
    const Relist = @import("server_mcp_relist.zig").Relist;
    const CoreTool = @import("tool_record.zig").CoreTool;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const reply = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"" ++ protocol.mcp_manage.reply_type ++ "\",\"servers\":[]}";
    for ([_]enum { ask, ask_interrupted, bypass, unavailable }{ .ask, .ask_interrupted, .bypass, .unavailable }) |scenario| {
        const ask = scenario == .ask or scenario == .ask_interrupted;
        const mode = if (ask) "ask" else "bypass";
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
        const report = try store.testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, .current);
        defer allocator.free(report);
        try std.testing.expect(std.mem.indexOf(u8, report, "\"tool\":\"list_mcp_servers\",\"permission_revision\":\"1\",\"authorization\":\"core\"") != null);
        const auth = "\"tool\":\"configure_mcp_server\",\"permission_revision\":\"1\",\"authorization\":";
        try std.testing.expect(std.mem.indexOf(u8, report, if (ask) auth ++ "\"pending\"" else auth ++ "\"bypass\"") != null);
        var records: [1]execution.CustodyRecord = @splat(.{});
        var custody: execution.CustodyPool = .initialize(&records);
        var lifecycle: host.Lifecycle = .init(io, undefined, false, null, storage.launchGate());
        var probes: host.Probes = .{};
        const parts: action_attempt.Parts = .{ .store = &storage, .lifecycle = &lifecycle, .probes = &probes, .custody = &custody, .background_after_ms = 30_000 };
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
            const interrupted = reload and (scenario == .bypass or scenario == .ask_interrupted);
            var home: Local = .{};
            run_action: {
                const arguments = try arena.allocator().alloc(u8, @intCast(input.arguments.reference.length));
                try storage.readCoreArguments(&input, arguments);
                const unit = try allocator.create(store.LaneUnit);
                defer allocator.destroy(unit);
                unit.init(storage.bindToRef(session.slice()));
                unit.attach(lifecycle.dispatchSender());
                defer unit.detach();
                defer home.shutdown(parts, results);
                errdefer _ = lifecycle.advance(.stopping);
                defer unit.stop();
                if (scenario == .unavailable) {
                    try home.manage(parts, results, unit, null, &input, arguments);
                    try std.testing.expectEqual(0, custody.occupied());
                    unit.settleForTesting();
                    try unit.completion().mcp_refuse;
                    try std.testing.expect(!storage.isFenced());
                    break :run_action;
                }
                try home.manage(parts, results, unit, manager, &input, arguments);
                @memset(arguments, 0);
                const Driver = struct {
                    local: *Local,
                    lane: *store.LaneUnit,
                    attempts: action_attempt.Parts,
                    output: @import("tool_result.zig").Results,
                    target: std.meta.Tag(store.LaneUnit.Result),

                    fn step(self: *@This()) !bool {
                        if (self.lane.idle()) _ = try self.local.start(self.lane, self.attempts, self.output, .now(io, .awake));
                        if (self.lane.idle() or !self.lane.advance()) return false;
                        const completed = self.lane.completion();
                        if (completed == .handoff) {
                            try completed.handoff;
                            return false;
                        }
                        try self.local.finish(self.lane, &completed, self.attempts, self.output, &.{}, false);
                        return completed == self.target;
                    }
                };
                const poll = @import("test_poll");
                var drive: Driver = .{ .local = &home, .lane = unit, .attempts = parts, .output = results, .target = .hosted_check };
                try poll.waitUntil(io, poll.after(io, .fromSeconds(10)), &drive, Driver.step);
                try std.testing.expect(home.contains(input.binding.action_id));
                try std.testing.expectEqual(1, custody.occupied());
                try std.testing.expect(custody.nextBackgroundDue(poll.after(io, .fromSeconds(31))) == null);
                if (interrupted) {
                    _ = lifecycle.advance(.stopping);
                    if (!unit.idle()) {
                        unit.settleForTesting();
                        try unit.completion().handoff;
                    }
                } else {
                    drive.target = .action;
                    try poll.waitUntil(io, poll.after(io, .fromSeconds(10)), &drive, Driver.step);
                    try std.testing.expect(!home.any());
                    try std.testing.expectEqual(0, custody.occupied());
                }
            }
            if (interrupted) {
                try std.testing.expect(!home.any());
                try std.testing.expectEqual(0, custody.occupied());
                try testing.recoverOnRestart(&storage);
                try std.testing.expect((try storage.nextCoreWork(capacity)) == null);
            }
            var read: @import("action_read.zig").Read = undefined;
            try storage.readAction(&.{ .session = session, .action_id = input.binding.action_id }, &read);
            if (scenario == .unavailable) {
                try std.testing.expectEqualStrings("spawn_failed", read.status.resolved.resolution.code.slice());
                try std.testing.expectEqualStrings("MCP management is unavailable on this Host.", read.status.resolved.window.text.slice());
                break;
            }
            try std.testing.expectEqualStrings(if (interrupted) "indeterminate" else "succeeded", read.status.resolved.resolution.code.slice());
            try std.testing.expectEqualStrings(if (interrupted) "The Host stopped during an MCP server operation. It was not repeated. Check the server status before retrying." else reply, read.status.resolved.window.text.slice());
        }
    }
}

fn pendingManagement(ending: enum { shutdown, cancel }) !void {
    const testing = store.testing;
    const execution = @import("execution.zig");
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store.Store = undefined;
    try testing.testingSqliteStore(&storage, &tmp, io);
    defer storage.close() catch unreachable;
    var root_buffer: [@import("protocol.zig").max_workspace_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    inline for (.{ "first", "second" }) |key| {
        var config = try testing.completeConfiguration(key, "", root, "model-a");
        config.configuration.tools = try .of(&.{"list_mcp_servers"});
        const session = (try storage.configure(&config, .{})).accepted.session;
        try testing.submitTestMessage(&storage, &tmp, key ++ "-input", key ++ "-message", session.slice(), "List servers.");
        const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        try store.settleCallsForTesting(&storage, &tmp, model, key ++ "-calls", &.{
            .{ .item_id = "list", .name = "list_mcp_servers", .encoded_call_id = "list", .decoded_call_id = "list", .encoded_arguments = "{}", .decoded_arguments = "{}" },
        });
    }
    var records: [2]execution.CustodyRecord = @splat(.{});
    var custody: execution.CustodyPool = .initialize(&records);
    var lifecycle: host.Lifecycle = .init(io, undefined, false, null, storage.launchGate());
    var probes: host.Probes = .{};
    const parts: action_attempt.Parts = .{ .store = &storage, .lifecycle = &lifecycle, .probes = &probes, .custody = &custody, .background_after_ms = 30_000 };
    var accounting: std.testing.FailingAllocator = .init(allocator, .{});
    const results: @import("tool_result.zig").Results = .{ .allocator = accounting.allocator(), .io = io, .retention = undefined };
    var bindings: [records.len]store.ActionAttemptBinding = undefined;
    var home: @import("server_hosted_actions.zig").Local = .{};
    {
        const unit = try allocator.create(store.LaneUnit);
        defer allocator.destroy(unit);
        unit.init(&storage.lanes()[0]);
        unit.attach(lifecycle.dispatchSender());
        defer unit.detach();
        defer {
            unit.stop();
            _ = lifecycle.advance(.stopping);
            home.shutdown(parts, results);
        }
        var manager: Manager = undefined;
        for (&bindings) |*binding| {
            const input = (try testing.pickHomeTool(unit)).?.action;
            binding.* = input.binding;
            try home.manage(parts, results, unit, &manager, &input, "{}");
            unit.settleForTesting();
            const completed = unit.completion();
            try home.finish(unit, &completed, parts, results, &.{}, false);
            try std.testing.expect(home.contains(binding.action_id));
        }
        try std.testing.expectEqual(bindings.len, custody.occupied());
        switch (ending) {
            .shutdown => try std.testing.expect(accounting.allocated_bytes - accounting.freed_bytes < 32 * 1024),
            .cancel => {
                for (bindings) |binding| try std.testing.expectEqual(.settling, try home.revoke(parts, results, binding, true));
                for (bindings) |_| {
                    try std.testing.expect(try home.start(unit, parts, results, .now(io, .awake)));
                    unit.settleForTesting();
                    const completed = unit.completion();
                    try home.finish(unit, &completed, parts, results, &.{}, false);
                }
                try std.testing.expect(!home.any());
            },
        }
    }
    try std.testing.expectEqual(0, custody.occupied());
    try std.testing.expectEqual(accounting.allocated_bytes, accounting.freed_bytes);
    if (ending == .cancel) for (bindings) |binding| {
        var read: @import("action_read.zig").Read = undefined;
        try storage.readAction(&.{ .session = try .from(&binding.session), .action_id = binding.action_id }, &read);
        try std.testing.expectEqualStrings("cancelled", read.status.resolved.resolution.code.slice());
        try std.testing.expectEqualStrings(@import("mcp_action_text.zig").stop_not_sent, read.status.resolved.window.text.slice());
        try testing.expectActionEvidence(&storage, &binding.session, binding.action_id, .attempted, .{ .primary = .{ .cause = .interrupted, .effect = .excluded } });
    };
}

test "pending management calls share less than one argument buffer and release custody on shutdown" {
    try pendingManagement(.shutdown);
}

test "pending management calls cancelled before launch report that no request was sent" {
    try pendingManagement(.cancel);
}
