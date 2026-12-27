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
    custody: *execution.CustodyPool,
    token: execution.CustodyToken,

    fn destroy(self: *Request, allocator: std.mem.Allocator) void {
        self.running.deinit();
        self.custody.releaseUnused(self.token) catch unreachable;
        allocator.destroy(self);
    }
};

pub const Held = struct {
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

const slice = @import("store_slice.zig");

pub const Discovery = struct {
    homes: [slice.max_count]*Tasks = undefined,
    count: u8 = 0,
    page: [store.server_task_page]store.ServerTask = undefined,
    decoded: store.ServerTaskRow = undefined,
    after: ?u64 = 0,

    pub fn register(scan: *Discovery, tasks: *Tasks) bool {
        scan.homes[scan.count] = tasks;
        scan.count += 1;
        return scan.count == 1;
    }

    pub fn start(scan: *Discovery, unit: *store.LaneUnit) !bool {
        const after = scan.after orelse return false;
        return unit.submit(.{ .mcp_tasks = .{ .after = after, .out = &scan.page, .decoded = &scan.decoded } });
    }

    pub fn distribute(scan: *Discovery, results: tool_result.Results, servers: server_settings.Connections, count: usize) !void {
        for (scan.page[0..count]) |found| {
            const tasks = scan.homes[slice.home(&found.binding.session, scan.count)];
            const id = found.binding.action_id;
            std.debug.assert(id > scan.after.?);
            scan.after = id;
            try tasks.restore(results, servers, found);
        }
        if (count < scan.page.len) scan.after = null;
    }
};

pub const Tasks = struct {
    held: std.array_hash_map.Auto(u64, *Held) = .empty,
    next: usize = 0,
    loaded: bool = false,

    pub fn handedOff(self: *Tasks, results: tool_result.Results, handed: Handed) !void {
        try self.push(results, handed, .poll);
    }

    pub fn heldCount(self: *const Tasks) usize {
        return self.held.count();
    }

    pub fn inFlight(self: *const Tasks) bool {
        for (self.held.values()) |entry| if (entry.request != null) return true;
        return false;
    }

    pub fn holdsToken(self: *const Tasks, token: execution.CustodyToken) bool {
        for (self.held.values()) |entry| if (entry.request) |request| {
            if (std.meta.eql(request.token, token)) return true;
        };
        return false;
    }

    pub fn checkCustody(self: *const Tasks, custody: *execution.CustodyPool) !usize {
        var count: usize = 0;
        for (self.held.values(), 0..) |entry, i| if (entry.request) |request| {
            try custody.checkReserved(request.token);
            for (self.held.values()[i + 1 ..]) |other| if (other.request) |later| {
                if (std.meta.eql(request.token, later.token)) return error.DuplicateExecutionToken;
            };
            count += 1;
        };
        return count;
    }

    pub fn adopt(self: *Tasks, results: tool_result.Results, handed: Handed) void {
        self.handedOff(results, handed) catch {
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
        var page: [store.server_task_page]store.ServerTask = undefined;
        while (true) {
            const count = try parts.store.readServerTasks(after, &page);
            for (page[0..count]) |found| {
                after = found.binding.action_id;
                try self.restore(results, servers, found);
            }
            if (count < page.len) return;
        }
    }

    fn restore(self: *Tasks, results: tool_result.Results, servers: server_settings.Connections, found: store.ServerTask) !void {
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
    pub fn remove(self: *Tasks, results: tool_result.Results, entry: *Held) void {
        const removed = self.held.fetchSwapRemove(entry.binding.action_id).?;
        std.debug.assert(removed.value == entry);
        if (entry.request) |request| request.destroy(results.allocator);
        if (entry.target) |server| server.release();
        results.allocator.destroy(entry);
    }

    fn add(self: *Tasks, allocator: std.mem.Allocator, entry: Held) !void {
        const slot = try self.held.getOrPut(allocator, entry.binding.action_id);
        if (slot.found_existing) return;
        errdefer self.held.swapRemoveAt(slot.index);
        const owned = try allocator.create(Held);
        owned.* = entry;
        slot.value_ptr.* = owned;
        if (entry.target) |server| _ = server.pin();
    }

    pub const Checked = struct { entry: *Held, stopped: bool };
    const Step = union(enum) {
        wait,
        progress,
        check: *Held,
        failure: struct { entry: *Held, body: []const u8 },
        answer: struct { entry: *Held, result: result_text.Ended },
    };

    pub fn poll(self: *Tasks, parts: action_attempt.Parts, results: tool_result.Results, checked: ?Checked, can_start: bool) Step {
        const now = server_settings.nowMs(results.io);
        if (checked) |ready| return self.advance(ready.entry, parts, results, now, ready.stopped);
        const count = self.held.count();
        const first = self.next;
        for (0..count) |offset| {
            const index = (first + offset) % count;
            const entry = self.held.values()[index];
            self.next = index + 1;
            if (!can_start and entry.request == null) continue;
            if (needsCheck(entry, results, now)) return .{ .check = entry };
            const step_taken = self.advance(entry, parts, results, now, false);
            if (step_taken != .wait) return step_taken;
        }
        return .wait;
    }

    fn advance(self: *Tasks, entry: *Held, parts: action_attempt.Parts, results: tool_result.Results, now: u64, stopped: bool) Step {
        switch (serviceEntry(entry, parts, results, now, stopped, .independent)) {
            .wait => return .wait,
            .keep => {},
            .drop => self.remove(results, entry),
            .failure => |body| return .{ .failure = .{ .entry = entry, .body = body } },
            .answer => |result| return .{ .answer = .{ .entry = entry, .result = result } },
        }
        return .progress;
    }

    pub fn service(self: *Tasks, parts: action_attempt.Parts, results: tool_result.Results, servers: server_settings.Connections) bool {
        if (!self.loaded) {
            self.load(parts, results, servers) catch |err| {
                parts.lifecycle.storeFailure(parts.store, "MCP task recovery", err);
                return false;
            };
            self.loaded = true;
        }
        var progress = false;
        var index = self.held.count();
        while (index > 0) {
            index -= 1;
            const entry = self.held.values()[index];
            const now = server_settings.nowMs(results.io);
            const stopped = if (needsCheck(entry, results, now)) check: {
                var held = settler(parts, entry);
                break :check switch (held.stopped()) {
                    .fenced => continue,
                    .stopped => true,
                    .running => false,
                };
            } else false;
            switch (serviceEntry(entry, parts, results, now, stopped, .serial)) {
                .wait => continue,
                .keep => {},
                .drop => self.remove(results, entry),
                .answer => |answer| {
                    settleAnswer(parts, results, entry, answer);
                    self.remove(results, entry);
                },
                .failure => |body| {
                    settleText(parts, entry, body);
                    if (entry.want != .cancel) self.remove(results, entry);
                },
            }
            progress = true;
        }
        return progress;
    }

    pub fn shutdown(self: *Tasks, results: tool_result.Results) void {
        while (self.held.count() != 0) self.remove(results, self.held.values()[self.held.count() - 1]);
        self.held.deinit(results.allocator);
        self.* = .{};
    }
};

const Next = union(enum) { wait, keep, drop, failure: []const u8, answer: result_text.Ended };

fn settler(parts: action_attempt.Parts, entry: *const Held) action_attempt.Held {
    return .{ .parts = parts, .labels = labels, .binding = entry.binding };
}

fn settleText(parts: action_attempt.Parts, entry: *const Held, body: []const u8) void {
    var held = settler(parts, entry);
    _ = held.settle(.{ .text = .{ .code = .indeterminate, .text = body } });
}

fn needsCheck(entry: *Held, results: tool_result.Results, now: u64) bool {
    return entry.want == .poll and (now >= entry.due_ms or expired(entry.handed_at_s, entry.ttl_ms, unixMs(results.io)));
}

const Interruption = enum {
    stop,
    expiry,

    fn settle(self: Interruption, entry: *Held, now: u64) Next {
        return switch (self) {
            .stop => abandon(entry, text.stopped, now),
            .expiry => .{ .failure = text.expired },
        };
    }
};

fn serviceEntry(entry: *Held, parts: action_attempt.Parts, results: tool_result.Results, now: u64, stopped: bool, driver: enum { serial, independent }) Next {
    const interruption: ?Interruption = if (stopped) .stop else if (entry.want == .poll and expired(entry.handed_at_s, entry.ttl_ms, unixMs(results.io))) .expiry else null;
    if (entry.request) |request| {
        if (entry.want == .poll and now >= entry.due_ms) entry.due_ms = now +| entry.delay_ms;
        const next = switch (request.running.step(now, if (interruption == null) .observe else .stop)) {
            .waiting => return .wait,
            .progress => return .keep,
            .ended => |ended| afterPoll(entry, ended, interruption, now),
        };
        if (next != .answer) {
            request.destroy(results.allocator);
            entry.request = null;
        }
        return next;
    }
    if (interruption) |cause| return cause.settle(entry, now);
    if (now < entry.due_ms) return .wait;
    if (driver == .independent and !parts.lifecycle.beginSharedLaunch()) return .wait;
    defer if (driver == .independent) parts.lifecycle.endLaunch();
    return begin(entry, parts, results, now);
}

fn begin(entry: *Held, parts: action_attempt.Parts, results: tool_result.Results, now: u64) Next {
    const config = entry.target orelse {
        if (entry.want == .poll) return .{ .failure = text.server_gone };
        return .drop;
    };
    const target: Running.Target = switch (config.link()) {
        .http => .{ .http = config.sendable() orelse return unsent(entry, now) },
        .connected => |connection| .{ .stdio = connection },
        .probing, .unavailable => return unsent(entry, now),
    };
    parts.custody.growWhenFull() catch return unsent(entry, now);
    const token = parts.custody.reserve() orelse return .wait;
    defer if (entry.request == null) parts.custody.releaseUnused(token) catch unreachable;
    const request = results.allocator.create(Request) catch return unsent(entry, now);
    request.* = .{ .custody = parts.custody, .token = token, .running = undefined };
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

fn abandon(entry: *Held, body: []const u8, now: u64) Next {
    entry.want = .cancel;
    entry.due_ms = now;
    return .{ .failure = body };
}

fn unsent(entry: *Held, now: u64) Next {
    return if (entry.want == .cancel) .drop else retry(entry, now);
}

fn retry(entry: *Held, now: u64) Next {
    entry.due_ms = now +| entry.delay_ms;
    return .keep;
}

fn afterPoll(entry: *Held, ended: Running.Ended, interruption: ?Interruption, now: u64) Next {
    const ending = if (ended == .answer) ended.answer.ended else null;
    const decision = task_poll.after(entry.want, ending, entry.ttl_ms);
    if (interruption) |cause| {
        if (decision != .settle or result_text.classify(ended.answer.ended) == .indeterminate) return cause.settle(entry, now);
    }
    switch (decision) {
        .drop => return .drop,
        .retry => return retry(entry, now),
        .advised => |advice| {
            entry.delay_ms = advice.delay_ms;
            entry.ttl_ms = advice.ttl_ms;
            return retry(entry, now);
        },
        .question => return abandon(entry, text.question, now),
        .settle => return .{ .answer = ended.answer },
    }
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
    const first = tasks.held.values()[0];
    const borrowed = first.task_id.slice();
    tasks.remove(results, tasks.held.values()[1]);
    for (0..20) |index| tasks.adopt(results, .{ .binding = .{ .session = "abcdef".*, .action_id = 100 + index, .parent_operation_id = 1, .turn_id = 1 }, .task = .{ .id = "late", .status = .working, .ttl_ms = null, .poll_interval_ms = null } });
    try std.testing.expectEqual(first, tasks.held.values()[0]);
    try std.testing.expectEqual(borrowed.ptr, first.task_id.slice().ptr);
    try std.testing.expectEqualStrings("t-0", borrowed);
    try std.testing.expectEqual(@as(usize, 59), tasks.heldCount());
}

test "MCP held tasks deliver only a definite task result on stop and expiry" {
    const stdio = @import("mcp/stdio_test.zig");
    const Clock = struct {
        var ms: i96 = 0;
        fn now(_: ?*anyopaque, _: std.Io.Clock) std.Io.Timestamp {
            return .{ .nanoseconds = ms * std.time.ns_per_ms };
        }
    };
    var io = std.testing.io;
    var vtable = io.vtable.*;
    vtable.now = Clock.now;
    io.vtable = &vtable;
    const gpa = std.testing.allocator;
    var used: std.atomic.Value(u64) = .init(0);
    var retention = @import("output_retention.zig").Queue.initialize(io, "", .{ .used = &used, .limit = 1024 * 1024 }, &.{});
    const results: tool_result.Results = .{ .allocator = gpa, .io = io, .retention = &retention };
    var custody = try execution.CustodyPool.growing(1);
    defer custody.deinit();
    var lifecycle: @import("server_host.zig").Lifecycle = .init(io, undefined, false, null, null);
    const parts: action_attempt.Parts = .{ .custody = &custody, .store = undefined, .lifecycle = &lifecycle, .probes = undefined, .background_after_ms = null };
    const Poll = enum { completed, working, lost };
    for ([_]bool{ true, false }) |stopped| inline for (std.enums.values(Poll)) |state| {
        const response = switch (state) {
            .completed => "\"result\":{\"resultType\":\"complete\",\"taskId\":\"t\",\"status\":\"completed\",\"ttlMs\":2000,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"done\"}]}}",
            .working => "\"result\":{\"resultType\":\"complete\",\"taskId\":\"t\",\"status\":\"working\",\"ttlMs\":2000}",
            .lost => "\"error\":{\"code\":-32602,\"message\":\"task not found\"}",
        };
        const connection = try stdio.begin(stdio.probe_script ++
            \\IFS= read -r get && IFS= read -r list || exit 13
            \\case "$get" in *'"method":"tasks/get"'*) ;; *) exit 14 ;; esac
            \\
        ++ "printf '%s\\n' '{\"jsonrpc\":\"2.0\",\"id\":2," ++ response ++ "}'\n" ++
            \\printf '%s\n' '{"jsonrpc":"2.0","id":3,"result":{"tools":[]}}'
            \\wc -c >/dev/null
        , null, 1);
        defer connection.deinit();
        try stdio.ready(connection);
        var target: server_settings.Server = .{ .background_after_ms = null, .transport = .{ .stdio = .{ .launch = undefined, .connection = connection } } };
        var tasks: Tasks = .{};
        defer tasks.shutdown(results);
        Clock.ms = 0;
        try tasks.handedOff(results, .{
            .target = &target,
            .binding = .{ .session = "abcdef".*, .action_id = 1, .parent_operation_id = 1, .turn_id = 1 },
            .task = .{ .id = "t", .status = .working, .ttl_ms = if (stopped) null else 2000, .poll_interval_ms = 1000 },
        });
        Clock.ms = 1000;
        const entry = tasks.poll(parts, results, null, true).check;
        try std.testing.expectEqual(.progress, tasks.poll(parts, results, .{ .entry = entry, .stopped = false }, true));
        try stdio.expectReply(connection, try connection.queue(.{ .list = null }), "{\"tools\":[]}");
        Clock.ms = 2000;
        const check = tasks.poll(parts, results, null, true).check;
        const observed = tasks.poll(parts, results, .{ .entry = check, .stopped = stopped }, true);
        if (state == .completed) {
            try std.testing.expect(observed == .answer);
            try std.testing.expectEqualStrings("[{\"type\":\"text\",\"text\":\"done\"}]", observed.answer.result.ended.outcome.result.content);
            tasks.remove(results, observed.answer.entry);
            try std.testing.expectEqual(.wait, tasks.poll(parts, results, null, true));
        } else {
            try std.testing.expect(observed == .failure);
            try std.testing.expectEqualStrings(if (stopped) text.stopped else text.expired, observed.failure.body);
        }
        try std.testing.expectEqual(0, custody.occupied());
        try std.testing.expectEqual(0, used.load(.acquire));
    };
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

test "MCP task discovery visits each row once across four homes and retains every open task" {
    const results: tool_result.Results = .{ .allocator = std.testing.allocator, .io = std.testing.io, .retention = undefined };
    const capacity = store.server_task_page * 4;
    for ([_]usize{ 1, 32, capacity, 2 * capacity + 5 }) |population| {
        var homes: [4]Tasks = @splat(.{});
        var scan: Discovery = .{};
        for (&homes, 0..) |*tasks, index| try std.testing.expectEqual(index == 0, scan.register(tasks));
        defer for (&homes) |*tasks| tasks.shutdown(results);
        var restored: [2 * capacity + 5]bool = @splat(false);
        var fetched: usize = 0;
        while (scan.after) |after| {
            const n = @min(scan.page.len, population - after);
            for (scan.page[0..n], 0..) |*row, offset| {
                const id = after + offset + 1;
                var session: [6]u8 = "aaaaaa".*;
                session[5] += @intCast(id % homes.len);
                row.* = .{
                    .binding = .{ .session = session, .action_id = id, .parent_operation_id = 1, .turn_id = 1 },
                    .server = try .from("example"),
                    .task_id = try .from("task"),
                    .ttl_ms = null,
                    .poll_interval_ms = null,
                    .handed_at = 1,
                };
            }
            fetched += n;
            try scan.distribute(results, .{}, n);
        }
        try std.testing.expectEqual(population, fetched);
        for (&homes, 0..) |*tasks, index| {
            for (tasks.held.values()) |entry| {
                try std.testing.expectEqual(index, slice.home(&entry.binding.session, homes.len));
                const seen = &restored[entry.binding.action_id - 1];
                try std.testing.expect(!seen.*);
                seen.* = true;
            }
        }
        for (restored[0..population]) |seen| try std.testing.expect(seen);
    }
}

test "MCP tasks retain independent advised deadlines and TTLs through duplicate discovery" {
    const results: tool_result.Results = .{ .allocator = std.testing.allocator, .io = std.testing.io, .retention = undefined };
    var tasks: Tasks = .{};
    defer tasks.shutdown(results);
    for (0..store.server_task_page + 2) |index| {
        try tasks.handedOff(results, .{
            .binding = .{ .session = "abcdef".*, .action_id = index + 1, .parent_operation_id = 1, .turn_id = 1 },
            .task = .{ .id = "task", .status = .working, .ttl_ms = 9_000, .poll_interval_ms = null },
        });
    }
    const now = 500;
    const intervals = [_]u64{ 1_500, 60_000 };
    for (intervals, 0..) |delay, i| {
        const entry = tasks.held.get(i + 1).?;
        const advice: result_text.Ending = .{ .outcome = .{ .task = .{ .id = "task", .status = .working, .ttl_ms = 80_000 + i, .poll_interval_ms = delay } } };
        const ended: Running.Ended = .{ .answer = .{ .server_name = "docs", .ended = advice } };
        try std.testing.expect(afterPoll(entry, ended, null, now) == .keep);
        try tasks.restore(results, .{}, .{
            .binding = entry.binding,
            .server = try .from("example"),
            .task_id = try .from("task"),
            .ttl_ms = 9_000,
            .poll_interval_ms = null,
            .handed_at = 1,
        });
    }
    try std.testing.expectEqual(store.server_task_page + 2, tasks.held.count());
    for (intervals, 0..) |delay, i| {
        const entry = tasks.held.get(i + 1).?;
        try std.testing.expectEqual(now + delay, entry.due_ms);
        try std.testing.expectEqual(80_000 + i, entry.ttl_ms.?);
        const expiry = entry.handed_at_s * 1000 + 80_000 + i;
        try std.testing.expect(!expired(entry.handed_at_s, entry.ttl_ms, expiry - 1));
        try std.testing.expect(expired(entry.handed_at_s, entry.ttl_ms, expiry));
        try std.testing.expect(!needsCheck(entry, results, now + delay - 1));
        try std.testing.expect(needsCheck(entry, results, now + delay));
    }
}

test "MCP tasks that stay due are each checked before any is checked again" {
    const results: tool_result.Results = .{ .allocator = std.testing.allocator, .io = std.testing.io, .retention = undefined };
    var tasks: Tasks = .{};
    defer tasks.shutdown(results);
    for (1..4) |id| tasks.adopt(results, .{ .binding = .{ .session = "abcdef".*, .action_id = id, .parent_operation_id = 1, .turn_id = 1 }, .task = .{ .id = "task", .status = .working, .ttl_ms = null, .poll_interval_ms = null } });
    for (tasks.held.values()) |entry| entry.due_ms = 0;
    for (0..2) |_| {
        try std.testing.expect(tasks.poll(undefined, results, null, false) == .wait);
        var checked: [3]bool = @splat(false);
        for (0..checked.len) |_| checked[tasks.poll(undefined, results, null, true).check.binding.action_id - 1] = true;
        try std.testing.expectEqual([_]bool{ true, true, true }, checked);
    }
}

test "MCP task beyond the first page pins a removed server until completion" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store.Store = undefined;
    try store.testing.testingStoreToolSet(&storage, &tmp, io, null);
    defer storage.close() catch unreachable;
    var servers = [_]server_settings.Server{.{ .background_after_ms = null }};
    const target = &servers[0];
    try target.label.set("original");
    var connections: server_settings.Connections = .{ .host_directory = "/" };
    var owner = try @import("server_mcp_relist.zig").Relist.init(gpa, &servers, 1);
    owner.enableLive(io, &connections);
    defer owner.deinit();
    const results: tool_result.Results = .{ .allocator = gpa, .io = io, .retention = undefined };
    var tasks: Tasks = .{};
    defer tasks.shutdown(results);
    const last = store.server_task_page + 1;
    for (1..last + 1) |id| try tasks.handedOff(results, .{
        .target = if (id == last) target else null,
        .binding = .{ .session = "abcdef".*, .action_id = id, .parent_operation_id = 1, .turn_id = 1 },
        .task = .{ .id = "job", .status = .working, .ttl_ms = null, .poll_interval_ms = 1000 },
    });
    const settings = try gpa.create(@import("host_settings.zig").Settings);
    defer gpa.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    try owner.reconcile(settings, "original", false);
    try std.testing.expectEqual(@as(?anyerror, null), try owner.settleForTesting(io, &storage, 0));
    try std.testing.expect(connections.find("original") == null);
    try std.testing.expectEqual(1, target.pins);
    const task = tasks.held.get(last).?;
    try std.testing.expectEqual(target, task.target.?);
    try std.testing.expectEqualStrings("original", target.name());
    tasks.remove(results, task);
    try std.testing.expectEqual(0, target.pins);
    try std.testing.expectEqual(@as(?anyerror, null), try owner.settleForTesting(io, &storage, 0));
    try std.testing.expect(owner.servers.retired == null);
}
