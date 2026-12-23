const std = @import("std");
const execution_owner = @import("execution_owner.zig");
const execution = @import("execution.zig");
const Fixture = if (@import("builtin").is_test) @import("server_host_testing.zig").Fixture else void;
const tool_result = @import("tool_result.zig");
const store = @import("store.zig");
const protocol = @import("protocol.zig");
const Running = @import("mcp/Running.zig");
const post = @import("mcp/post.zig");
const result_text = @import("mcp/result_text.zig");
const action_attempt = @import("action_attempt.zig");
const management = @import("server_mcp_tools.zig");
const Worker = management.Calls.Worker;
const server_mcp_tasks = @import("server_mcp_tasks.zig");
const server_mcp_result = @import("server_mcp_result.zig");
const complete = server_mcp_result.complete;
const renderResult = server_mcp_result.renderResult;
const result_fault = @import("result_fault.zig");
const NotRun = result_text.NotRun;

const server_settings = @import("server_mcp_settings.zig");
const nowMs = server_settings.nowMs;
pub const Server = server_settings.Server;
pub const Servers = server_settings.Connections;

const labels: action_attempt.Labels = .{
    .admission = "MCP admission",
    .custody = "MCP custody attachment",
    .stop = "MCP stop reconciliation",
    .result = "MCP settlement",
    .failure = "MCP settlement",
};

pub const Active = struct {
    attempt: action_attempt.Attempt = undefined,
    store: *store.Store = undefined,
    running: ?Running = null,
    profile: @import("tool_record.zig").Profile = undefined,
    target: ?*Server = null,
    ticket: ?store.Ticket = null,
    worker: ?*Worker = null,

    fn open(self: *Active, io: std.Io) !bool {
        const now = std.Io.Clock.Timestamp.now(io, .awake);
        const launch = if (self.worker) |worker|
            self.attempt.launchDurable(.effect, now, self.ticket, worker, startWorker)
        else
            self.attempt.launchDurable(.channel, now, self.ticket, .{ .active = self, .now = nowMs(io) }, begin);
        switch (launch) {
            .started => return true,
            .handoff => |err| {
                if (err != error.LaunchDeferred) return err;
                self.attempt.wakeDispatch();
                return false;
            },
            .authority => |err| return err,
        }
    }

    fn startWorker(worker: *Worker) !void {
        worker.start() catch return error.McpWorkerStartFailed;
    }

    fn begin(context: anytype) !void {
        const active = context.active;
        active.running.?.activate(context.now);
    }

    fn dispatch(self: *Active, now: u64, outcome: *Running.Step) !void {
        try self.attempt.dispatch(.{ .running = &self.running.?, .now = now, .outcome = outcome }, struct {
            fn send(context: anytype) !bool {
                return context.running.dispatch(context.now, context.outcome);
            }
        }.send);
    }

    fn freeLocal(self: *Active, allocator: std.mem.Allocator) void {
        if (self.worker) |worker| worker.release();
        if (self.target) |server| server.release();
        allocator.destroy(self);
    }

    fn destroy(self: *Active, results: tool_result.Results) void {
        self.release(results, self.attempt.close());
    }

    fn release(self: *Active, results: tool_result.Results, closing: action_attempt.Closing) void {
        if (self.running) |*running| running.deinit();
        self.freeLocal(results.allocator);
        closing.finish();
    }
};

pub const Calls = struct {
    entries: std.ArrayList(*Active) = .empty,
    tasks: server_mcp_tasks.Tasks = .{},

    pub fn holdsToken(self: *const Calls, token: execution.CustodyToken) bool {
        for (self.entries.items) |active| if (std.meta.eql(active.attempt.token, token)) return true;
        return self.tasks.holdsToken(token);
    }

    pub fn checkCustody(self: *const Calls, custody: *execution.CustodyPool) !usize {
        for (self.entries.items, 0..) |active, i| {
            try custody.checkAttached(active.attempt.token, .{ .action = active.attempt.binding });
            for (self.entries.items[i + 1 ..]) |other| {
                if (std.meta.eql(active.attempt.token, other.attempt.token)) return error.DuplicateExecutionToken;
            }
        }
        return self.entries.items.len + try self.tasks.checkCustody(custody);
    }

    pub fn any(self: *const Calls) bool {
        return self.entries.items.len != 0 or self.tasks.inFlight();
    }

    pub fn contains(self: *const Calls, action_id: u64) bool {
        for (self.entries.items) |active| {
            if (active.attempt.binding.action_id == action_id) return true;
        }
        return false;
    }

    const Limits = struct { parts: action_attempt.Parts, timeout_ms: u64 };

    fn callLimits(parts: action_attempt.Parts, servers: Servers, name: []const u8) Limits {
        const server = servers.find(name) orelse return .{ .parts = parts, .timeout_ms = server_settings.default_timeout_ms };
        var own = parts;
        own.background_after_ms = server.background_after_ms;
        return .{ .parts = own, .timeout_ms = server.timeout_ms };
    }

    pub noinline fn admit(self: *Calls, parts: action_attempt.Parts, results: tool_result.Results, servers: Servers, call: store.ReadyAction) @import("execution_turn.zig").Admission {
        self.entries.ensureUnusedCapacity(results.allocator, 1) catch return .retry_later;
        const active = results.allocator.create(Active) catch return .retry_later;
        active.* = .{ .store = parts.store };
        const limits = callLimits(parts, servers, call.server.slice());
        active.attempt = switch (action_attempt.admit(limits.parts, call, limits.timeout_ms, labels)) {
            .attempt => |attempt| attempt,
            .declined => |declined| {
                active.freeLocal(results.allocator);
                return declined.answer(.hosted_call);
            },
        };
        prepare(results, servers, active) catch |err| {
            preparationFailed(active, err);
            active.destroy(results);
            return .admitted;
        };
        if (active.running == null) {
            active.destroy(results);
            return .admitted;
        }
        self.entries.appendAssumeCapacity(active);
        return .admitted;
    }

    pub fn service(self: *Calls, parts: action_attempt.Parts, results: tool_result.Results, servers: Servers) bool {
        var progress = false;
        var index = self.entries.items.len;
        while (index > 0) {
            index -= 1;
            const active = self.entries.items[index];
            if (active.attempt.stage == .admitted) {
                const started = active.open(results.io) catch |err| {
                    preparationFailed(active, err);
                    active.destroy(results);
                    _ = self.entries.swapRemove(index);
                    progress = true;
                    continue;
                };
                if (!started) continue;
                progress = true;
            }
            const now = nowMs(results.io);
            const running = &active.running.?;
            var outcome: Running.Step = switch (active.attempt.stopped()) {
                .fenced => return progress,
                .stopped => running.step(now, .stop),
                .running => running.step(now, .observe),
            };
            if (outcome == .waiting and running.mayWrite()) {
                active.dispatch(now, &outcome) catch |err| if (err == error.LaunchDeferred) {
                    active.attempt.wakeDispatch();
                    continue;
                } else switch (result_fault.storeFailure(active.store.isFenced(), err)) {
                    .stopped => outcome = running.step(now, .stop),
                    .fence, .unproven, .unsettled => |failure| {
                        if (failure != .unsettled) _ = active.attempt.settle(.{ .fence = .{ .phase = "MCP dispatch", .fault = .{ .store = err } } });
                        active.destroy(results);
                        _ = self.entries.swapRemove(index);
                        progress = true;
                        continue;
                    },
                };
            }
            switch (outcome) {
                .waiting => {},
                .progress => progress = true,
                .ended => |ended| {
                    const handed: ?action_attempt.Closing = switch (ended) {
                        .answer => |answer| finishAnswer(self, results, active, answer),
                        .stopped => |sent| handed: {
                            settleStop(active, sent);
                            break :handed null;
                        },
                    };
                    active.release(results, handed orelse active.attempt.close());
                    _ = self.entries.swapRemove(index);
                    progress = true;
                },
            }
        }
        return self.tasks.service(parts, results, servers) or progress;
    }

    pub fn shutdown(self: *Calls, results: tool_result.Results) void {
        for (self.entries.items) |active| active.destroy(results);
        self.entries.deinit(results.allocator);
        self.entries = .empty;
        self.tasks.shutdown(results);
    }
};

fn finishAnswer(calls: *Calls, results: tool_result.Results, active: *Active, answer: result_text.Ended) ?action_attempt.Closing {
    const task = runningTask(answer) orelse {
        complete(results, &active.attempt, active.profile, answer);
        return null;
    };
    const handed: server_mcp_tasks.Handed = .{ .binding = active.attempt.binding, .target = active.target, .task = task };
    if (task.status == .input_required) {
        settle(active, .indeterminate, @import("mcp_action_text.zig").task_question);
        calls.tasks.cancel(results, handed);
        return null;
    }
    const task_key = active.target.?.taskKey();
    const closing = active.attempt.handToServer(.{ .server = &task_key, .task_id = task.id, .ttl_ms = task.ttl_ms, .poll_interval_ms = task.poll_interval_ms }) catch |err| {
        switch (err) {
            error.SupersededByControl => {
                settleStop(active, true);
                calls.tasks.cancel(results, handed);
            },
            error.InvalidActionTask => complete(results, &active.attempt, active.profile, answer),
            else => _ = active.attempt.settle(.{ .fence = .{ .phase = "MCP task hand-off", .fault = .{ .store = err } } }),
        }
        return null;
    };
    calls.tasks.adopt(results, handed);
    return closing;
}

fn runningTask(answer: result_text.Ended) ?@import("mcp/reply.zig").Task {
    const outcome = if (answer.ended == .outcome) answer.ended.outcome else return null;
    const task = if (outcome == .task) outcome.task else return null;
    return switch (task.status) {
        .working, .input_required => task,
        .completed, .failed, .cancelled => null,
    };
}

fn settle(active: *Active, code: store.ActionResolutionCode, text: []const u8) void {
    _ = active.attempt.settle(textResolution(code, text));
}
fn textResolution(code: store.ActionResolutionCode, text: []const u8) action_attempt.Resolution {
    const evidence: ?@import("diagnostic.zig").Evidence = if (code == .spawn_failed) .{ .primary = .{ .cause = .{ .tool = .prepare }, .effect = .excluded } } else null;
    return .{ .text = .{ .code = code, .text = text, .evidence = evidence } };
}

fn preparationFailed(active: *Active, err: anyerror) void {
    switch (result_fault.storeFailure(active.store.isFenced(), err)) {
        .fence => _ = active.attempt.settle(.{ .fence = .{ .phase = "MCP input", .fault = .{ .store = err } } }),
        .unsettled => {},
        .stopped => settleStop(active, false),
        .unproven => settle(active, .spawn_failed, "Failed, not run: the Host could not prepare this MCP call."),
    }
}

noinline fn prepare(results: tool_result.Results, servers: Servers, active: *Active) !void {
    var preparation = std.heap.ArenaAllocator.init(results.allocator);
    defer preparation.deinit();
    const arena = preparation.allocator();
    const input = try arena.create(store.ActionExecutionInput);
    try active.store.readActionExecutionInput(.mcp, active.attempt.binding, input);
    const bytes: store.LaneUnit.McpBytes = .{
        .arena = arena,
        .arguments = try readContent(active.store, input.session.slice(), arena, input.arguments),
        .schema = if (input.runner.mcp.input_schema) |ref| try readContent(active.store, input.session.slice(), arena, ref) else null,
        .metadata = if (input.runner.mcp.metadata) |ref| try readContent(active.store, input.session.slice(), arena, ref) else null,
    };
    switch (try prepared(results, servers, active, input, bytes)) {
        .refused => |text| settle(active, .spawn_failed, text),
        .ready => |ready| {
            try prepareCall(results, active, arena, ready);
            _ = try active.open(results.io);
        },
    }
}

