//! Calls an MCP server holds as tasks (#1911). The Store records each handle
//! (its Action's `task_*` columns); this list polls them on the execution loop until each
//! settles once through the one MCP result route.
const std = @import("std");
const store = @import("store.zig");
const tool_result = @import("tool_result.zig");
const action_attempt = @import("action_attempt.zig");
const Running = @import("mcp/Running.zig");
const reply = @import("mcp/reply.zig");
const result_text = @import("mcp/result_text.zig");
const server_settings = @import("server_mcp_settings.zig");
const Bounded = @import("bounded.zig").Bounded;

pub const min_poll_ms = 1_000;
pub const max_poll_ms = 60_000;
pub const default_poll_ms = 5_000;

const labels: action_attempt.Labels = .{
    .admission = "MCP task admission",
    .custody = "MCP task custody",
    .stop = "MCP task stop reconciliation",
    .result = "MCP task settlement",
    .failure = "MCP task settlement",
};

/// How long to wait before asking again: the server's advice, kept between a floor and a cap.
pub fn pollDelayMs(advised: ?u64) u64 {
    return std.math.clamp(advised orelse default_poll_ms, min_poll_ms, max_poll_ms);
}

/// Whether the server's time to live for the task has passed. `handed_at_s` is the
/// Host's second when the Store recorded the handle; a null ttl never passes.
pub fn expired(handed_at_s: u64, ttl_ms: ?u64, now_unix_ms: u64) bool {
    const ttl = ttl_ms orelse return false;
    return now_unix_ms >= (handed_at_s *| 1000) +| ttl;
}

const Want = enum { poll, cancel };

const Held = struct {
    binding: store.ActionAttemptBinding,
    server: Bounded(@import("tool_record.zig").max_server_bytes),
    task_id: Bounded(reply.max_task_id_bytes),
    ttl_ms: ?u64,
    handed_at_s: u64,
    delay_ms: u64,
    due_ms: u64,
    want: Want,
    running: ?*Running = null,
};

pub const Handed = struct {
    binding: store.ActionAttemptBinding,
    server: []const u8,
    task: reply.Task,
};

