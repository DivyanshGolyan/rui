const std = @import("std");
const store = @import("store.zig");
const tool_result = @import("tool_result.zig");
const action_attempt = @import("action_attempt.zig");
const Running = @import("mcp/Running.zig");
const reply = @import("mcp/reply.zig");
const result_text = @import("mcp/result_text.zig");
const server_settings = @import("server_mcp_settings.zig");
const Bounded = @import("bounded.zig").Bounded;
const task_poll = @import("mcp_task_poll.zig");

const labels: action_attempt.Labels = .{
    .admission = "MCP task admission",
    .custody = "MCP task custody",
    .stop = "MCP task stop reconciliation",
    .result = "MCP task settlement",
    .failure = "MCP task settlement",
};

const pollDelayMs = task_poll.delayMs;
const expired = task_poll.expired;
const Want = task_poll.Want;

const execution = @import("execution.zig");

const Request = struct {
    running: Running,
    sign_in_generation: ?u64,
    custody: *execution.CustodyPool,
    token: execution.CustodyToken,

    fn destroy(self: *Request, allocator: std.mem.Allocator) void {
        self.running.deinit();
        self.custody.releaseUnused(self.token) catch unreachable;
        allocator.destroy(self);
    }
};

const Held = struct {
    target: ?*server_settings.Server = null,
    binding: store.ActionAttemptBinding,
    task_id: Bounded(reply.max_task_id_bytes),
    ttl_ms: ?u64,
    handed_at_s: u64,
    delay_ms: u64,
    due_ms: u64,
    want: Want,
    request: ?*Request = null,
};

pub const Handed = struct {
    target: ?*server_settings.Server = null,
    binding: store.ActionAttemptBinding,
    task: reply.Task,
};