const Prepared = union(enum) { refused: []const u8, ready: Running.Input };
fn prepared(results: tool_result.Results, servers: Servers, active: *Active, input: *const store.ActionExecutionInput, bytes: store.LaneUnit.McpBytes) !Prepared {
    const arena = bytes.arena;
    const mcp = input.mcpCall();
    active.profile = @import("tool_record.zig").Runner.mcp.resultProfile(mcp.bash_offered);
    const config = servers.find(mcp.server) orelse return .{ .refused = try NotRun.text(.unavailable, arena, mcp.server) };
    active.target = config.pin();

    var turn: std.Io.Writer.Allocating = .init(arena);
    try protocol.writeShape(&turn.writer, .{protocol.Hole.decimal}, .{active.attempt.binding.turn_id});
    const call: post.Call = .{
        .name = @import("tools.zig").remoteNameOf(mcp.name, mcp.remote_name),
        .input_schema = bytes.schema orelse @import("tool_record.zig").unavailable(.mcp, .input_schema),
        .arguments = bytes.arguments,
        .caller = .{
            .session_id = input.session.slice(),
            .parent_session_id = mcp.parent,
            .root_session_id = mcp.root,
            .turn_id = turn.written(),
            .metadata = bytes.metadata,
        },
    };
    const target: Running.Target = switch (config.link()) {
        .http => switch (config.httpTarget() orelse return error.ServerUnavailable) {
            .ready => |ready| .{ .http = ready },
            .hold => return .{ .refused = try NotRun.text(.renewing, arena, config.name()) },
            .load_failed => |err| return .{ .refused = try NotRun.text(.{ .load_failed = err }, arena, config.name()) },
            .sign_in => |reason| return .{ .refused = try NotRun.text(.{ .sign_in = reason }, arena, config.name()) },
        },
        .connected => |connection| .{ .stdio = connection },
        .probing, .unavailable => return .{ .refused = try NotRun.text(.unavailable, arena, config.name()) },
    };
    return .{ .ready = .{
        .storage = .{ .io = results.io, .directory = results.retention.scratch_path, .budget = results.retention.sharedBudget(), .action = active.attempt.binding.action_id },
        .target = target,
        .client = server_settings.client,
        .request = .{ .call = .{ .name = call.name, .input_schema = call.input_schema, .arguments = call.arguments, .caller = call.caller } },
        .id = 1,
        .server_name = config.name(),
        .timeout_ms = input.timeout_ms,
    } };
}

fn prepareCall(results: tool_result.Results, active: *Active, arena: std.mem.Allocator, input: Running.Input) !void {
    active.running = @as(Running, undefined);
    errdefer active.running = null;
    try active.running.?.prepare(results.allocator, arena, input, nowMs(results.io));
}

fn readContent(canonical: *store.Store, session: []const u8, allocator: std.mem.Allocator, reference: store.ContentReference) ![]u8 {
    const bytes = try allocator.alloc(u8, std.math.cast(usize, reference.length) orelse return error.OutOfMemory);
    var reader: store.ContentReader = undefined;
    reader.openStream(try canonical.openContent(canonical.bindToRef(session), reference));
    defer reader.close();
    var offset: usize = 0;
    while (offset < bytes.len) {
        const end = @min(bytes.len, offset + store.ContentReader.content_window_bytes);
        const count = try reader.read(offset, bytes[offset..end]);
        if (count == 0) return error.ShortCanonicalRead;
        offset += count;
    }
    return bytes;
}

fn settleStop(active: *Active, sent: bool) void {
    _ = active.attempt.settle(stopResolution(sent));
}
fn stopResolution(sent: bool) action_attempt.Resolution {
    const text = @import("mcp_action_text.zig");
    return .{ .text = .{
        .code = if (sent) .indeterminate else .cancelled,
        .text = if (sent) text.stop_unknown else text.stop_not_sent,
        .evidence = .{ .primary = .{ .cause = .interrupted, .effect = if (sent) .possible else .excluded } },
    } };
}

pub const Pace = struct {
    busy: bool,
    wait_ms: u64,

    pub fn plan(calls: bool, listing: bool, owner_idle: bool, wake_at: ?u64, now: u64) Pace {
        const busy = calls or listing;
        const poll_ms: u64 = if (busy) 25 else std.math.maxInt(u64);
        if (owner_idle and !listing) {
            if (wake_at) |at| return .{ .busy = busy, .wait_ms = @min(poll_ms, at -| now) };
        }
        return .{ .busy = busy, .wait_ms = poll_ms };
    }
};

test "MCP drain tracks open transports and only wakes an available relist owner" {
    const idle = Pace{ .busy = false, .wait_ms = std.math.maxInt(u64) };
    const active = Pace{ .busy = true, .wait_ms = 25 };
    try std.testing.expectEqual(idle, Pace.plan(false, false, false, 5, 10));
    try std.testing.expectEqual(active, Pace.plan(false, true, true, 5, 10));
    try std.testing.expectEqual(active, Pace.plan(true, false, true, null, 10));
    try std.testing.expectEqual(Pace{ .busy = true, .wait_ms = 3 }, Pace.plan(true, false, true, 13, 10));
    try std.testing.expectEqual(Pace{ .busy = false, .wait_ms = 0 }, Pace.plan(false, false, true, 5, 10));
}

pub const Discovery = server_mcp_tasks.Discovery;

pub const Home = struct {
    calls: Calls = .{},
    worker: ?*Worker = null,
    refusal: ?struct { call: store.ReadyAction, text: []const u8 } = null,
    task_answer: result_text.Ended = undefined,
    pending: ?struct { call: store.ReadyAction, limits: Calls.Limits, token: execution.CustodyToken } = null,
    current: ?*Active = null,
    arena: ?std.heap.ArenaAllocator = null,
    input: *store.ActionExecutionInput = undefined,
    bytes: store.LaneUnit.McpBytes = undefined,
    result: ?*tool_result.Result = null,
    hand: ?server_mcp_tasks.Handed = null,
    key: @typeInfo(@TypeOf(Server.taskKey)).@"fn".return_type.? = undefined,
    discovery: ?*Discovery = null,
    task: ?*server_mcp_tasks.Held = null,
    resolution: action_attempt.Resolution = undefined,

    pub fn register(h: *Home, discovery: *Discovery) void {
        if (discovery.register(&h.calls.tasks)) h.discovery = discovery;
    }

    pub fn discover(h: *Home, unit: *store.LaneUnit) !bool {
        const scan = h.discovery orelse return false;
        return scan.start(unit);
    }

    pub fn admit(h: *Home, parts: action_attempt.Parts, _: tool_result.Results, servers: Servers, call: store.ReadyAction) !void {
        std.debug.assert(h.pending == null);
        const token = parts.custody.reserve() orelse return;
        h.pending = .{ .call = call, .limits = Calls.callLimits(parts, servers, call.server.slice()), .token = token };
    }
    pub fn manage(h: *Home, parts: action_attempt.Parts, results: tool_result.Results, manager: ?*@import("mcp_management.zig").Manager, input: *const store.CoreActionInput, arguments: ?[]const u8) !void {
        const call: store.ReadyAction = .{ .session = input.binding.session, .action_id = input.binding.action_id, .runner = .core };
        if (manager == null or arguments == null) {
            h.refusal = .{ .call = call, .text = if (manager == null) "MCP management is unavailable on this Host." else "MCP arguments exceed the settings document size limit." };
            return;
        }
        const token = parts.custody.reserve() orelse return;
        errdefer parts.custody.releaseUnused(token) catch unreachable;
        const worker = try Worker.create(results.allocator, manager.?, parts, input.tool == .list_mcp_servers, arguments.?.len);
        @memcpy(worker.arguments, arguments.?);
        h.worker = worker;
        var own = parts;
        own.background_after_ms = null;
        h.pending = .{ .token = token, .limits = .{ .parts = own, .timeout_ms = 300_000 }, .call = call };
    }
    pub fn picked(h: *const Home) bool {
        return h.pending != null or h.refusal != null;
    }
    pub fn contains(h: *const Home, action_id: u64) bool {
        if (h.current) |active| if (active.attempt.binding.action_id == action_id) return true;
        if (h.task) |held| if (held.binding.action_id == action_id) return true;
        return h.calls.contains(action_id);
    }

    pub fn busy(h: *const Home) bool {
        return h.picked() or h.current != null or h.calls.any() or h.calls.tasks.any();
    }
    pub fn shutdown(h: *Home, results: tool_result.Results) void {
        if (h.worker) |worker| worker.release();
        if (h.pending) |p| p.limits.parts.custody.releaseUnused(p.token) catch unreachable;
        h.release(results, false);
        h.calls.shutdown(results);
    }
    fn release(h: *Home, results: tool_result.Results, kept: bool) void {
        if (h.result) |result| {
            result.settleRetention(kept);
            result.destroy();
            h.result = null;
        }
        if (h.current) |active| active.destroy(results);
        h.current = null;
        h.hand = null;
        if (h.arena) |*arena| arena.deinit();
        h.arena = null;
    }

    pub fn start(h: *Home, u: *store.LaneUnit, parts: action_attempt.Parts, results: tool_result.Results) !bool {
        if (h.refusal) |refusal| return u.submit(.{ .mcp_refuse = .{ .input = .{ .selected = refusal.call, .code = .spawn_failed, .text = refusal.text }, .faults = parts.probes.storeFaults(.action_result) } });
        if (h.pending) |p| return u.submit(.{ .hosted_admit = .{ .selected = p.call, .timeout_ms = p.limits.timeout_ms, .faults = parts.probes.storeFaults(.attempt_admission) } });
        var moved = false;
        for (h.calls.entries.items, 0..) |active, i| {
            if (active.attempt.stage == .admitted) {
                const started = active.open(results.io) catch |err| {
                    const resolution = switch (err) {
                        error.SupersededByControl => stopResolution(false),
                        error.McpWorkerStartFailed => textResolution(.failed, "Unable to start the MCP management worker."),
                        else => return err,
                    };
                    h.current = h.calls.entries.swapRemove(i);
                    try h.deliver(u, parts, active.attempt.binding, resolution);
                    return true;
                };
                if (!started) continue;
                moved = true;
            }
            if (active.worker) |worker| {
                const resolution = worker.ready() orelse continue;
                h.current = h.calls.entries.swapRemove(i);
                try h.deliver(u, parts, active.attempt.binding, resolution);
                return true;
            }
            const running = &active.running.?;
            const now = nowMs(results.io);
            var outcome = running.step(now, .observe);
            if (outcome == .waiting and running.mayWrite()) {
                active.dispatch(now, &outcome) catch |err| switch (err) {
                    error.LaunchDeferred => {
                        active.attempt.wakeDispatch();
                        continue;
                    },
                    error.SupersededByControl => outcome = running.step(now, .stop),
                    else => return err,
                };
            }
            switch (outcome) {
                .waiting => {},
                .progress => moved = true,
                .ended => |ended| {
                    h.current = h.calls.entries.swapRemove(i);
                    try h.end(u, parts, results, ended);
                    return true;
                },
            }
        }
        return try h.serviceTasks(u, parts, results, null) or moved;
    }

    pub fn revoke(h: *Home, u: *store.LaneUnit, parts: action_attempt.Parts, results: tool_result.Results, binding: store.ActionAttemptBinding, stopped: bool) !enum { absent, retired, settling } {
        for (h.calls.entries.items, 0..) |active, i| {
            if (!std.meta.eql(active.attempt.binding, binding)) continue;
            if (active.attempt.stage == .began) {
                return .retired;
            }
            _ = h.calls.entries.swapRemove(i);
            if (!stopped) {
                if (!parts.custody.claimTerminalDelivery(active.attempt.token)) return error.DuplicateTerminalDelivery;
                active.destroy(results);
                return .retired;
            }
            h.current = active;
            if (active.attempt.stage == .admitted) {
                try h.deliver(u, parts, binding, stopResolution(false));
            } else {
                try h.end(u, parts, results, active.running.?.step(nowMs(results.io), .stop).ended);
            }
            return .settling;
        }
        return .absent;
    }

    fn end(h: *Home, u: *store.LaneUnit, parts: action_attempt.Parts, results: tool_result.Results, ended: Running.Ended) !void {
        const active = h.current.?;
        const binding = active.attempt.binding;
        const answer = switch (ended) {
            .stopped => |sent| return h.deliver(u, parts, binding, stopResolution(sent)),
            .answer => |a| a,
        };
        reportRefusal(active, answer);
        if (runningTask(answer)) |task| {
            const hand: server_mcp_tasks.Handed = .{ .binding = binding, .target = active.target, .task = task };
            if (task.status == .input_required) {
                h.calls.tasks.cancel(results, hand);
                return h.deliver(u, parts, binding, textResolution(.indeterminate, @import("mcp_action_text.zig").task_question));
            }
            h.key = active.target.?.taskKey();
            const handle: store.ServerTaskHandle = .{ .server = &h.key, .task_id = task.id, .ttl_ms = task.ttl_ms, .poll_interval_ms = task.poll_interval_ms };
            if (u.submit(.{ .mcp_hand = .{ .input = .{ .binding = binding, .handle = handle }, .faults = parts.probes.storeFaults(.action_result) } })) |started| {
                std.debug.assert(started);
                h.hand = hand;
                return;
            } else |err| if (err != error.InvalidActionTask) return err;
        }
        return h.answerResult(u, parts, results, binding, active.profile, answer);
    }
    pub fn settle(h: *Home, resolution: action_attempt.Resolution) void {
        h.resolution = resolution;
    }
    fn answerResult(h: *Home, u: *store.LaneUnit, parts: action_attempt.Parts, results: tool_result.Results, binding: store.ActionAttemptBinding, profile: @import("tool_record.zig").Profile, answer: result_text.Ended) !void {
        h.result = try results.create(binding.action_id, profile);
        server_mcp_result.materialize(h, h.result.?, answer);
        try h.deliver(u, parts, binding, h.resolution);
    }
    fn deliver(h: *Home, u: *store.LaneUnit, parts: action_attempt.Parts, binding: store.ActionAttemptBinding, resolution: action_attempt.Resolution) !void {
        try resolution.submit(u, parts, binding, if (h.current) |active| active.attempt.token else null);
    }
    pub fn delivering(h: *const Home) bool {
        return h.current != null or h.task != null;
    }
    pub fn finish(h: *Home, u: *store.LaneUnit, parts: action_attempt.Parts, results: tool_result.Results, servers: Servers, done: store.LaneUnit.Result, draining: bool) !void {
        switch (done) {
            .mcp_refuse => |answer| {
                h.refusal = null;
                try answer;
            },
            .hosted_admit => |answer| {
                const p = h.pending.?;
                h.pending = null;
                defer if (h.worker) |worker| {
                    worker.release();
                    h.worker = null;
                };
                const attempt = try action_attempt.attachSettled(p.limits.parts, p.token, if (h.worker != null) management.labels else labels, answer) orelse return;
                const active = results.allocator.create(Active) catch |err| {
                    parts.lifecycle.fenceDispatch(labels.admission, err);
                    var orphan = attempt;
                    orphan.close().finish();
                    return err;
                };
                active.* = .{ .attempt = attempt, .store = parts.store, .worker = h.worker };
                h.worker = null;
                h.current = active;
                if (draining) return;
                const binding = attempt.binding;
                active.ticket = try parts.store.durableTicketFor(&binding.session, false);
                if (active.worker != null) {
                    _ = try u.submit(.{ .hosted_check = binding });
                    return;
                }
                h.arena = .init(results.allocator);
                h.input = try h.arena.?.allocator().create(store.ActionExecutionInput);
                h.bytes = .{ .arena = h.arena.?.allocator() };
                _ = try u.submit(.{ .mcp_input = .{ .binding = attempt.binding, .out = h.input, .bytes = &h.bytes } });
            },
            .mcp_input => |answer| {
                try answer;
                if (draining) return;
                if (h.task) |entry| return h.answerResult(u, parts, results, entry.binding, @import("tool_record.zig").Runner.mcp.resultProfile(h.input.runner.mcp.bash_offered), h.task_answer);
                const active = h.current.?;
                _ = try u.submit(.{ .hosted_check = active.attempt.binding });
            },
            .hosted_check => |answer| {
                if (draining) return;
                if (h.task != null) return h.checkedTask(u, parts, results, answer);
                const active = h.current.?;
                const binding = active.attempt.binding;
                _ = answer catch |err| switch (err) {
                    error.SupersededByControl => return h.deliver(u, parts, binding, stopResolution(false)),
                    else => return err,
                };
                try h.calls.entries.ensureUnusedCapacity(results.allocator, 1);
                if (active.worker == null) {
                    switch (try prepared(results, servers, active, h.input, h.bytes)) {
                        .refused => |text| return h.deliver(u, parts, binding, textResolution(.spawn_failed, text)),
                        .ready => |input| prepareCall(results, active, h.bytes.arena, input) catch return h.deliver(u, parts, binding, textResolution(.spawn_failed, "Failed, not run: the Host could not prepare this MCP call.")),
                    }
                }
                h.calls.entries.appendAssumeCapacity(active);
                h.current = null;
                h.release(results, false);
            },
            .mcp_hand => |answer| {
                answer catch |err| {
                    if (err != error.SupersededByControl or draining) return err;
                    h.calls.tasks.cancel(results, h.hand.?);
                    return h.deliver(u, parts, h.current.?.attempt.binding, stopResolution(true));
                };
                if (!parts.custody.claimTerminalDelivery(h.current.?.attempt.token)) return error.DuplicateTerminalDelivery;
                if (!draining) try h.calls.tasks.handedOff(results, h.hand.?);
                h.release(results, false);
            },
            .mcp_tasks => |answer| if (!draining) try h.discovery.?.distribute(results, servers, try answer),
            .action => |a| {
                const binding = if (h.current) |active| active.attempt.binding else h.task.?.binding;
                std.debug.assert(std.meta.eql(binding, a.binding));
                const saved = try a.result;
                h.release(results, saved.kept);
                if (h.task) |task| {
                    if (task.want != .cancel) h.calls.tasks.remove(results, task);
                    h.task = null;
                }
            },
            else => unreachable,
        }
    }

    fn checkedTask(h: *Home, u: *store.LaneUnit, parts: action_attempt.Parts, results: tool_result.Results, answer: anyerror!store.MessageCutoff) !void {
        const stopped = if (answer) |_| false else |err| switch (err) {
            error.SupersededByControl => true,
            else => return err,
        };
        const entry = h.task.?;
        h.task = null;
        _ = try h.serviceTasks(u, parts, results, .{ .entry = entry, .stopped = stopped });
    }

    fn serviceTasks(h: *Home, u: *store.LaneUnit, parts: action_attempt.Parts, results: tool_result.Results, checked: ?server_mcp_tasks.Tasks.Checked) !bool {
        switch (h.calls.tasks.poll(parts, results, checked)) {
            .wait => return false,
            .progress => {},
            .check => |entry| {
                h.task = entry;
                return u.submit(.{ .hosted_check = entry.binding });
            },
            .failure => |failure| {
                h.task = failure.entry;
                try h.deliver(u, parts, failure.entry.binding, textResolution(.indeterminate, failure.body));
            },
            .answer => |answer| {
                const entry = answer.entry;
                h.task = entry;
                h.task_answer = answer.result;
                h.arena = .init(results.allocator);
                h.input = try h.arena.?.allocator().create(store.ActionExecutionInput);
                _ = try u.submit(.{ .mcp_input = .{ .binding = entry.binding, .out = h.input, .bytes = null } });
            },
        }
        return true;
    }
};

