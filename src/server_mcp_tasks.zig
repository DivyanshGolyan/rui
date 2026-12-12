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

const Held = struct {
    target: ?*server_settings.Server = null,
    binding: store.ActionAttemptBinding,
    task_id: Bounded(reply.max_task_id_bytes),
    ttl_ms: ?u64,
    handed_at_s: u64,
    delay_ms: u64,
    due_ms: u64,
    want: Want,
    running: ?*Running = null,
};

pub const Handed = struct {
    target: ?*server_settings.Server = null,
    binding: store.ActionAttemptBinding,
    task: reply.Task,
};

pub const max_running = 16;

pub const Tasks = struct {
    held: std.ArrayList(*Held) = .empty,
    loaded: bool = false,

    pub fn any(self: *const Tasks) bool {
        return self.held.items.len != 0;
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
        var running_count: usize = 0;
        for (self.held.items) |entry| running_count += @intFromBool(entry.running != null);
        var index = self.held.items.len;
        while (index > 0) {
            index -= 1;
            const entry = self.held.items[index];
            const now = server_settings.nowMs(results.io);
            const next = if (entry.running) |running| step(entry, running, parts, results, now) else start: {
                if (now < entry.due_ms or running_count == max_running) continue;
                const outcome = begin(entry, parts, results, now);
                running_count += @intFromBool(entry.running != null);
                break :start outcome;
            };
            if (next == .wait) continue;
            progress = true;
            if (next == .keep) continue;
            if (entry.running) |running| {
                running.deinit();
                results.allocator.destroy(running);
            }
            if (entry.target) |server| server.release();
            results.allocator.destroy(self.held.swapRemove(index));
        }
        return progress;
    }

    pub fn shutdown(self: *Tasks, results: tool_result.Results) void {
        for (self.held.items) |entry| {
            if (entry.running) |running| {
                running.deinit();
                results.allocator.destroy(running);
            }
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

fn begin(entry: *Held, parts: action_attempt.Parts, results: tool_result.Results, now: u64) Next {
    if (entry.want == .poll) {
        var held = settler(parts, entry);
        switch (held.stopped()) {
            .fenced => return .wait,
            .stopped => return abandon(entry, parts, text.stopped, now),
            .running => if (expired(entry.handed_at_s, entry.ttl_ms, unixMs(results.io))) {
                settleText(parts, entry, text.expired);
                return .drop;
            },
        }
    }
    const config = entry.target orelse {
        if (entry.want == .poll) settleText(parts, entry, text.server_gone);
        return .drop;
    };
    const target: Running.Target = switch (config.link()) {
        .http => .{ .http = config.sendable() orelse return unsent(entry, now) },
        .connected => |connection| .{ .stdio = connection },
        .probing, .unavailable => return unsent(entry, now),
    };
    const running = results.allocator.create(Running) catch return unsent(entry, now);
    running.start(results.allocator, .{
        .target = target,
        .client = server_settings.client,
        .request = .{ .task = .{ .method = if (entry.want == .poll) .get else .cancel, .task_id = entry.task_id.slice() } },
        .id = 1,
        .server_name = config.name(),
        .timeout_ms = config.timeout_ms,
    }, now) catch {
        results.allocator.destroy(running);
        return unsent(entry, now);
    };
    entry.running = running;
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

fn step(entry: *Held, running: *Running, parts: action_attempt.Parts, results: tool_result.Results, now: u64) Next {
    const ended = switch (running.step(now, .observe)) {
        .waiting => return .wait,
        .progress => return .keep,
        .ended => |ended| ended,
    };
    defer {
        running.deinit();
        results.allocator.destroy(running);
        entry.running = null;
    }
    const ending: ?result_text.Ending = switch (ended) {
        .answer => |answer| answer.ended,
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
        tasks.adopt(results, .{ .binding = .{ .action_id = index + 1, .parent_operation_id = 1, .turn_id = 1 }, .task = .{ .id = text_id, .status = .working, .ttl_ms = null, .poll_interval_ms = null } });
    }
    const first = tasks.held.items[0];
    const borrowed = first.task_id.slice();
    allocator.destroy(tasks.held.swapRemove(1));
    for (0..20) |index| tasks.adopt(results, .{ .binding = .{ .action_id = 100 + index, .parent_operation_id = 1, .turn_id = 1 }, .task = .{ .id = "late", .status = .working, .ttl_ms = null, .poll_interval_ms = null } });
    try std.testing.expectEqual(first, tasks.held.items[0]);
    try std.testing.expectEqual(borrowed.ptr, first.task_id.slice().ptr);
    try std.testing.expectEqualStrings("t-0", borrowed);
    try std.testing.expectEqual(@as(usize, 59), tasks.held.items.len);
}