pub const Tasks = struct {
    held: std.ArrayList(*Held) = .empty,
    loaded: bool = false,

    pub fn any(self: *const Tasks) bool {
        return self.held.items.len != 0;
    }

    pub fn inFlight(self: *const Tasks) bool {
        for (self.held.items) |entry| if (entry.request != null) return true;
        return false;
    }

    pub fn holdsToken(self: *const Tasks, token: execution.CustodyToken) bool {
        for (self.held.items) |entry| if (entry.request) |request| {
            if (std.meta.eql(request.token, token)) return true;
        };
        return false;
    }

    pub fn checkCustody(self: *const Tasks, custody: *execution.CustodyPool) !usize {
        var count: usize = 0;
        for (self.held.items, 0..) |entry, i| if (entry.request) |request| {
            try custody.checkReserved(request.token);
            for (self.held.items[i + 1 ..]) |other| if (other.request) |later| {
                if (std.meta.eql(request.token, later.token)) return error.DuplicateExecutionToken;
            };
            count += 1;
        };
        return count;
    }

    pub fn adopt(self: *Tasks, results: tool_result.Results, handed: Handed) void {
        self.push(results, handed, .poll) catch {
            self.loaded = false;
        };
    }

    pub fn cancel(self: *Tasks, results: tool_result.Results, handed: Handed) void {
        self.push(results, handed, .cancel) catch return;
    }

    fn push(self: *Tasks, results: tool_result.Results, handed: Handed, want: Want) !void {
        var entry: Held = .{
            .target = handed.target,
            .binding = handed.binding,
            .task_id = .{},
            .ttl_ms = handed.task.ttl_ms,
            .handed_at_s = unixMs(results.io) / 1000,
            .delay_ms = pollDelayMs(handed.task.poll_interval_ms),
            .due_ms = 0,
            .want = want,
        };
        try entry.task_id.set(handed.task.id);
        entry.due_ms = if (want == .cancel) 0 else server_settings.nowMs(results.io) +| entry.delay_ms;
        try self.add(results.allocator, entry);
    }

    fn load(self: *Tasks, parts: action_attempt.Parts, results: tool_result.Results, servers: server_settings.Connections) !void {
        var after: u64 = 0;
        var page: [32]store.ServerTask = undefined;
        while (true) {
            const count = try parts.store.readServerTasks(after, &page);
            for (page[0..count]) |found| {
                after = found.binding.action_id;
                if (self.holds(found.binding.action_id)) continue;
                var entry: Held = .{
                    .target = servers.recoverTask(found.server.slice()),
                    .binding = found.binding,
                    .task_id = .{},
                    .ttl_ms = found.ttl_ms,
                    .handed_at_s = found.handed_at,
                    .delay_ms = pollDelayMs(found.poll_interval_ms),
                    .due_ms = 0,
                    .want = .poll,
                };
                try entry.task_id.set(found.task_id.slice());
                try self.add(results.allocator, entry);
            }
            if (count < page.len) return;
        }
    }

    fn add(self: *Tasks, allocator: std.mem.Allocator, entry: Held) !void {
        const owned = try allocator.create(Held);
        errdefer allocator.destroy(owned);
        owned.* = entry;
        try self.held.append(allocator, owned);
        if (entry.target) |server| _ = server.pin();
    }

    fn holds(self: *const Tasks, action_id: u64) bool {
        for (self.held.items) |entry| if (entry.binding.action_id == action_id) return true;
        return false;
    }

    pub fn service(self: *Tasks, parts: action_attempt.Parts, results: tool_result.Results, servers: server_settings.Connections) bool {
        if (!self.loaded) {
            self.load(parts, results, servers) catch |err| {
                parts.lifecycle.fenceDispatch("MCP task recovery", err);
                return false;
            };
            self.loaded = true;
        }
        var progress = false;
        var index = self.held.items.len;
        while (index > 0) {
            index -= 1;
            const entry = self.held.items[index];
            const now = server_settings.nowMs(results.io);
            const next = serviceEntry(entry, parts, results, now);
            if (next == .wait) continue;
            progress = true;
            if (next == .keep) continue;
            if (entry.request) |request| request.destroy(results.allocator);
            if (entry.target) |server| server.release();
            results.allocator.destroy(self.held.swapRemove(index));
        }
        return progress;
    }

    pub fn shutdown(self: *Tasks, results: tool_result.Results) void {
        for (self.held.items) |entry| {
            if (entry.request) |request| request.destroy(results.allocator);
            if (entry.target) |server| server.release();
            results.allocator.destroy(entry);
        }
        self.held.deinit(results.allocator);
        self.* = .{};
    }
};

const Next = enum { wait, keep, drop };

fn settler(parts: action_attempt.Parts, entry: *const Held) action_attempt.Held {
    return .{ .parts = parts, .labels = labels, .binding = entry.binding };
}

fn settleText(parts: action_attempt.Parts, entry: *const Held, body: []const u8) void {
    var held = settler(parts, entry);
    _ = held.settle(.{ .text = .{ .code = .indeterminate, .text = body } });
}

fn serviceEntry(entry: *Held, parts: action_attempt.Parts, results: tool_result.Results, now: u64) Next {
    const elapsed = expired(entry.handed_at_s, entry.ttl_ms, unixMs(results.io));
    if (entry.want == .poll and (elapsed or now >= entry.due_ms)) {
        var held = settler(parts, entry);
        const stopped = switch (held.stopped()) {
            .fenced => return .wait,
            .stopped => true,
            .running => false,
        };
        if (stopped or elapsed) {
            if (entry.request) |request| {
                _ = request.running.step(now, .stop);
                request.destroy(results.allocator);
                entry.request = null;
            }
            if (stopped) return abandon(entry, parts, text.stopped, now);
            settleText(parts, entry, text.expired);
            return .drop;
        }
        if (entry.request != null) entry.due_ms = now +| entry.delay_ms;
    }
    if (entry.request) |request| return step(entry, request, parts, results, now);
    if (now < entry.due_ms) return .wait;
    return begin(entry, parts, results, now);
}