const TestParts = if (@import("builtin").is_test) @import("server_host_testing.zig").TestParts else void;

test "MCP management refuses unavailable service before reserving custody" {
    var home: Home = .{};
    var input: store.CoreActionInput = undefined;
    input.binding = .{ .session = "abcdef".*, .turn_id = 3, .parent_operation_id = 5, .action_id = 7 };
    try home.manage(undefined, undefined, null, &input, "{}");
    try std.testing.expect(home.picked());
    try std.testing.expect(home.pending == null and home.worker == null);
    try std.testing.expectEqual(input.binding.action_id, home.refusal.?.call.action_id);
    try std.testing.expectEqualStrings("MCP management is unavailable on this Host.", home.refusal.?.text);
}

test "MCP full output hints follow the frozen Bash offer despite later settings" {
    try mcpOutput(.sqlite);
}

test "MCP full output on its MySQL home survives a parked sibling" {
    if (store.compiled_lanes < 2) return error.SkipZigTest;
    mcpOutput(.mysql) catch |err| return if (err == error.MysqlRequired) error.SkipZigTest else err;
}

fn stdioForTesting() !Servers {
    const hs = @import("host_settings.zig");
    const gpa = std.testing.allocator;
    const settings = try gpa.create(hs.Settings);
    defer gpa.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    const script =
        \\while IFS= read -r line; do
        \\  id=${line#*\"id\":}; id=${id%%,*}
        \\  case "$line" in
        \\    *server/discover*) result='"result":{"resultType":"complete","supportedVersions":["VERSION"],"capabilities":{}}' ;;
        \\    *tools/list*) result='"result":{"tools":[{"name":"fetch_page","inputSchema":{"type":"object"}}]}' ;;
        \\    *tools/call*) result='"result":{"content":[{"type":"text","text":"from stdio"}]}' ;;
        \\    *) result='"error":{"code":-32601,"message":"unsupported"}' ;;
        \\  esac
        \\  printf '{"jsonrpc":"2.0","id":%s,%s}\n' "$id" "$result"
        \\done
    ;
    var failure: @import("start_report.zig").Failure = undefined;
    const checks: hs.Checks = .{ .preset = @import("host_settings_file.zig").checkPreset, .host_field = @import("host_headers.zig").reservedForConnection };
    try hs.assign(settings, gpa, "tools.mcp.docs.stdio.command", "/bin/sh", checks, &failure);
    const child = settings.tools.mcp.values[0].stdio.?;
    const body = try std.mem.replaceOwned(u8, gpa, script, "VERSION", @import("mcp/message.zig").protocol_version);
    defer gpa.free(body);
    var args = [_][]u8{ @constCast("-c"), body };
    child.args.entries = &args;
    return Servers.init(gpa, std.testing.io, settings, "/", null);
}