pub const Tasks = struct {
    /// Each entry has its own allocation: a running request borrows its task id.
    held: std.ArrayList(*Held) = .empty,
    loaded: bool = false,

    pub fn any(self: *const Tasks) bool {
        return self.held.items.len != 0;
    }

    /// A call the server just took as a task; the Store already holds its handle, so an
    /// entry this list cannot keep is read back from the Store on the next pass.
    pub fn adopt(self: *Tasks, results: tool_result.Results, handed: Handed) void {
        self.push(results, handed, .poll) catch {
            self.loaded = false;
        };
    }

    /// A call already settled after its task started: send one best-effort `tasks/cancel`.
    pub fn cancel(self: *Tasks, results: tool_result.Results, handed: Handed) void {
        self.push(results, handed, .cancel) catch return;
    }

    fn push(self: *Tasks, results: tool_result.Results, handed: Handed, want: Want) !void {
        var entry: Held = .{
            .binding = handed.binding,
            .server = .{},
            .task_id = .{},
            .ttl_ms = handed.task.ttl_ms,
            .handed_at_s = unixMs(results.io) / 1000,
            .delay_ms = pollDelayMs(handed.task.poll_interval_ms),
            .due_ms = 0,
            .want = want,
        };
        try entry.server.set(handed.server);
        try entry.task_id.set(handed.task.id);
        entry.due_ms = if (want == .cancel) 0 else server_settings.nowMs(results.io) +| entry.delay_ms;
        try self.add(results.allocator, entry);
    }

    /// Every task the Store still records, read once when the Host starts. Each is polled at once.
    fn load(self: *Tasks, parts: action_attempt.Parts, results: tool_result.Results) !void {
        var after: u64 = 0;
        var page: [32]store.ServerTask = undefined;
        while (true) {
            const count = try parts.store.readServerTasks(after, &page);
            for (page[0..count]) |found| {
                if (self.holds(found.binding.action_id)) continue;
                var entry: Held = .{
                    .binding = found.binding,
                    .server = .{},
                    .task_id = .{},
                    .ttl_ms = found.ttl_ms,
                    .handed_at_s = found.handed_at,
                    .delay_ms = pollDelayMs(found.poll_interval_ms),
                    .due_ms = 0,
                    .want = .poll,
                };
                try entry.server.set(found.server.slice());
                try entry.task_id.set(found.task_id.slice());
                try self.add(results.allocator, entry);
                after = found.binding.action_id;
            }
            if (count < page.len) return;
        }
    }

    fn add(self: *Tasks, allocator: std.mem.Allocator, entry: Held) !void {
        const owned = try allocator.create(Held);
        errdefer allocator.destroy(owned);
        owned.* = entry;
        try self.held.append(allocator, owned);
    }

    fn holds(self: *const Tasks, action_id: u64) bool {
        for (self.held.items) |entry| if (entry.binding.action_id == action_id) return true;
        return false;
    }

    pub fn service(self: *Tasks, parts: action_attempt.Parts, results: tool_result.Results, servers: server_settings.Connections) bool {
        if (!self.loaded) {
            self.load(parts, results) catch |err| {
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
            const next = if (entry.running) |running| step(entry, running, parts, results, now) else if (now >= entry.due_ms) begin(entry, parts, results, servers, now) else continue;
            if (next == .wait) continue;
            progress = true;
            if (next == .keep) continue;
            if (entry.running) |running| {
                running.deinit();
                results.allocator.destroy(running);
            }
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
            results.allocator.destroy(entry);
        }
        self.held.deinit(results.allocator);
        self.* = .{};
    }
};

/// `wait`: nothing changed; `keep`: the entry moved on and stays; `drop`: it is finished.
const Next = enum { wait, keep, drop };

fn settler(parts: action_attempt.Parts, entry: *const Held) action_attempt.Held {
    return .{ .parts = parts, .labels = labels, .binding = entry.binding };
}

fn settleText(parts: action_attempt.Parts, entry: *const Held, body: []const u8) void {
    var held = settler(parts, entry);
    _ = held.settle(.{ .text = .{ .code = .indeterminate, .text = body } });
}

/// A due entry: a stop or a passed ttl settles first; otherwise ask the server.
fn begin(entry: *Held, parts: action_attempt.Parts, results: tool_result.Results, servers: server_settings.Connections, now: u64) Next {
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
    const config = servers.find(entry.server.slice()) orelse {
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

/// The one move from polling to cancelling: settle the call first, so the model never
/// waits on the server, then send one best-effort `tasks/cancel` on the next pass.
fn abandon(entry: *Held, parts: action_attempt.Parts, body: []const u8, now: u64) Next {
    settleText(parts, entry, body);
    entry.want = .cancel;
    entry.due_ms = now;
    return .keep;
}

/// A request that could not start: a poll tries again later; a cancel is best effort.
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
    // The answer's bytes live in `running` until it is freed.
    defer {
        running.deinit();
        results.allocator.destroy(running);
        entry.running = null;
    }
    if (entry.want == .cancel) return .drop;
    const answer = switch (ended) {
        .answer => |answer| answer,
        .stopped => return retry(entry, now),
    };
    switch (answer.ended) {
        // The poll did not reach the server; the task is still its to finish.
        .not_sent, .lost, .timed_out => return retry(entry, now),
        .outcome => |outcome| switch (outcome) {
            // An answer without the task's state (a proxy's 502, a stray notification) says
            // nothing about the task; only the server's own error says it is gone.
            .task_lost => |lost| if (lost == .unreadable) return retry(entry, now),
            .task => |task| switch (task.status) {
                .working => {
                    entry.delay_ms = pollDelayMs(task.poll_interval_ms);
                    if (task.ttl_ms) |ttl| entry.ttl_ms = ttl;
                    return retry(entry, now);
                },
                .input_required => return abandon(entry, parts, text.question, now),
                .completed, .failed, .cancelled => {},
            },
            else => {},
        },
        .truncated, .oversized => {},
    }
    settleAnswer(parts, results, entry, answer);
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

test "a poll waits the server's advice between one second and one minute" {
    try std.testing.expectEqual(@as(u64, default_poll_ms), pollDelayMs(null));
    try std.testing.expectEqual(@as(u64, min_poll_ms), pollDelayMs(0));
    try std.testing.expectEqual(@as(u64, 2_500), pollDelayMs(2_500));
    try std.testing.expectEqual(@as(u64, max_poll_ms), pollDelayMs(3_600_000));
}

test "a task's time to live passes only when it has one and it has run out" {
    try std.testing.expect(!expired(100, null, std.math.maxInt(u64)));
    try std.testing.expect(!expired(100, 5_000, 104_999));
    try std.testing.expect(expired(100, 5_000, 105_000));
    try std.testing.expect(expired(std.math.maxInt(u64), 1, std.math.maxInt(u64)));
}

test "a held task keeps its address while other tasks join and leave" {
    const allocator = std.testing.allocator;
    const results: tool_result.Results = .{ .allocator = allocator, .io = std.testing.io, .retention = undefined };
    var tasks: Tasks = .{};
    defer tasks.shutdown(results);
    var ids: [40][8]u8 = undefined;
    for (&ids, 0..) |*id, index| {
        const text_id = try std.fmt.bufPrint(id, "t-{d}", .{index});
        tasks.adopt(results, .{ .binding = .{ .action_id = index + 1, .parent_operation_id = 1, .turn_id = 1 }, .server = "docs", .task = .{ .id = text_id, .status = .working, .ttl_ms = null, .poll_interval_ms = null } });
    }
    const first = tasks.held.items[0];
    const borrowed = first.task_id.slice();
    // Removal moves the last pointer into the hole; the entries themselves stay put.
    allocator.destroy(tasks.held.swapRemove(1));
    for (0..20) |index| tasks.adopt(results, .{ .binding = .{ .action_id = 100 + index, .parent_operation_id = 1, .turn_id = 1 }, .server = "docs", .task = .{ .id = "late", .status = .working, .ttl_ms = null, .poll_interval_ms = null } });
    try std.testing.expectEqual(first, tasks.held.items[0]);
    try std.testing.expectEqual(borrowed.ptr, first.task_id.slice().ptr);
    try std.testing.expectEqualStrings("t-0", borrowed);
    try std.testing.expectEqual(@as(usize, 59), tasks.held.items.len);
}