fn begin(entry: *Held, parts: action_attempt.Parts, results: tool_result.Results, now: u64) Next {
    const config = entry.target orelse {
        if (entry.want == .poll) settleText(parts, entry, text.server_gone);
        return .drop;
    };
    var generation: ?u64 = null;
    const target: Running.Target = switch (config.link()) {
        .http => switch (config.httpTarget() orelse return unsent(entry, now)) {
            .ready => |ready| target: {
                generation = ready.generation;
                break :target .{ .http = ready.server };
            },
            else => return unsent(entry, now),
        },
        .connected => |connection| .{ .stdio = connection },
        .probing, .unavailable => return unsent(entry, now),
    };
    parts.custody.growWhenFull() catch return unsent(entry, now);
    const token = parts.custody.reserve() orelse return .wait;
    defer if (entry.request == null) parts.custody.releaseUnused(token) catch unreachable;
    const request = results.allocator.create(Request) catch return unsent(entry, now);
    request.* = .{ .custody = parts.custody, .token = token, .sign_in_generation = generation, .running = undefined };
    request.running.start(results.allocator, .{
        .storage = .{ .io = results.io, .directory = results.retention.scratch_path, .budget = results.retention.sharedBudget(), .action = entry.binding.action_id },
        .target = target,
        .client = server_settings.client,
        .request = .{ .task = .{ .method = if (entry.want == .poll) .get else .cancel, .task_id = entry.task_id.slice() } },
        .id = 1,
        .server_name = config.name(),
        .timeout_ms = config.timeout_ms,
    }, now) catch {
        results.allocator.destroy(request);
        return unsent(entry, now);
    };
    entry.request = request;
    entry.due_ms = now +| entry.delay_ms;
    return .keep;
}

fn abandon(entry: *Held, parts: action_attempt.Parts, body: []const u8, now: u64) Next {
    settleText(parts, entry, body);
    entry.want = .cancel;
    entry.due_ms = now;
    return .keep;
}

fn unsent(entry: *Held, now: u64) Next {
    return if (entry.want == .cancel) .drop else retry(entry, now);
}

fn retry(entry: *Held, now: u64) Next {
    entry.due_ms = now +| entry.delay_ms;
    return .keep;
}

fn step(entry: *Held, request: *Request, parts: action_attempt.Parts, results: tool_result.Results, now: u64) Next {
    const ended = switch (request.running.step(now, .observe)) {
        .waiting => return .wait,
        .progress => return .keep,
        .ended => |ended| ended,
    };
    defer {
        request.destroy(results.allocator);
        entry.request = null;
    }
    const ending: ?result_text.Ending = switch (ended) {
        .answer => |answer| ending: {
            entry.target.?.reportRefusal(request.sign_in_generation, answer.auth_refusal);
            break :ending answer.ended;
        },
        .stopped => null,
    };
    switch (task_poll.after(entry.want, ending, entry.ttl_ms)) {
        .drop => return .drop,
        .retry => return retry(entry, now),
        .advised => |advice| {
            entry.delay_ms = advice.delay_ms;
            entry.ttl_ms = advice.ttl_ms;
            return retry(entry, now);
        },
        .question => return abandon(entry, parts, text.question, now),
        .settle => {},
    }
    settleAnswer(parts, results, entry, ended.answer);
    return .drop;
}

fn settleAnswer(parts: action_attempt.Parts, results: tool_result.Results, entry: *const Held, answer: result_text.Ended) void {
    var held = settler(parts, entry);
    const input = results.allocator.create(store.ActionExecutionInput) catch |err| {
        _ = held.settle(.{ .fence = .{ .phase = "MCP task result", .fault = .{ .capture = err } } });
        return;
    };
    defer results.allocator.destroy(input);
    parts.store.readActionExecutionInput(.mcp, entry.binding, input) catch |err| {
        _ = held.settle(.{ .fence = .{ .phase = "MCP task result", .fault = .{ .store = err } } });
        return;
    };
    const profile = @import("tool_record.zig").Runner.mcp.resultProfile(input.runner.mcp.bash_offered);
    @import("server_mcp_result.zig").complete(results, &held, profile, answer);
}

fn unixMs(io: std.Io) u64 {
    return @intCast(@divTrunc(std.Io.Clock.Timestamp.now(io, .real).raw.nanoseconds, std.time.ns_per_ms));
}