fn mcpOutput(engine: store.testing.Engine) !void {
    var mcp_client: @import("mcp/Transport.zig") = undefined;
    try mcp_client.init(std.testing.allocator, std.testing.io, .{});
    defer mcp_client.deinit();
    const store_testing = store.testing;
    const tools = @import("tools.zig");
    const wire_request = @import("wire_request.zig");
    const output_retention = @import("output_retention.zig");
    const Script = @import("mcp/test_server.zig");
    const poll = @import("test_poll");
    const gpa = std.testing.allocator;
    const records = comptime store_testing.hostToolRecordsWith(&.{.{ .name = "fetch_page", .owner = .mcp, .server = "docs", .description = "Fetch a page.", .input_schema = "{\"type\":\"object\"}" }});
    var digests: [records.len][32]u8 = undefined;
    for (&records, &digests) |*record, *digest| digest.* = tools.recordDigest(record);
    const host_tool_set: tools.HostToolSet = .{ .records = &records, .digests = &digests };
    const payload = try gpa.alloc(u8, @import("mcp/result_text.zig").excerpt_bytes + 1);
    defer gpa.free(payload);
    @memset(payload, 'x');
    const body = try std.fmt.allocPrint(gpa, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{{\"content\":[{{\"type\":\"text\",\"text\":\"{s}\"}}]}}}}", .{payload});
    defer gpa.free(body);
    const reply = try std.fmt.allocPrint(gpa, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ body.len, body });
    defer gpa.free(reply);
    const cases = [_]enum { basic, with_bash, unavailable, stdio }{ .basic, .with_bash, .unavailable, .stdio };
    for (cases) |scenario| {
        const refused = scenario == .unavailable;
        const stdio = scenario == .stdio;
        if ((refused or stdio) and engine != .mysql) continue;
        const bash_offered = scenario == .with_bash;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: store.Store = undefined;
        try store_testing.testingStoreWith(&.{ .engine = engine }, &storage, &tmp, std.testing.io, .{ .host_tool_set = &host_tool_set, .lanes = if (engine == .mysql) store.compiled_lanes else 1 });
        defer storage.close() catch unreachable;
        var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
        const workspace = try store.testingCanonicalCwd(std.testing.io, &workspace_buffer);
        var configure = try store_testing.completeConfiguration("mcp-output-configure", "", workspace, "model-a");
        configure.configuration.tools = try .of(if (bash_offered) &.{ "bash", "fetch_page" } else &.{"fetch_page"});
        configure.configuration.permission_mode.state = .value;
        try configure.configuration.permission_mode.value.set("bypass");
        const session = if (stdio) blk: {
            const chosen = try store_testing.configureTestSessionHomedOn(&storage, 1, @intCast(storage.lanes().len), "stdio");
            configure.session = chosen;
            break :blk (try storage.configure(&configure, .{})).accepted.session;
        } else (try storage.configure(&configure, .{})).accepted.session;
        try store_testing.submitTestMessage(&storage, &tmp, "task", "mcp-output-task", session.slice(), "fetch");
        const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        var update: wire_request.ConfigureCommand = .{ .session = session };
        try update.key.set("mcp-output-live-tools");
        update.configuration.tools = try .of(if (bash_offered) &.{"fetch_page"} else &.{ "bash", "fetch_page" });
        try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
        try store.settleCallsForTesting(&storage, &tmp, model, "mcp-output-calls", &.{.{ .item_id = "item", .name = "fetch_page", .encoded_call_id = "call", .decoded_call_id = "call", .encoded_arguments = "{}", .decoded_arguments = "{}" }});
        var selected: store.ReadyAction = undefined;
        var script: Script = .{ .reply = reply };
        try script.start();
        defer script.stop();
        var url_buffer: [128]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buffer, "http://127.0.0.1:{d}/mcp", .{script.port});
        var configs = [_]Server{try Server.testingHttp(&mcp_client, "docs", url, "t", 10_000)};
        var root_buffer: [protocol.max_store_bytes]u8 = undefined;
        const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
        var used: std.atomic.Value(u64) = .init(0);
        var entries: [2]output_retention.Entry = @splat(.{});
        var retention = output_retention.Queue.initialize(std.testing.io, root, .{ .used = &used, .limit = Running.window_bytes }, &entries);
        defer retention.cleanupAll();
        var custody_records: [2]execution.CustodyRecord = @splat(.{});
        var host: Fixture = .{ .io = std.testing.io, .allocator = gpa, .lease = undefined, .store = &storage, .mcp_servers = .{ .servers = &configs }, .retention = &retention };
        var host_parts: TestParts = undefined;
        host_parts.attach(&host, undefined);
        const results: tool_result.Results = .{ .io = std.testing.io, .allocator = host.allocator, .retention = &retention };
        var execution_state: execution_owner.Execution = undefined;
        execution_state.init(&custody_records, null, &host_parts.lifecycle, &host.scratch_used, null);
        const parts: action_attempt.Parts = .{ .store = &storage, .lifecycle = host.lifecycle, .probes = host.probes, .custody = &execution_state.custody, .background_after_ms = 30_000 };
        if (engine == .mysql) {
            var wake = try @import("DispatchWake.zig").init();
            defer wake.deinit();
            const unit = try gpa.create(store.LaneUnit);
            defer gpa.destroy(unit);
            const owner = storage.bindToRef(session.slice());
            const sibling = &storage.lanes()[if (owner.index == 0) @as(usize, 1) else 0];
            unit.* = .{ .lane = sibling };
            {
                unit.attach(wake.sender());
                defer unit.detach();
                defer unit.stop();
                try std.testing.expect(try store_testing.pickHomeTool(unit) == null);
            }
            unit.* = .{ .lane = owner };
            unit.attach(wake.sender());
            defer {
                unit.stop();
                unit.detach();
            }
            var home: Home = .{};
            const work = (try store_testing.pickHomeTool(unit)) orelse return error.MissingConnectorCall;
            selected = work.mcp;
            try std.testing.expectEqualSlices(u8, session.slice(), &selected.session);
            const Relist = @import("server_mcp_relist.zig").Relist;
            var child = if (stdio) try stdioForTesting() else Servers{};
            defer if (stdio) child.deinit(gpa);
            const servers: Servers = if (refused) .{} else if (stdio) child else host.mcp_servers;
            var shared = try Relist.init(gpa, child.servers, 1);
            defer shared.deinit();
            defer home.shutdown(results);
            const slow = try gpa.create(store.LaneUnit);
            defer gpa.destroy(slow);
            if (stdio) {
                slow.* = .{ .lane = sibling };
                slow.attach(wake.sender());
                try std.testing.expect(try slow.submit(.{ .survey = .{ .paused = false, .capacity = .fromFree(1, true) } }));
            }
            defer if (stdio) {
                while (!slow.advance()) slow.awaitForTesting();
                slow.stop();
                slow.detach();
            };
            try home.admit(parts, results, servers, selected);
            const Drive = struct {
                unit: *store.LaneUnit,
                home: *Home,
                parts: action_attempt.Parts,
                results: tool_result.Results,
                servers: Servers,
                shared: ?*Relist,
                proved: bool = false,
                deferred: bool = false,
                fn step(self: *@This()) !bool {
                    if (self.shared) |registry| {
                        _ = try registry.serviceShared(nowMs(self.results.io));
                        if (self.servers.servers[0].link() != .connected) return false;
                    }
                    if (self.unit.idle() and !self.deferred and self.home.calls.entries.items.len != 0) {
                        const active = self.home.calls.entries.items[0];
                        try self.parts.lifecycle.tryLaunch();
                        defer self.parts.lifecycle.endLaunch();
                        try std.testing.expect(!try self.home.start(self.unit, self.parts, self.results));
                        try std.testing.expect(self.home.calls.entries.items[0] == active and active.attempt.stage == .admitted);
                        try std.testing.expect(self.home.arena == null and active.running != null);
                        try std.testing.expectEqual(1, try self.home.calls.checkCustody(self.parts.custody));
                        self.deferred = true;
                        return false;
                    }
                    if (self.unit.idle()) _ = try self.home.start(self.unit, self.parts, self.results);
                    if (!self.unit.idle() and self.unit.advance()) {
                        const answer = self.unit.completion();
                        if (answer == .action) {
                            try std.testing.expect(!self.proved and self.home.delivering());
                            try std.testing.expectEqual(self.servers.servers.len != 0, self.home.result != null);
                            try std.testing.expectEqual(1, self.parts.custody.occupied());
                            self.proved = true;
                        }
                        try self.home.finish(self.unit, self.parts, self.results, self.servers, answer, false);
                    }
                    return self.proved and !self.home.busy();
                }
            };
            var drive: Drive = .{ .unit = unit, .home = &home, .parts = parts, .results = results, .servers = servers, .shared = if (stdio) &shared else null };
            try poll.waitUntil(std.testing.io, poll.after(std.testing.io, .fromSeconds(10)), &drive, Drive.step);
            try std.testing.expectEqual(!refused, drive.deferred);
            if (stdio) try std.testing.expect(drive.proved and !slow.idle());
        } else {
            selected = (try storage.nextAction(.mcp, .{ .free_credit = .one, .mcp_open = true })).?;
            var calls: Calls = .{};
            defer calls.shutdown(results);
            try std.testing.expectEqual(@import("execution_turn.zig").Admission.admitted, calls.admit(.{ .store = &storage, .lifecycle = host.lifecycle, .probes = host.probes, .custody = &execution_state.custody, .background_after_ms = 30_000 }, results, host.mcp_servers, selected));
            const Drive = struct {
                calls: *Calls,
                parts: action_attempt.Parts,
                results: tool_result.Results,
                servers: Servers,
                fn step(self: *@This()) !bool {
                    _ = self.calls.service(self.parts, self.results, self.servers);
                    return !self.calls.any();
                }
            };
            var drive: Drive = .{ .calls = &calls, .parts = parts, .results = results, .servers = host.mcp_servers };
            try poll.waitUntil(std.testing.io, poll.after(std.testing.io, .fromSeconds(10)), &drive, Drive.step);
        }
        try std.testing.expectEqual(!refused and !stdio, script.request_received.load(.acquire));
        try std.testing.expect(!storage.isFenced());
        try std.testing.expectEqual(@as(usize, 0), execution_state.custody.occupied());
        if (refused) {
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND session_ref=?2 AND resolution_code='spawn_failed'", .{ selected.action_id, session.slice() }));
            continue;
        }
        const recycled = execution_state.custody.reserve().?;
        try execution_state.custody.releaseUnused(recycled);
        const report = try store.testingSessionReportWithProfile(&storage, &tmp, session.slice(), 128 * 1024, .full);
        defer gpa.free(report);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, report, .{});
        defer parsed.deinit();
        const result = parsed.value.object.get("full").?.object.get("actions").?.array.items[0].object.get("result").?.object.get("text").?.string;
        if (stdio) {
            try std.testing.expectEqualStrings("from stdio", result);
            continue;
        }
        const expected = if (bash_offered)
            try std.fmt.allocPrint(gpa, "{s}\n[1 more bytes not shown]\nFull output: {s}/mcp-output-{d}-1.tmp\n", .{ payload[0 .. payload.len - 1], root, selected.action_id })
        else
            try std.fmt.allocPrint(gpa, "{s}\n[1 more bytes not shown]", .{payload[0 .. payload.len - 1]});
        defer gpa.free(expected);
        try std.testing.expectEqualStrings(expected, result);
        try std.testing.expectEqual(@as(usize, @intFromBool(bash_offered)), retention.occupied());
    }
}

const Exit = enum { answer, stop, expire, deadline };

pub fn runDocsCallForTesting(exit: Exit, comptime names: []const []const u8, remote: []const u8, replies: []const []const u8, token: []const u8, sign_in: ?*Server.SignedIn, sent: []u8) ![]const u8 {
    var mcp_client: @import("mcp/Transport.zig") = undefined;
    try mcp_client.init(std.testing.allocator, std.testing.io, .{});
    defer mcp_client.deinit();
    const store_testing = store.testing;
    const relist = @import("server_mcp_relist.zig");
    const output_retention = @import("output_retention.zig");
    const Script = @import("mcp/test_server.zig");
    const poll = @import("test_poll");
    const gpa = std.testing.allocator;
    const gated = 1 + replies.len;
    var script: Script = .{ .reply = Script.listReply(names), .more = replies, .gate_request = if (exit == .answer) 0 else gated };
    try script.start();
    defer script.stop();
    var url_buffer: [128]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buffer, "http://127.0.0.1:{d}/mcp", .{script.port});
    var configs = [_]Server{try Server.testingHttp(&mcp_client, "docs", url, token, 10_000)};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store.Store = undefined;
    try store_testing.testingStoreToolSet(&storage, &tmp, std.testing.io, null);
    defer storage.close() catch unreachable;
    var owner = try relist.Relist.init(gpa, &configs, 1);
    defer owner.deinit();
    _ = owner.ask(0);
    try std.testing.expectEqual(@as(?anyerror, null), try owner.settleForTesting(std.testing.io, &storage, 0));
    try std.testing.expectEqual(names.len, owner.status(0).tools);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const catalog = (try storage.readHostToolSet(arena.allocator())).?.toolSet();
    const alias = for (catalog.records) |*record| {
        if (record.owner == .mcp and std.mem.eql(u8, record.remoteName(), remote)) break record.name;
    } else return error.MissingTool;
    try std.testing.expect(@import("tool_name.zig").valid(alias));
    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    const workspace = try store.testingCanonicalCwd(std.testing.io, &workspace_buffer);
    var configure = try store_testing.completeConfiguration("mcp-prefix-configure", "", workspace, "model-a");
    configure.configuration.tools = try .of(&.{alias});
    configure.configuration.permission_mode.state = .value;
    try configure.configuration.permission_mode.value.set("bypass");
    const session = (try storage.configure(&configure, .{})).accepted.session;
    try store_testing.submitTestMessage(&storage, &tmp, "task", "mcp-prefix-task", session.slice(), "fetch");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try store.settleCallsForTesting(&storage, &tmp, model, "mcp-prefix-calls", &.{.{ .item_id = "item", .name = alias, .encoded_call_id = "call", .decoded_call_id = "call", .encoded_arguments = "{}", .decoded_arguments = "{}" }});
    const selected = (try storage.nextAction(.mcp, .{ .free_credit = .one, .mcp_open = true })).?;
    configs[0].transport.http.sign_in = sign_in;
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var used: std.atomic.Value(u64) = .init(0);
    var entries: [2]output_retention.Entry = @splat(.{});
    var retention = output_retention.Queue.initialize(std.testing.io, root, .{ .used = &used, .limit = Running.window_bytes }, &entries);
    defer retention.cleanupAll();
    var custody_records: [2]execution.CustodyRecord = @splat(.{});
    var host: Fixture = .{ .io = std.testing.io, .allocator = gpa, .lease = undefined, .store = &storage, .mcp_servers = .{ .servers = &configs }, .retention = &retention };
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, undefined);
    const results: tool_result.Results = .{ .io = std.testing.io, .allocator = host.allocator, .retention = &retention };
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&custody_records, null, &host_parts.lifecycle, &host.scratch_used, null);
    var calls: Calls = .{};
    defer calls.shutdown(results);
    try std.testing.expectEqual(@import("execution_turn.zig").Admission.admitted, calls.admit(.{ .store = &storage, .lifecycle = host.lifecycle, .probes = host.probes, .custody = &execution_state.custody, .background_after_ms = 30_000 }, results, host.mcp_servers, selected));
    const parts: action_attempt.Parts = .{ .store = &storage, .lifecycle = host.lifecycle, .probes = host.probes, .custody = &execution_state.custody, .background_after_ms = 30_000 };
    const Drive = struct {
        calls: *Calls,
        parts: action_attempt.Parts,
        results: tool_result.Results,
        servers: Servers,
        polled: bool = false,
        script: *Script,
        session: []const u8,
        exit: Exit,
        sent: bool = false,
        fn step(self: *@This()) !bool {
            _ = self.calls.service(self.parts, self.results, self.servers);
            if (self.calls.any()) {
                if (self.exit == .answer or self.script.requests.load(.acquire) != self.script.gate_request) return false;
                if (!self.sent) {
                    self.sent = self.script.sendGated(self.script.more[self.script.more.len - 1]);
                    return false;
                }
                const running = if (self.polled) &self.calls.tasks.held.items[0].request.?.running else &self.calls.entries.items[0].running.?;
                if (running.channel.http.current.received == 0) return false;
                switch (self.exit) {
                    .answer => unreachable,
                    .expire => self.calls.tasks.held.items[0].ttl_ms = 0,
                    .deadline => running.deadline_ms = 0,
                    .stop => {
                        var stop = try store.testingCompleteSessionStop("stop-at-headers", self.session);
                        try std.testing.expect(self.parts.store.stopSession(&stop, .{}) == .accepted);
                    },
                }
                return false;
            }
            if (!self.calls.tasks.any()) return true;
            if (self.polled) return error.RetriedRefusedPoll;
            self.calls.tasks.held.items[0].due_ms = 0;
            self.polled = true;
            return false;
        }
    };
    var drive: Drive = .{ .calls = &calls, .parts = parts, .results = results, .servers = host.mcp_servers, .script = &script, .session = session.slice(), .exit = exit };
    try poll.waitUntil(std.testing.io, poll.after(std.testing.io, .fromSeconds(10)), &drive, Drive.step);
    try std.testing.expectEqual(gated, script.requests.load(.acquire));
    if (exit == .answer and replies.len > 1) {
        try std.testing.expectEqual(1, try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE resolution_code='indeterminate'", .{}));
        const report = try store.testingSessionReportWithProfile(&storage, &tmp, session.slice(), 128 * 1024, .full);
        defer gpa.free(report);
        try std.testing.expect(std.mem.indexOf(u8, report, "refused access to the task result") != null);
    }
    const seen = script.seen[0..script.seen_len];
    @memcpy(sent[0..seen.len], seen);
    return sent[0..seen.len];
}

