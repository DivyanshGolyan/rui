const std = @import("std");
const action_attempt = @import("action_attempt.zig");
const Admission = @import("execution_turn.zig").Admission;
pub const Calls = CallsFor(@import("mcp_management.zig").Manager);
const store = @import("store.zig");
const settings = @import("host_settings.zig");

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

fn CallsFor(comptime Manager: type) type {
    return struct {
        const Self = @This();
        pub const Worker = struct {
            lifecycle: *@import("server_host.zig").Lifecycle,
            manager: *Manager,
            arena: std.heap.ArenaAllocator,
            list: bool,
            arguments: []u8,
            thread: ?std.Thread = null,
            done: std.atomic.Value(bool) = .init(false),
            result: Result = .{ .text = "Unable to start the MCP management worker." },

            pub fn start(self: *Worker) !void {
                self.thread = try @import("signal_stack.zig").spawn(.{}, work, .{self});
            }

            fn work(self: *Worker) void {
                self.result = execute(self.manager, self.arena.allocator(), self.list, self.arguments);
                self.done.store(true, .release);
                self.lifecycle.wakeDispatch();
            }

            pub fn release(self: *Worker) void {
                if (self.thread) |thread| thread.join();
                const allocator = self.arena.child_allocator;
                self.arena.deinit();
                allocator.destroy(self);
            }
            pub fn ready(self: *Worker) ?action_attempt.Resolution {
                if (!self.done.load(.acquire)) return null;
                return .{ .text = .{ .code = self.result.code, .text = self.result.text } };
            }
            pub fn create(allocator: std.mem.Allocator, manager: *Manager, parts: action_attempt.Parts, list: bool, len: usize) !*Worker {
                const worker = try allocator.create(Worker);
                worker.* = .{ .manager = manager, .lifecycle = parts.lifecycle, .arena = .init(allocator), .list = list, .arguments = &.{} };
                errdefer worker.release();
                worker.arguments = try worker.arena.allocator().alloc(u8, len);
                return worker;
            }
        };
        const Job = struct {
            next: ?*Job,
            attempt: action_attempt.Attempt,
            worker: *Worker,
            fn finish(self: *Job) void {
                const worker = self.worker;
                if (worker.thread) |thread| thread.join();
                worker.thread = null;
                _ = self.attempt.settle(.{ .text = .{ .code = worker.result.code, .text = worker.result.text } });
                const closing = self.attempt.close();
                worker.release();
                closing.finish();
            }
        };

        first: ?*Job = null,

        pub fn any(self: Self) bool {
            return self.first != null;
        }

        pub fn contains(self: Self, id: u64) bool {
            var current = self.first;
            while (current) |job| : (current = job.next) if (job.attempt.binding.action_id == id) return true;
            return false;
        }

        pub fn service(self: *Self, shutdown: bool) bool {
            var progress = false;
            var current = &self.first;
            while (current.*) |job| {
                if (shutdown or job.worker.ready() != null) {
                    current.* = job.next;
                    job.finish();
                    progress = true;
                } else current = &job.next;
            }
            return progress;
        }

        pub fn admit(self: *Self, parts: action_attempt.Parts, allocator: std.mem.Allocator, io: std.Io, manager: ?*Manager, input: *const store.CoreActionInput) Admission {
            const call: store.ReadyAction = .{ .session = input.binding.session, .action_id = input.binding.action_id, .runner = .core };
            const service_manager = manager orelse return refuse(parts, call, "MCP management is unavailable on this Host.");
            if (input.arguments.reference.length > settings.max_document_bytes) return refuse(parts, call, "MCP arguments exceed the settings document size limit.");
            const worker = Worker.create(allocator, service_manager, parts, input.tool == .list_mcp_servers, @intCast(input.arguments.reference.length)) catch return .retry_later;
            var owned = true;
            defer if (owned) worker.release();
            const job = worker.arena.allocator().create(Job) catch return .retry_later;
            job.* = .{ .next = self.first, .attempt = undefined, .worker = worker };
            parts.store.readCoreArguments(input, worker.arguments) catch |err| {
                parts.lifecycle.storeFailure(parts.store, labels.failure, err);
                return .retry_later;
            };
            job.attempt = switch (action_attempt.admit(parts, call, 300_000, labels)) {
                .attempt => |attempt| attempt,
                .declined => |declined| return declined.answer(.hosted_call),
            };
            owned = false;
            job.attempt.background_after_ms = null;
            switch (job.attempt.launch(.effect, .now(io, .awake), worker, Worker.start)) {
                .started => self.first = job,
                .authority, .handoff => if (worker.thread != null) {
                    self.first = job;
                } else job.finish(),
            }
            return .admitted;
        }

        fn refuse(parts: action_attempt.Parts, call: store.ReadyAction, text: []const u8) Admission {
            parts.store.resolveAction(call, .spawn_failed, text, parts.probes.storeFaults(.action_result)) catch |err| {
                parts.lifecycle.storeFailure(parts.store, labels.failure, err);
                return .retry_later;
            };
            return .admitted;
        }
    };
}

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
    const host = @import("server_host.zig");
    const Fake = struct {
        const reply = "{\"servers\":[]}";
        fn execute(_: *@This(), _: std.mem.Allocator, command: []const u8) ![]const u8 {
            if (std.mem.eql(u8, command, "{\"operation\":\"list\"}") or std.mem.eql(u8, command, "{\"operation\":\"reload\"}")) return reply;
            return error.UnexpectedCommand;
        }
    };
    for ([_][]const u8{ "ask", "bypass" }) |mode| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: store.Store = undefined;
        try testing.testingSqliteStore(&storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        var root_buffer: [protocol.max_workspace_bytes]u8 = undefined;
        const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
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
        defer std.testing.allocator.free(report);
        try std.testing.expect(std.mem.indexOf(u8, report, "\"tool\":\"list_mcp_servers\",\"permission_revision\":\"1\",\"authorization\":\"core\"") != null);
        const auth = "\"tool\":\"configure_mcp_server\",\"permission_revision\":\"1\",\"authorization\":";
        try std.testing.expect(std.mem.indexOf(u8, report, if (ask) auth ++ "\"pending\"" else auth ++ "\"bypass\"") != null);
        var records: [1]execution.CustodyRecord = @splat(.{});
        var custody: execution.CustodyPool = .initialize(&records);
        var lifecycle: host.Lifecycle = .init(std.testing.io, undefined, false, null, null);
        var probes: host.Probes = .{};
        const parts: action_attempt.Parts = .{ .store = &storage, .lifecycle = &lifecycle, .probes = &probes, .custody = &custody, .background_after_ms = null };
        var manager: Fake = .{};
        var calls: CallsFor(Fake) = .{};
        defer _ = calls.service(true);
        const capacity = execution.DispatchCapacity.fromFree(1, false);
        for ([_]bool{ true, false }) |list| {
            if (!list and ask) {
                try std.testing.expect((try storage.nextCoreWork(capacity)) == null);
                var allow: protocol.PermissionDecisionCommand = .{ .session = session, .action_id = try testing.queryU64(&storage, "SELECT action_id FROM action_operation WHERE authorized=0", .{}), .decision = .allow_once };
                try allow.key.set("allow-reload");
                try std.testing.expect(storage.decidePermission(&allow, .{}) == .accepted);
            }
            const input = (try storage.nextCoreWork(capacity)).?.action;
            try std.testing.expectEqual(list, input.tool == .list_mcp_servers);
            if (!list and !ask) {
                _ = (try storage.admitActionAttempt(.{ .session = input.binding.session, .action_id = input.binding.action_id, .runner = .core }, 300_000, .{})).?;
                try std.testing.expect(try storage.recoverOneUncertainAction(.empty()));
                try std.testing.expect((try storage.nextCoreWork(capacity)) == null);
                try std.testing.expectEqual(@as(u64, 1), try testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE resolution_code='indeterminate'", .{}));
                continue;
            }
            try std.testing.expectEqual(Admission.admitted, calls.admit(parts, std.testing.allocator, std.testing.io, &manager, &input));
            try std.testing.expect(calls.contains(input.binding.action_id));
            try std.testing.expect(calls.service(true));
            try std.testing.expectEqual(@as(usize, 0), custody.occupied());
            var read: @import("action_read.zig").Read = undefined;
            try storage.readAction(&.{ .session = session, .action_id = input.binding.action_id }, &read);
            try std.testing.expectEqualStrings("succeeded", read.status.resolved.resolution.code.slice());
            try std.testing.expectEqualStrings(Fake.reply, read.status.resolved.window.text.slice());
        }
    }
}