const text = struct {
    const stopped = "Outcome unknown: the call was stopped while the MCP server ran it as a task. Rui asked the server to cancel the task; the call may or may not have run, and it was not retried.";
    const question = @import("mcp_action_text.zig").task_question;
    const expired = "Outcome unknown: the MCP server's task for this call passed its time to live before it reported a result. The call may or may not have run; it was not retried.";
    const server_gone = "Outcome unknown: the MCP server running this call as a task is no longer configured. The call may or may not have run; it was not retried.";
};

test "a held task keeps its address while other tasks join and leave" {
    const allocator = std.testing.allocator;
    const results: tool_result.Results = .{ .allocator = allocator, .io = std.testing.io, .retention = undefined };
    var tasks: Tasks = .{};
    defer tasks.shutdown(results);
    var ids: [40][8]u8 = undefined;
    for (&ids, 0..) |*id, index| {
        const text_id = try std.fmt.bufPrint(id, "t-{d}", .{index});
        tasks.adopt(results, .{ .binding = .{ .session = "abcdef".*, .action_id = index + 1, .parent_operation_id = 1, .turn_id = 1 }, .task = .{ .id = text_id, .status = .working, .ttl_ms = null, .poll_interval_ms = null } });
    }
    const first = tasks.held.items[0];
    const borrowed = first.task_id.slice();
    allocator.destroy(tasks.held.swapRemove(1));
    for (0..20) |index| tasks.adopt(results, .{ .binding = .{ .session = "abcdef".*, .action_id = 100 + index, .parent_operation_id = 1, .turn_id = 1 }, .task = .{ .id = "late", .status = .working, .ttl_ms = null, .poll_interval_ms = null } });
    try std.testing.expectEqual(first, tasks.held.items[0]);
    try std.testing.expectEqual(borrowed.ptr, first.task_id.slice().ptr);
    try std.testing.expectEqualStrings("t-0", borrowed);
    try std.testing.expectEqual(@as(usize, 59), tasks.held.items.len);
}

test "MCP task cancellation shares custody with other work and releases all requests on shutdown" {
    const allocator = std.testing.allocator;
    var transport: @import("mcp/Transport.zig") = undefined;
    try transport.init(allocator, std.testing.io, .{});
    defer transport.deinit();
    var target = try server_settings.Server.testingHttp(&transport, "docs", "http://127.0.0.1:1/mcp", "", 1_000);
    var used: std.atomic.Value(u64) = .init(0);
    var retention = @import("output_retention.zig").Queue.initialize(std.testing.io, "", .{ .used = &used, .limit = 1024 * 1024 }, &.{});
    const results: tool_result.Results = .{ .allocator = allocator, .io = std.testing.io, .retention = &retention };
    const capacity = 18;
    var custody = try execution.CustodyPool.growing(capacity);
    defer custody.deinit();
    try custody.growWhenFull();
    const other = custody.reserve().?;
    const parts: action_attempt.Parts = .{ .custody = &custody, .store = undefined, .lifecycle = undefined, .probes = undefined, .background_after_ms = null };
    var tasks: Tasks = .{ .loaded = true };
    defer tasks.shutdown(results);
    for (0..capacity) |index| tasks.cancel(results, .{ .target = &target, .binding = .{ .session = "abcdef".*, .action_id = index + 1, .parent_operation_id = 1, .turn_id = 1 }, .task = .{ .id = "task", .status = .working, .ttl_ms = null, .poll_interval_ms = null } });
    try std.testing.expect(tasks.service(parts, results, .{}));
    try std.testing.expectEqual(capacity - 1, try tasks.checkCustody(&custody));
    try std.testing.expect(custody.reserve() == null);
    try std.testing.expectEqual(capacity, target.pins);
    tasks.shutdown(results);
    try std.testing.expectEqual(0, target.pins);
    try custody.checkReserved(other);
    try custody.releaseUnused(other);
    try std.testing.expectEqual(0, custody.occupied());
}