test "MCP aliases call dotted and maximum length tools by their listed names over HTTP" {
    const Script = @import("mcp/test_server.zig");
    const names = [_][]const u8{ "domains.list", &@as([128]u8, @splat('z')), "bash" };
    const reply = Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"ok\"}]}}");
    var buffer: [4096]u8 = undefined;
    inline for (names) |name| {
        const sent = try runDocsCallForTesting(.answer, &names, name, &.{reply}, "t", null, &buffer);
        try std.testing.expect(std.mem.indexOf(u8, sent, "\"name\":\"" ++ name ++ "\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, sent, "mcp-name: " ++ name ++ "\r\n") != null);
    }
}

test "MCP calls report authentication refusals regardless of body completion" {
    try checkRefusals(.call);
}

test "MCP polls without a TTL settle authentication refusals and report them to sign-in" {
    try checkRefusals(.poll);
}

test "MCP ordinary 403 leaves the sign-in available to a permitted call" {
    try checkRefusals(.ordinary);
}

test "MCP exchanges report a stalled response's challenge at stop, expiry and deadline" {
    try checkRefusals(.{ .stalled = .stop });
    try checkRefusals(.{ .stalled = .expire });
    try checkRefusals(.{ .stalled = .deadline });
}

fn checkRefusals(kind: union(enum) { call, poll, ordinary, stalled: Exit }) !void {
    const auth_file = @import("mcp/auth_file.zig");
    const auth_record = @import("mcp/auth_record.zig");
    const gpa = std.testing.allocator;
    const scratch = try gpa.create(auth_file.Scratch);
    defer gpa.destroy(scratch);
    var signed: Server.SignedIn = .{ .state = undefined, .scratch = scratch, .io = std.testing.io };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var private = try tmp.dir.createDirPathOpen(std.testing.io, "mcp", .{ .permissions = .fromMode(0o700) });
    private.close(std.testing.io);
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root);
    var directory: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try signed.state.init(try std.fmt.bufPrint(&directory, "{s}/mcp", .{root[0..root_len]}), "https://mcp.example.test/mcp");
    defer signed.state.deinit();
    var requested: @import("server_mcp_auth.zig").Requested = .{ .io = std.testing.io };
    signed.state.requested = &requested;
    var record = try auth_record.testing("access.one", "", 0, "https://auth.example.test/token");
    if (kind == .ordinary) {
        _ = try auth_file.signIn(signed.state.path.slice(), scratch, &record);
        var buffer: [4096]u8 = undefined;
        _ = try runDocsCallForTesting(.answer, &.{"fetch_page"}, "fetch_page", &.{"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n"}, "", &signed, &buffer);
        try std.testing.expect((try signed.state.load(scratch, 0)) == .token);
        const ok = @import("mcp/test_server.zig").jsonReply("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[]}}");
        const sent = try runDocsCallForTesting(.answer, &.{"fetch_page"}, "fetch_page", &.{ok}, "", &signed, &buffer);
        try std.testing.expect(std.mem.indexOf(u8, sent, "authorization: Bearer access.one") != null);
        return;
    }
    const held = @import("mcp/test_server.zig").jsonReply("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"resultType\":\"task\",\"taskId\":\"t\",\"status\":\"working\",\"ttlMs\":null}}");
    if (kind == .stalled) {
        _ = try auth_file.signIn(signed.state.path.slice(), scratch, &record);
        const response = "HTTP/1.1 403 Forbidden\r\nWWW-Authenticate: Bearer error=insufficient_scope, scope=write\r\nContent-Length: 99\r\n\r\n";
        var buffer: [4096]u8 = undefined;
        _ = try runDocsCallForTesting(kind.stalled, &.{"fetch_page"}, "fetch_page", if (kind.stalled == .expire) &.{ held, response } else &.{response}, "", &signed, &buffer);
        try std.testing.expectEqual(@import("server_mcp_auth.zig").Bearer{ .refused = .more_scope }, try signed.state.load(scratch, 0));
        try std.testing.expectEqualStrings("write", requested.read().slice());
        return;
    }
    const rpc = "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32000,\"message\":\"denied\"}}";
    const oversized = try gpa.alloc(u8, 2 * Running.window_bytes + 1);
    defer gpa.free(oversized);
    @memset(oversized, 'x');
    for ([_]u16{ 401, 403 }) |status| {
        const challenge = if (status == 403) "WWW-Authenticate: Bearer error=\"insufficient_scope\", scope=\"write\"\r\n" else "";
        for ([_][]const u8{ "", rpc, "partial", oversized }, [_]usize{ 0, rpc.len, 99, oversized.len }) |body, length| {
            errdefer std.debug.print("HTTP {d}, body bytes {d}\n", .{ status, body.len });
            _ = try auth_file.signIn(signed.state.path.slice(), scratch, &record);
            const response = try std.fmt.allocPrint(gpa, "HTTP/1.1 {d} Denied\r\n{s}Content-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ status, challenge, length, body });
            defer gpa.free(response);
            var buffer: [4096]u8 = undefined;
            const sent = try runDocsCallForTesting(.answer, &.{"fetch_page"}, "fetch_page", if (kind == .poll) &.{ held, response } else &.{response}, "", &signed, &buffer);
            try std.testing.expect(std.mem.indexOf(u8, sent, "authorization: Bearer access.one") != null);
            const expected: @import("server_mcp_auth.zig").Bearer = .{ .refused = if (status == 401) .refused else .more_scope };
            try std.testing.expectEqual(expected, try signed.state.load(scratch, 0));
            if (status == 403) try std.testing.expectEqualStrings("write", requested.read().slice());
        }
    }
}

test "MCP ordinary custody covers preparation failure init failure stop shutdown and settlement failure" {
    var mcp_client: @import("mcp/Transport.zig") = undefined;
    try mcp_client.init(std.testing.allocator, std.testing.io, .{});
    defer mcp_client.deinit();
    const store_testing = store.testing;
    const tools = @import("tools.zig");
    const output_retention = @import("output_retention.zig");
    const Case = enum { shared_capacity, capacity_zero, capacity_occupied, capacity_detached, allocation, preparation, unavailable, init_failed, stop, stop_preparation, shutdown, settlement };
    const records = comptime store_testing.hostToolRecordsWith(&.{.{ .name = "fetch_page", .owner = .mcp, .server = "docs", .description = "Fetch.", .input_schema = "{\"type\":\"object\"}" }});
    var digests: [records.len][32]u8 = undefined;
    for (&records, &digests) |*record, *digest| digest.* = tools.recordDigest(record);
    const tool_set: tools.HostToolSet = .{ .records = &records, .digests = &digests };
    for (std.enums.values(Case)) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: store.Store = undefined;
        try store_testing.testingStoreWith(&.{ .engine = .sqlite }, &storage, &tmp, std.testing.io, .{ .host_tool_set = &tool_set });
        defer storage.close() catch unreachable;
        var path: [protocol.max_workspace_bytes]u8 = undefined;
        var configure = try store_testing.completeConfiguration("configure", "", try store.testingCanonicalCwd(std.testing.io, &path), "model-a");
        configure.configuration.tools = try .of(&.{"fetch_page"});
        configure.configuration.permission_mode.state = .value;
        try configure.configuration.permission_mode.value.set("bypass");
        const session = (try storage.configure(&configure, .{})).accepted.session;
        try store_testing.submitTestMessage(&storage, &tmp, "input", "task", session.slice(), "fetch");
        const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        var proposals: [18]store.TestingCall = undefined;
        var ids: [proposals.len][16]u8 = undefined;
        for (&proposals, &ids, 0..) |*proposal, *id, index| {
            const name = try std.fmt.bufPrint(id, "call-{d}", .{index});
            proposal.* = .{ .item_id = name, .name = "fetch_page", .encoded_call_id = name, .decoded_call_id = name, .encoded_arguments = "{}", .decoded_arguments = "{}" };
        }
        try store.settleCallsForTesting(&storage, &tmp, model, "calls", proposals[0..if (case == .shared_capacity) proposals.len else 1]);
        const selected = (try storage.nextAction(.mcp, .{ .free_credit = .one, .mcp_open = true })).?;
        var configs = [_]Server{try Server.testingHttp(&mcp_client, "docs", "http://127.0.0.1:1/mcp", "invalid\nheader", 30_000)};
        var root_buffer: [protocol.max_store_bytes]u8 = undefined;
        const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
        var used: std.atomic.Value(u64) = .init(0);
        var retained: [2]output_retention.Entry = @splat(.{});
        var retention = output_retention.Queue.initialize(std.testing.io, root, .{ .used = &used, .limit = Running.window_bytes }, &retained);
        defer retention.cleanupAll();
        var custody_records: [2]execution.CustodyRecord = @splat(.{});
        var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = if (case == .allocation) 0 else 2 });
        var host: Fixture = .{ .io = std.testing.io, .allocator = if (case == .allocation or case == .preparation) failing.allocator() else std.testing.allocator, .lease = undefined, .store = &storage, .mcp_servers = .{ .servers = if (case == .unavailable) &.{} else &configs }, .retention = &retention };
        var host_parts: TestParts = undefined;
        host_parts.attach(&host, undefined);
        const results: tool_result.Results = .{ .io = std.testing.io, .allocator = host.allocator, .retention = &retention };
        var execution_state: execution_owner.Execution = undefined;
        execution_state.init(&custody_records, null, &host_parts.lifecycle, &host.scratch_used, null);
        const parts: action_attempt.Parts = .{ .store = &storage, .lifecycle = host.lifecycle, .probes = host.probes, .custody = &execution_state.custody, .background_after_ms = 30_000 };
        if (case == .capacity_zero or case == .capacity_occupied or case == .capacity_detached) {
            if (case == .capacity_zero) execution_state.custody = execution.CustodyPool.initialize(&.{});
            const detached = if (case == .capacity_detached) detach: {
                execution_state.custody = execution.CustodyPool.initialize(custody_records[0..1]);
                const token = execution_state.custody.reserve().?;
                var permit: store.DispatchPermit = .{ .binding = .{ .session = "abcdef".*, .turn_id = 97, .operation_id = 98, .attempt_ordinal = 1 } };
                _ = try execution_state.custody.attach(token, &permit);
                try execution_state.custody.detach(token);
                break :detach token;
            } else null;
            const held = if (case == .capacity_occupied) execution_state.custody.reserve() else null;
            const other = if (case == .capacity_occupied) execution_state.custody.reserve() else null;
            var blocked: Calls = .{};
            defer blocked.shutdown(results);
            try std.testing.expectEqual(@import("execution_turn.zig").Admission.retry_later, blocked.admit(parts, results, host.mcp_servers, selected));
            try std.testing.expect(!blocked.any());
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT attempt_ordinal FROM action_operation WHERE action_id=?1", .{selected.action_id}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT authorized FROM action_operation WHERE action_id=?1", .{selected.action_id}));
            if (held) |token| try execution_state.custody.releaseUnused(token);
            if (other) |token| try execution_state.custody.releaseUnused(token);
            if (detached) |token| {
                try std.testing.expectEqual(@as(usize, 1), execution_state.custody.occupied());
                try execution_state.custody.cleanupComplete(token);
                const recycled = execution_state.custody.reserve().?;
                try std.testing.expectError(error.StaleCustody, execution_state.custody.cleanupComplete(token));
                try execution_state.custody.releaseUnused(recycled);
            }
            continue;
        }
        if (case == .stop_preparation) {
            const attempt = switch (action_attempt.admit(parts, selected, 30_000, labels)) {
                .attempt => |value| value,
                else => return error.TestUnexpectedResult,
            };
            const active = try results.allocator.create(Active);
            active.* = .{ .attempt = attempt, .store = &storage };
            var stop = try store.testingCompleteSessionStop("stop-preparation", session.slice());
            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            if (prepare(results, host.mcp_servers, active)) |_| return error.TestUnexpectedResult else |err| {
                try std.testing.expectEqual(error.SupersededByControl, err);
                preparationFailed(active, err);
            }
            active.destroy(results);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code='cancelled'", .{selected.action_id}));
            try std.testing.expectEqual(@as(usize, 0), execution_state.custody.occupied());
            continue;
        }
        var calls: Calls = .{};
        defer {
            _ = host.lifecycle.advance(.stopping);
            calls.shutdown(results);
        }
        if (case == .shared_capacity) {
            var shared: [proposals.len - 1]execution.CustodyRecord = @splat(.{});
            execution_state.custody = execution.CustodyPool.initialize(&shared);
            defer calls.shutdown(results);
            for (0..shared.len) |_| {
                const next = (try storage.nextAction(.mcp, parts.custody.dispatchCapacity(true))).?;
                try std.testing.expectEqual(.admitted, calls.admit(parts, results, host.mcp_servers, next));
                try std.testing.expect(calls.contains(next.action_id));
            }
            try std.testing.expectEqual(shared.len, try calls.checkCustody(parts.custody));
            try std.testing.expect(try storage.nextAction(.mcp, parts.custody.dispatchCapacity(true)) == null);
            _ = host.lifecycle.advance(.stopping);
            calls.shutdown(results);
            try std.testing.expectEqual(0, parts.custody.occupied());
            continue;
        }
        const admitted = calls.admit(parts, results, host.mcp_servers, selected);
        if (case == .allocation) {
            try std.testing.expectEqual(@import("execution_turn.zig").Admission.retry_later, admitted);
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT attempt_ordinal FROM action_operation WHERE action_id=?1", .{selected.action_id}));
        } else {
            try std.testing.expectEqual(@import("execution_turn.zig").Admission.admitted, admitted);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT attempt_ordinal FROM action_operation WHERE action_id=?1", .{selected.action_id}));
            if (case != .preparation and case != .unavailable) {
                const active = calls.entries.items[0];
                try std.testing.expectEqual(@as(usize, 1), execution_state.custody.occupied());
                try std.testing.expect(!active.running.?.holdsRequest());
                try std.testing.expectError(error.DispatchPermitConsumed, execution_state.custody.consumeLaunchAuthority(active.attempt.token, .{ .action = active.attempt.binding }, std.Io.Clock.Timestamp.now(host.io, .awake), null));
                if (case == .shutdown) {
                    _ = host.lifecycle.advance(.stopping);
                    calls.shutdown(results);
                } else {
                    if (case == .stop) {
                        var stop = try store.testingCompleteSessionStop("stop", session.slice());
                        try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
                    }
                    if (case == .settlement) host.probes.arm(.result_before_commit);
                    try std.testing.expect(calls.service(parts, results, host.mcp_servers));
                }
            }
            const unresolved: u64 = @intFromBool(case == .shutdown or case == .settlement);
            try std.testing.expectEqual(unresolved, try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code IS NULL", .{selected.action_id}));
            if (case == .settlement) try std.testing.expect(!host.lifecycle.launchAllowed());
            if (case == .stop) try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code='cancelled'", .{selected.action_id}));
        }
        try std.testing.expect(!calls.any());
        try std.testing.expectEqual(@as(usize, 0), execution_state.custody.occupied());
        const recycled = execution_state.custody.reserve().?;
        try execution_state.custody.releaseUnused(recycled);
    }
}
const adapter_test_text = @import("mcp/result_text.zig");
const adapter_test_retention = @import("output_retention.zig");
const adapter_test_script = @import("mcp/test_server.zig");

fn adapterTestInput(mcp_client: *@import("mcp/Transport.zig"), port: u16) Running.Input {
    return .{
        .target = .{ .http = .{ .server = mcp_client.testingServer(port, "t") catch unreachable } },
        .client = .{ .name = "rui", .version = "test" },
        .request = .{ .call = .{
            .name = "search",
            .input_schema = "{\"properties\":{\"q\":{}}}",
            .arguments = "{\"q\":\"x\"}",
            .caller = .{ .session_id = "s", .parent_session_id = null, .root_session_id = "s", .turn_id = "t" },
        } },
        .id = 7,
        .server_name = "test",
        .timeout_ms = 600_000,
    };
}

fn adapterTestDrive(running: *Running) !adapter_test_text.Ended {
    const Drive = struct {
        running: *Running,
        ended: ?adapter_test_text.Ended = null,
        fn step(self: *@This()) !bool {
            self.ended = self.running.poll(1);
            return self.ended != null;
        }
    };
    var context: Drive = .{ .running = running };
    const poll = @import("test_poll");
    try poll.waitUntil(std.testing.io, poll.after(std.testing.io, .fromSeconds(10)), &context, Drive.step);
    return context.ended.?;
}

test "MCP Result renders and retains text across outcomes and frozen offers" {
    var mcp_client: @import("mcp/Transport.zig") = undefined;
    try mcp_client.init(std.testing.allocator, std.testing.io, .{});
    defer mcp_client.deinit();
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [@import("protocol.zig").max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var used: std.atomic.Value(u64) = .init(0);
    var entries: [4]adapter_test_retention.Entry = @splat(.{});
    var queue = adapter_test_retention.Queue.initialize(std.testing.io, root, .{ .used = &used, .limit = Running.window_bytes }, &entries);
    defer queue.cleanupAll();
    var host: Fixture = .{ .io = std.testing.io, .allocator = gpa, .lease = undefined, .store = undefined, .retention = &queue };
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, undefined);
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&.{}, null, &host_parts.lifecycle, &host.scratch_used, null);
    const running = try gpa.create(Running);
    defer gpa.destroy(running);
    const Case = struct { length: usize, kind: enum { text, mixed_error, structured, rpc_error, refused } = .text };
    for ([_]bool{ false, true }) |bash_offered| {
        for ([_]Case{
            .{ .length = 32 },
            .{ .length = adapter_test_text.excerpt_bytes },
            .{ .length = adapter_test_text.excerpt_bytes + 128 },
            .{ .length = adapter_test_text.excerpt_bytes + 128, .kind = .mixed_error },
            .{ .length = adapter_test_text.excerpt_bytes + 128, .kind = .structured },
            .{ .length = adapter_test_text.excerpt_bytes + 128, .kind = .rpc_error },
            .{ .length = adapter_test_text.excerpt_bytes + 128, .kind = .refused },
        }) |case| {
            const payload = try gpa.alloc(u8, case.length);
            defer gpa.free(payload);
            @memset(payload, 'x');
            if (case.length > adapter_test_text.excerpt_bytes) @memcpy(payload[adapter_test_text.excerpt_bytes - 1 ..][0..2], "é");
            const body = switch (case.kind) {
                .text => try std.fmt.allocPrint(gpa, "{{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{{\"content\":[{{\"type\":\"text\",\"text\":\"{s}\"}}]}}}}", .{payload}),
                .mixed_error => try std.fmt.allocPrint(gpa, "{{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{{\"isError\":true,\"content\":[{{\"type\":\"text\",\"text\":\"{s}\"}},{{\"type\":\"image\",\"data\":\"x\"}}]}}}}", .{payload}),
                .structured => try std.fmt.allocPrint(gpa, "{{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{{\"content\":[],\"structuredContent\":{{\"data\":\"{s}\"}}}}}}", .{payload}),
                .rpc_error => try std.fmt.allocPrint(gpa, "{{\"jsonrpc\":\"2.0\",\"id\":7,\"error\":{{\"code\":-1,\"message\":\"{s}\"}}}}", .{payload}),
                .refused => try gpa.dupe(u8, payload),
            };
            defer gpa.free(body);
            const full = switch (case.kind) {
                .text, .refused => try std.fmt.allocPrint(gpa, "{s}{s}", .{ if (case.kind == .refused) "Outcome unknown: The MCP server answered HTTP 502. The call may or may not have run; it was not retried.\n" else "", payload }),
                .mixed_error => try std.fmt.allocPrint(gpa, "The tool reported an error:\n{s}\n[Image unavailable: missing image MIME type]", .{payload}),
                .structured => try std.fmt.allocPrint(gpa, "{{\"data\":\"{s}\"}}", .{payload}),
                .rpc_error => try std.fmt.allocPrint(gpa, "The MCP server returned error -1: {s}", .{payload}),
            };
            defer gpa.free(full);
            const wire = try std.fmt.allocPrint(gpa, "HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\n\r\n{s}", .{ if (case.kind == .refused) "502 Bad Gateway" else "200 OK", if (case.kind == .refused) "text/plain" else "application/json", body.len, body });
            defer gpa.free(wire);
            var script: adapter_test_script = .{ .reply = wire };
            try script.start();
            defer script.stop();
            try running.start(gpa, adapterTestInput(&mcp_client, script.port), 0);
            defer running.deinit();
            const ended = try adapterTestDrive(running);
            const results: tool_result.Results = .{ .io = std.testing.io, .allocator = host.allocator, .retention = &queue };
            const result = try results.create(17, .{ .excerpt_bytes = adapter_test_text.excerpt_bytes, .retain = bash_offered });
            defer result.destroy();
            const rendered = renderResult(result, ended);
            const expected_code: adapter_test_text.Code = switch (case.kind) {
                .text, .structured => .succeeded,
                .refused => .indeterminate,
                else => .failed,
            };
            try std.testing.expect(rendered == .code);
            try std.testing.expectEqual(expected_code, rendered.code);
            const finished = result.finish();
            try std.testing.expect(finished == .value and finished.value == .text);
            const output = finished.value.text;
            result.keep();
            if (full.len <= adapter_test_text.excerpt_bytes) {
                try std.testing.expectEqualStrings(full, output);
                try std.testing.expectEqual(@as(usize, 0), queue.occupied());
                try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(std.testing.io, "mcp-output-17-1.tmp", .{}));
            } else {
                const kept = @import("utf8_validation.zig").scalarStart(full, adapter_test_text.excerpt_bytes);
                var expected: std.Io.Writer.Allocating = .init(gpa);
                defer expected.deinit();
                try expected.writer.print("{s}\n[{d} more bytes not shown]", .{ full[0..kept], full.len - kept });
                if (bash_offered) try expected.writer.print("\nFull output: {s}/mcp-output-17-1.tmp\n", .{root});
                try std.testing.expectEqualStrings(expected.written(), output);
                if (bash_offered) {
                    const saved = try tmp.dir.readFileAlloc(std.testing.io, "mcp-output-17-1.tmp", gpa, .limited(Running.window_bytes));
                    defer gpa.free(saved);
                    try std.testing.expectEqualStrings(full, saved);
                    try std.testing.expectEqual(@as(u64, full.len), used.load(.acquire));
                    try std.testing.expectEqual(@as(usize, 1), queue.occupied());
                    queue.cleanupAll();
                    try std.testing.expectEqualStrings(expected.written(), output);
                } else {
                    try std.testing.expectEqual(@as(usize, 0), queue.occupied());
                    try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(std.testing.io, "mcp-output-17-1.tmp", .{}));
                }
            }
            try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
        }
    }
}

test "MCP Result reports retention refusal without changing success" {
    var mcp_client: @import("mcp/Transport.zig") = undefined;
    try mcp_client.init(std.testing.allocator, std.testing.io, .{});
    defer mcp_client.deinit();
    const gpa = std.testing.allocator;
    const payload: [adapter_test_text.excerpt_bytes + 1]u8 = @splat('x');
    const wire = adapter_test_script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"" ++ payload ++ "\"}]}}");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [@import("protocol.zig").max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    const running = try gpa.create(Running);
    defer gpa.destroy(running);
    const Reason = enum { budget, capacity, reserved, sequence, create, missing };
    for (std.meta.tags(Reason)) |reason| {
        var used: std.atomic.Value(u64) = .init(0);
        var entries: [2]adapter_test_retention.Entry = @splat(.{});
        var missing_buffer: [@import("protocol.zig").max_store_bytes]u8 = undefined;
        const scratch_root = if (reason == .missing) try std.fmt.bufPrint(&missing_buffer, "{s}/missing", .{root}) else root;
        var queue = adapter_test_retention.Queue.initialize(std.testing.io, scratch_root, .{ .used = &used, .limit = if (reason == .budget) 1 else Running.window_bytes }, if (reason == .capacity) &.{} else &entries);
        defer queue.cleanupAll();
        var protected_out: ?adapter_test_retention.Spill = null;
        var protected_err: ?adapter_test_retention.Spill = null;
        if (reason == .reserved) {
            protected_out = adapter_test_retention.Spill.open(&queue, "protected-out") orelse return error.TestUnexpectedResult;
            protected_err = adapter_test_retention.Spill.open(&queue, "protected-err") orelse return error.TestUnexpectedResult;
        }
        defer if (protected_out) |*spill| spill.release();
        defer if (protected_err) |*spill| spill.release();
        if (reason == .sequence) queue.next_sequence = std.math.maxInt(u64);
        if (reason == .create) try tmp.dir.createDir(std.testing.io, "mcp-output-17-1.tmp", .default_dir);
        defer if (reason == .create) tmp.dir.deleteDir(std.testing.io, "mcp-output-17-1.tmp") catch {};
        var script: adapter_test_script = .{ .reply = wire };
        try script.start();
        defer script.stop();
        var host: Fixture = .{ .io = std.testing.io, .allocator = gpa, .lease = undefined, .store = undefined, .retention = &queue };
        var host_parts: TestParts = undefined;
        host_parts.attach(&host, undefined);
        var execution_state: execution_owner.Execution = undefined;
        execution_state.init(&.{}, null, &host_parts.lifecycle, &host.scratch_used, null);
        try running.start(gpa, adapterTestInput(&mcp_client, script.port), 0);
        defer running.deinit();
        const ended = try adapterTestDrive(running);
        const results: tool_result.Results = .{ .io = std.testing.io, .allocator = host.allocator, .retention = &queue };
        const result = try results.create(17, .{ .excerpt_bytes = adapter_test_text.excerpt_bytes, .retain = true });
        defer result.destroy();
        const rendered = renderResult(result, ended);
        try std.testing.expect(rendered == .code);
        try std.testing.expectEqual(adapter_test_text.Code.succeeded, rendered.code);
        const finished = result.finish();
        try std.testing.expect(finished == .value and finished.value == .text);
        try std.testing.expectEqualStrings(payload[0..adapter_test_text.excerpt_bytes] ++ "\n[1 more bytes not shown]\nFull output was not retained.\n", finished.value.text);
        result.keep();
        try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
        try std.testing.expectEqual(@as(usize, if (reason == .reserved) 2 else 0), queue.occupied());
    }
}

test "Running oversized JSON and SSE answers preserve borrowed evidence until release" {
    var mcp_client: @import("mcp/Transport.zig") = undefined;
    try mcp_client.init(std.testing.allocator, std.testing.io, .{});
    defer mcp_client.deinit();
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [@import("protocol.zig").max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var used: std.atomic.Value(u64) = .init(0);
    var entries: [1]adapter_test_retention.Entry = @splat(.{});
    var queue = adapter_test_retention.Queue.initialize(std.testing.io, root, .{ .used = &used, .limit = Running.window_bytes + 1024 }, &entries);
    defer queue.cleanupAll();
    var host: Fixture = .{ .io = std.testing.io, .allocator = gpa, .lease = undefined, .store = undefined, .retention = &queue };
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, undefined);
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&.{}, null, &host_parts.lifecycle, &host.scratch_used, null);
    const running = try gpa.create(Running);
    defer gpa.destroy(running);
    const response = try gpa.alloc(u8, Running.window_bytes + 1024);
    defer gpa.free(response);
    const Case = struct { prefix: []const u8, code: adapter_test_text.Code, status: u16 = 200 };
    for ([_]bool{ false, true }) |sse| {
        for ([_]Case{
            .{ .prefix = "not a JSON-RPC answer: ", .code = .failed, .status = 403 },
            .{ .prefix = "not a JSON-RPC answer: ", .code = .indeterminate, .status = 502 },
            .{ .prefix = "{\"jsonrpc\":\"2.0\",\"id\":8,\"result\":{\"isError\":false,\"content\":[", .code = .failed, .status = 403 },
            .{ .prefix = "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"resultType\":\"input_required\",\"isError\":false,\"content\":[", .code = .indeterminate },
            .{ .prefix = "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"resultType\":\"complete\",\"isError\":false,\"content\":\"", .code = .indeterminate },
            .{ .prefix = "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"resultType\":\"complete\",\"isError\":false,\"content\":[{\"type\":\"text\",\"text\":\"", .code = .succeeded },
            .{ .prefix = "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"resultType\":\"complete\",\"isError\":true,\"content\":[{\"type\":\"text\",\"text\":\"", .code = .failed },
            .{ .prefix = "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"", .code = .indeterminate },
            .{ .prefix = "{\"jsonrpc\":\"2.0\",\"id\":7,\"error\":{\"code\":-32602,\"message\":\"bad\",\"data\":\"", .code = .failed },
        }) |case| {
            var wire: std.Io.Writer = .fixed(response);
            const body_len = Running.window_bytes + 1;
            try wire.print("HTTP/1.1 {d} Test\r\nContent-Type: {s}\r\nContent-Length: {d}\r\n\r\n", .{ case.status, if (sse) "text/event-stream" else "application/json", body_len + @as(usize, if (sse) 6 else 0) });
            if (sse) try wire.writeAll("data: ");
            try wire.writeAll(case.prefix);
            try wire.splatByteAll('x', body_len - case.prefix.len);
            var script: adapter_test_script = .{ .reply = wire.buffered() };
            try script.start();
            defer script.stop();
            try running.start(gpa, adapterTestInput(&mcp_client, script.port), 0);
            defer running.deinit();
            const ended = try adapterTestDrive(running);
            try std.testing.expectEqual(case.code, adapter_test_text.classify(ended.ended));
            const answer = switch (ended.ended) {
                .oversized => |value| value,
                else => return error.ExpectedOversized,
            };
            try std.testing.expect(std.mem.indexOf(u8, answer.bytes, case.prefix) != null);
            try std.testing.expect(answer.bytes.len > adapter_test_text.excerpt_bytes);
            const results: tool_result.Results = .{ .io = std.testing.io, .allocator = host.allocator, .retention = &queue };
            const result = try results.create(17, .{ .excerpt_bytes = adapter_test_text.excerpt_bytes, .retain = true });
            defer result.destroy();
            const rendered = renderResult(result, ended);
            try std.testing.expect(rendered == .code);
            try std.testing.expectEqual(case.code, rendered.code);
            const finished = result.finish();
            try std.testing.expect(finished == .value and finished.value == .text);
            const text = finished.value.text;
            try std.testing.expect(std.mem.indexOf(u8, text, "could not keep the complete answer") != null);
            try std.testing.expect(std.mem.indexOf(u8, text, case.prefix) != null);
            try std.testing.expect(std.mem.indexOf(u8, text, "Full output: ") != null);
            result.keep();
            const saved = try tmp.dir.readFileAlloc(std.testing.io, "mcp-output-17-1.tmp", gpa, .limited(Running.window_bytes + 1024));
            defer gpa.free(saved);
            try std.testing.expect(std.mem.endsWith(u8, saved, answer.bytes));
            try std.testing.expectEqualStrings(text[0..adapter_test_text.excerpt_bytes], saved[0..adapter_test_text.excerpt_bytes]);
            try std.testing.expectEqual(@as(u64, saved.len), used.load(.acquire));
            queue.cleanupAll();
            try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
            try std.testing.expect(!running.holdsRequest());
            try std.testing.expectEqual(null, running.poll(1));
        }
    }
}

test "MCP image part limit accounts for empty text tails" {
    const allocator = std.testing.allocator;
    const png64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg==";
    const image = "{\"type\":\"image\",\"data\":\"" ++ png64 ++ "\",\"mimeType\":\"image/png\"}";
    const empty = ",{\"type\":\"text\",\"text\":\"\"}";
    const part_limit = @import("input_parts.zig").max_parts;
    for ([_]struct { tail: []const u8, images: usize, text: ?[]const u8 }{
        .{ .tail = "", .images = part_limit, .text = null },
        .{ .tail = empty, .images = part_limit, .text = null },
        .{ .tail = empty ++ empty, .images = part_limit - 1, .text = "[Image unavailable: image part limit]\n" },
        .{ .tail = ",{\"type\":\"text\",\"text\":\"tail\"}", .images = part_limit - 1, .text = "[Image unavailable: image part limit]tail" },
        .{ .tail = ",{\"type\":\"image\"}", .images = part_limit - 1, .text = "[Image unavailable: image part limit][Image unavailable: missing image data]" },
    }) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buffer: [protocol.max_store_bytes]u8 = undefined;
        const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
        var used: std.atomic.Value(u64) = .init(0);
        var entries: [2]@import("output_retention.zig").Entry = @splat(.{});
        var queue = @import("output_retention.zig").Queue.initialize(std.testing.io, root, .{ .used = &used, .limit = 2_000_000 }, &entries);
        defer queue.cleanupAll();
        var host: Fixture = .{ .io = std.testing.io, .allocator = allocator, .lease = undefined, .store = undefined, .retention = &queue };
        var host_parts: TestParts = undefined;
        host_parts.attach(&host, undefined);
        var execution_state: execution_owner.Execution = undefined;
        execution_state.init(&.{}, null, &host_parts.lifecycle, &host.scratch_used, null);
        var content: std.Io.Writer.Allocating = .init(allocator);
        defer content.deinit();
        try content.writer.writeByte('[');
        for (0..part_limit) |i| {
            if (i != 0) try content.writer.writeByte(',');
            try content.writer.writeAll(image);
        }
        try content.writer.writeAll(case.tail);
        try content.writer.writeByte(']');
        const ended: @import("mcp/result_text.zig").Ended = .{ .server_name = "test", .ended = .{ .outcome = .{ .result = .{ .content = content.written(), .structured = null, .is_error = false } } } };
        const results: tool_result.Results = .{ .io = std.testing.io, .allocator = host.allocator, .retention = &queue };
        const result = try results.create(1, .{ .excerpt_bytes = 10_000, .retain = false });
        defer result.destroy();
        const rendered = renderResult(result, ended);
        try std.testing.expect(rendered == .code and rendered.code == .succeeded);
        const finished = result.finish();
        try std.testing.expect(finished == .value and finished.value == .parts);
        var cursor = finished.value.parts.cursor();
        var image_count: usize = 0;
        var text_count: usize = 0;
        while (try cursor.next()) |part| switch (part.kind) {
            .image => image_count += 1,
            .text => {
                text_count += 1;
                const expected = case.text orelse return error.TestUnexpectedResult;
                var bytes: [128]u8 = undefined;
                try std.testing.expectEqual(@as(u64, @intCast(expected.len)), part.range.length);
                try std.testing.expectEqual(expected.len, try part.range.file.readPositionalAll(std.testing.io, bytes[0..expected.len], part.range.offset));
                try std.testing.expectEqualStrings(expected, bytes[0..expected.len]);
            },
        };
        try std.testing.expectEqual(case.images, image_count);
        try std.testing.expectEqual(@as(usize, @intFromBool(case.text != null)), text_count);
    }
}

test "MCP retained response follows the actual delivery outcome" {
    const testing = store.testing;
    const tools = @import("tools.zig");
    const retention = @import("output_retention.zig");
    const allocator = std.testing.allocator;
    const records = comptime testing.hostToolRecordsWith(&.{.{ .name = "fetch_page", .owner = .mcp, .server = "docs", .description = "Fetch a page.", .input_schema = "{\"type\":\"object\"}" }});
    var digests: [records.len][32]u8 = undefined;
    for (&records, &digests) |*record, *digest| digest.* = tools.recordDigest(record);
    const tool_set: tools.HostToolSet = .{ .records = &records, .digests = &digests };
    const text = try allocator.alloc(u8, @import("mcp/result_text.zig").excerpt_bytes + 37);
    defer allocator.free(text);
    @memset(text, 'x');
    const content = try std.fmt.allocPrint(allocator, "[{{\"type\":\"text\",\"text\":\"{s}\"}}]", .{text});
    defer allocator.free(content);
    const ended: @import("mcp/result_text.zig").Ended = .{ .server_name = "docs", .ended = .{ .outcome = .{ .result = .{ .is_error = false, .content = content, .structured = null } } } };
    const Case = enum { normal, direct_stop, session_stop, lost, fenced };
    for (std.enums.values(Case)) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const storage = try allocator.create(store.Store);
        defer allocator.destroy(storage);
        try testing.testingStoreWith(&.{ .engine = .sqlite }, storage, &tmp, std.testing.io, .{ .host_tool_set = &tool_set });
        defer storage.close() catch unreachable;
        const workspace_buffer = try allocator.create([protocol.max_workspace_bytes]u8);
        defer allocator.destroy(workspace_buffer);
        const configure = try allocator.create(@import("wire_request.zig").ConfigureCommand);
        defer allocator.destroy(configure);
        configure.* = try testing.completeConfiguration("mcp-spill-config", "", try store.testingCanonicalCwd(std.testing.io, workspace_buffer), "model-a");
        configure.configuration.tools = try .of(&.{ "bash", "fetch_page", "stop_action" });
        configure.configuration.permission_mode.state = .value;
        try configure.configuration.permission_mode.value.set("bypass");
        const session = (try storage.configure(configure, .{})).accepted.session;
        try testing.submitTestMessage(storage, &tmp, "task", "mcp-spill-task", session.slice(), "fetch");
        const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        const calls = [_]store.TestingCall{
            .{ .item_id = "target", .name = "fetch_page", .encoded_call_id = "target", .decoded_call_id = "target", .encoded_arguments = "{}", .decoded_arguments = "{}" },
            .{ .item_id = "stop", .name = "stop_action", .encoded_call_id = "stop", .decoded_call_id = "stop", .encoded_arguments = "{\\\"action\\\":\\\"1\\\"}", .decoded_arguments = "{\"action\":\"1\"}" },
        };
        try store.settleCallsForTesting(storage, &tmp, model, "mcp-spill-calls", calls[0..if (case == .direct_stop) 2 else 1]);
        const selected = (try storage.nextAction(.mcp, .fromFree(2, true))).?;
        const root_buffer = try allocator.create([protocol.max_store_bytes]u8);
        defer allocator.destroy(root_buffer);
        const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, root_buffer)];
        var used: std.atomic.Value(u64) = .init(0);
        var entries: [2]retention.Entry = @splat(.{});
        var queue = retention.Queue.initialize(std.testing.io, root, .{ .used = &used, .limit = 8 * 1024 * 1024 }, &entries);
        defer queue.cleanupAll();
        var custody_records: [1]execution.CustodyRecord = @splat(.{});
        const host = try allocator.create(Fixture);
        defer allocator.destroy(host);
        host.* = .{ .io = std.testing.io, .allocator = allocator, .lease = undefined, .store = storage, .retention = &queue };
        var host_parts: TestParts = undefined;
        host_parts.attach(host, undefined);
        var execution_state: execution_owner.Execution = undefined;
        execution_state.init(&custody_records, null, &host_parts.lifecycle, &host.scratch_used, null);
        const parts: action_attempt.Parts = .{ .store = storage, .lifecycle = host.lifecycle, .probes = host.probes, .custody = &execution_state.custody, .background_after_ms = 30_000 };
        const attempt = switch (action_attempt.admit(parts, selected, 30_000, labels)) {
            .attempt => |value| value,
            else => return error.TestUnexpectedResult,
        };
        const token = attempt.token;
        defer {
            execution_state.custody.detach(token) catch unreachable;
            execution_state.custody.cleanupComplete(token) catch unreachable;
        }
        var active: Active = .{ .attempt = attempt, .profile = @import("tool_record.zig").Runner.mcp.resultProfile(true) };
        switch (case) {
            .direct_stop => {
                const source = (try storage.nextCoreWork(.fromFree(2, true))).?.action;
                try std.testing.expect(try storage.stopAction(source.binding, selected.action_id, .{}) == .selected);
            },
            .session_stop => {
                var stop: protocol.SessionStopCommand = .{};
                try stop.key.set("mcp-spill-stop");
                stop.session = session;
                try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            },
            .lost => try std.testing.expect(execution_state.custody.claimTerminalDelivery(token)),
            .fenced => host.probes.arm(.result_before_commit),
            .normal => {},
        }
        complete(.{ .allocator = host.allocator, .io = host.io, .retention = host.retention }, &active.attempt, active.profile, ended);
        var filename_buffer: [128]u8 = undefined;
        const filename = try std.fmt.bufPrint(&filename_buffer, "mcp-output-{d}-1.tmp", .{selected.action_id});
        const kept = case == .normal or case == .session_stop;
        try std.testing.expectEqual(@as(usize, @intFromBool(kept)), queue.occupied());
        if (kept) {
            const contents = try tmp.dir.readFileAlloc(std.testing.io, filename, allocator, .limited(1024 * 1024));
            defer allocator.free(contents);
            try std.testing.expectEqualStrings(text, contents);
            try std.testing.expectEqual(@as(u64, @intCast(contents.len)), used.load(.acquire));
        } else {
            try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, filename, .{}));
            try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
        }
        try std.testing.expectEqual(case == .fenced, storage.isFenced());
        if (case == .normal or case == .session_stop or case == .direct_stop) {
            const resolution = if (case == .direct_stop) "cancelled" else "succeeded";
            try std.testing.expectEqual(@as(u64, 1), try testing.queryU64(storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code=?2", .{ selected.action_id, resolution }));
            const report = try store.testingSessionReportWithProfile(storage, &tmp, session.slice(), 128 * 1024, .full);
            defer allocator.free(report);
            if (case == .direct_stop) {
                try std.testing.expect(std.mem.indexOf(u8, report, "Action was stopped.") != null);
                try std.testing.expect(std.mem.indexOf(u8, report, "Full output:") == null);
            } else try std.testing.expect(std.mem.indexOf(u8, report, "Full output:") != null);
        } else {
            if (case == .fenced) {
                try storage.close();
                try testing.testingStoreWith(&.{ .engine = .sqlite }, storage, &tmp, std.testing.io, .{ .host_tool_set = &tool_set });
            }
            try std.testing.expect(try storage.recoverOneUncertainAction(.empty()));
            try std.testing.expectEqual(@as(u64, 1), try testing.queryU64(storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code='indeterminate'", .{selected.action_id}));
        }
    }
}

test "an MCP call takes its server's background threshold, never included, and an unknown server keeps the Host's" {
    var mcp_client: @import("mcp/Transport.zig") = undefined;
    try mcp_client.init(std.testing.allocator, std.testing.io, .{});
    defer mcp_client.deinit();
    var custody = execution.CustodyPool.initialize(&.{});
    const host: action_attempt.Parts = .{ .store = undefined, .lifecycle = undefined, .probes = undefined, .custody = &custody, .background_after_ms = 30_000 };
    var servers = [_]Server{
        try .testingHttp(&mcp_client, "default", "http://127.0.0.1:9/mcp", "a", 11),
        try .testingHttp(&mcp_client, "never", "http://127.0.0.1:9/mcp", "b", 12),
        try .testingHttp(&mcp_client, "slow", "http://127.0.0.1:9/mcp", "c", 13),
    };
    servers[0].background_after_ms = 30_000;
    servers[1].background_after_ms = null;
    servers[2].background_after_ms = 120_000;
    const connections: Servers = .{ .servers = &servers };
    const cases = [_]struct { name: []const u8, after: ?u64, timeout: u64 }{
        .{ .name = "default", .after = 30_000, .timeout = 11 },
        .{ .name = "never", .after = null, .timeout = 12 },
        .{ .name = "slow", .after = 120_000, .timeout = 13 },
        .{ .name = "missing", .after = 30_000, .timeout = server_settings.default_timeout_ms },
    };
    for (cases) |case| {
        const limits = Calls.callLimits(host, connections, case.name);
        try std.testing.expectEqual(case.after, limits.parts.background_after_ms);
        try std.testing.expectEqual(case.timeout, limits.timeout_ms);
    }
}

test "MCP large JSON and event replies share scratch with retained output and release raw storage" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var transport: @import("mcp/Transport.zig") = undefined;
    try transport.init(gpa, io, .{});
    defer transport.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [protocol.max_store_bytes]u8 = undefined;
    const root = path[0..try tmp.dir.realPath(io, &path)];
    var used: std.atomic.Value(u64) = .init(0);
    var entries: [1]adapter_test_retention.Entry = @splat(.{});
    const size = 4 * 1024 * 1024 + 1;
    var queue = adapter_test_retention.Queue.initialize(io, root, .{ .used = &used, .limit = 3 * size }, &entries);
    defer queue.cleanupAll();
    const results: tool_result.Results = .{ .io = io, .allocator = gpa, .retention = &queue };
    const payload = try gpa.alloc(u8, size);
    defer gpa.free(payload);
    @memset(payload, 'x');
    @memcpy(payload[size - 4 ..], "tail");
    const json = try std.fmt.allocPrint(gpa, "{{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{{\"resultType\":\"complete\",\"isError\":false,\"content\":[{{\"type\":\"text\",\"text\":\"{s}\"}}]}}}}", .{payload});
    defer gpa.free(json);
    for ([_]bool{ false, true }) |sse| {
        const prefix = if (sse) "data: " else "";
        const suffix = if (sse) "\n\n" else "";
        const response = try std.fmt.allocPrint(gpa, "HTTP/1.1 200 OK\r\nContent-Type: {s}\r\nContent-Length: {d}\r\n\r\n{s}{s}{s}", .{ if (sse) "text/event-stream" else "application/json", prefix.len + json.len + suffix.len, prefix, json, suffix });
        defer gpa.free(response);
        var script: adapter_test_script = .{ .reply = response };
        try script.start();
        defer script.stop();
        var running: Running = undefined;
        var input = adapterTestInput(&transport, script.port);
        input.storage = .{ .io = io, .directory = root, .budget = queue.sharedBudget(), .action = 17 };
        try running.start(gpa, input, 0);
        {
            defer running.deinit();
            const ended = try adapterTestDrive(&running);
            try std.testing.expectEqual(json.len, used.load(.acquire));
            const result = try results.create(17, .{ .excerpt_bytes = adapter_test_text.excerpt_bytes, .retain = true });
            defer result.destroy();
            try std.testing.expectEqual(adapter_test_text.Code.succeeded, renderResult(result, ended).code);
            const finished = result.finish();
            try std.testing.expect(std.mem.indexOf(u8, finished.value.text, "Full output: ") != null);
            result.keep();
            try std.testing.expectEqual(json.len + payload.len, used.load(.acquire));
        }
        try std.testing.expectEqual(payload.len, used.load(.acquire));
        const saved = try tmp.dir.readFileAlloc(io, "mcp-output-17-1.tmp", gpa, .limited(size + 1));
        defer gpa.free(saved);
        try std.testing.expectEqualSlices(u8, payload, saved);
        queue.cleanupAll();
        try std.testing.expectEqual(0, used.load(.acquire));
    }
}
