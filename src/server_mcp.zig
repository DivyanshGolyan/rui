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

    fn freeLocal(self: *Active, allocator: std.mem.Allocator) void {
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
            const now = nowMs(results.io);
            const running = &active.running.?;
            var outcome: Running.Step = switch (active.attempt.stopped()) {
                .fenced => return progress,
                .stopped => running.step(now, .stop),
                .running => running.step(now, .observe),
            };
            if (outcome == .waiting and running.mayWrite()) {
                active.attempt.dispatch(.{ .running = running, .now = now, .outcome = &outcome }, struct {
                    fn send(context: anytype) !void {
                        context.outcome.* = context.running.step(context.now, .write);
                    }
                }.send) catch |err| switch (result_fault.storeFailure(active.store.isFenced(), err)) {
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
    const evidence: ?@import("diagnostic.zig").Evidence = if (code == .spawn_failed) .{ .primary = .{ .cause = .{ .tool = .prepare }, .effect = .excluded } } else null;
    _ = active.attempt.settle(.{ .text = .{ .code = code, .text = text, .evidence = evidence } });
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
    active.profile = @import("tool_record.zig").Runner.mcp.resultProfile(input.runner.mcp.bash_offered);
    const config = servers.find(input.runner.mcp.server.slice()) orelse return settle(active, .spawn_failed, try NotRun.text(.unavailable, arena, input.runner.mcp.server.slice()));
    active.target = config.pin();
    const arguments = try readContent(active.store, input.session.slice(), arena, input.arguments);
    var turn: std.Io.Writer.Allocating = .init(arena);
    try protocol.writeShape(&turn.writer, .{protocol.Hole.decimal}, .{active.attempt.binding.turn_id});
    const call: post.Call = .{
        .name = @import("tools.zig").remoteNameOf(input.runner.mcp.name.slice(), input.runner.mcp.remote_name.slice()),
        .input_schema = if (input.runner.mcp.input_schema) |schema| try readContent(active.store, input.session.slice(), arena, schema) else @import("tool_record.zig").unavailable(.mcp, .input_schema),
        .arguments = arguments,
        .caller = .{
            .session_id = input.session.slice(),
            .parent_session_id = if (input.runner.mcp.parent) |*parent| parent.slice() else null,
            .root_session_id = input.runner.mcp.root.slice(),
            .turn_id = turn.written(),
            .metadata = if (input.runner.mcp.metadata) |metadata| try readContent(active.store, input.session.slice(), arena, metadata) else null,
        },
    };
    const target: Running.Target = switch (config.link()) {
        .http => switch (config.httpTarget() orelse return error.ServerUnavailable) {
            .ready => |ready| .{ .http = ready },
            .hold => return settle(active, .spawn_failed, try NotRun.text(.renewing, arena, config.name())),
            .load_failed => |err| return settle(active, .spawn_failed, try NotRun.text(.{ .load_failed = err }, arena, config.name())),
            .sign_in => |reason| return settle(active, .spawn_failed, try NotRun.text(.{ .sign_in = reason }, arena, config.name())),
        },
        .connected => |connection| .{ .stdio = connection },
        .probing, .unavailable => return settle(active, .spawn_failed, try NotRun.text(.unavailable, arena, config.name())),
    };
    const now = std.Io.Clock.Timestamp.now(results.io, .awake);
    const launch_result = active.attempt.launch(.channel, now, .{ .results = results, .active = active, .input = Running.Input{
        .storage = .{ .io = results.io, .directory = results.retention.scratch_path, .budget = results.retention.sharedBudget(), .action = active.attempt.binding.action_id },
        .target = target,
        .client = server_settings.client,
        .request = .{ .call = .{ .name = call.name, .input_schema = call.input_schema, .arguments = call.arguments, .caller = call.caller } },
        .id = 1,
        .server_name = config.name(),
        .timeout_ms = input.timeout_ms,
    } }, begin);
    switch (launch_result) {
        .started => {},
        .authority, .handoff => |err| return err,
    }
}

fn begin(context: anytype) !void {
    context.active.running = @as(Running, undefined);
    errdefer context.active.running = null;
    try context.active.running.?.start(context.results.allocator, context.input, nowMs(context.results.io));
}

fn readContent(canonical: *store.Store, session: []const u8, allocator: std.mem.Allocator, reference: store.ContentReference) ![]const u8 {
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
    const text = @import("mcp_action_text.zig");
    _ = active.attempt.settle(.{ .text = .{
        .code = if (sent) .indeterminate else .cancelled,
        .text = if (sent) text.stop_unknown else text.stop_not_sent,
        .evidence = .{ .primary = .{ .cause = .interrupted, .effect = if (sent) .possible else .excluded } },
    } });
}

const TestParts = if (@import("builtin").is_test) @import("server_host_testing.zig").TestParts else void;

test "MCP full output hints follow the frozen Bash offer despite later settings" {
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
    for ([_]bool{ false, true }) |bash_offered| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: store.Store = undefined;
        try store_testing.testingStoreWith(&.{ .engine = .sqlite }, &storage, &tmp, std.testing.io, .{ .host_tool_set = &host_tool_set });
        defer storage.close() catch unreachable;
        var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
        const workspace = try store.testingCanonicalCwd(std.testing.io, &workspace_buffer);
        var configure = try store_testing.completeConfiguration("mcp-output-configure", "", workspace, "model-a");
        configure.configuration.tools = try .of(if (bash_offered) &.{ "bash", "fetch_page" } else &.{"fetch_page"});
        configure.configuration.permission_mode.state = .value;
        try configure.configuration.permission_mode.value.set("bypass");
        const session = (try storage.configure(&configure, .{})).accepted.session;
        try store_testing.submitTestMessage(&storage, &tmp, "task", "mcp-output-task", session.slice(), "fetch");
        const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        var update: wire_request.ConfigureCommand = .{ .session = session };
        try update.key.set("mcp-output-live-tools");
        update.configuration.tools = try .of(if (bash_offered) &.{"fetch_page"} else &.{ "bash", "fetch_page" });
        try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
        try store.settleCallsForTesting(&storage, &tmp, model, "mcp-output-calls", &.{.{ .item_id = "item", .name = "fetch_page", .encoded_call_id = "call", .decoded_call_id = "call", .encoded_arguments = "{}", .decoded_arguments = "{}" }});
        const selected = (try storage.nextAction(.mcp, .{ .free_credit = .one, .mcp_open = true })).?;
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
        var calls: Calls = .{};
        defer calls.shutdown(results);
        try std.testing.expectEqual(@import("execution_turn.zig").Admission.admitted, calls.admit(.{ .store = &storage, .lifecycle = host.lifecycle, .probes = host.probes, .custody = &execution_state.custody, .background_after_ms = 30_000 }, results, host.mcp_servers, selected));
        const parts: action_attempt.Parts = .{ .store = &storage, .lifecycle = host.lifecycle, .probes = host.probes, .custody = &execution_state.custody, .background_after_ms = 30_000 };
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
        try std.testing.expect(script.request_received.load(.acquire));
        try std.testing.expect(!storage.isFenced());
        try std.testing.expectEqual(@as(usize, 0), execution_state.custody.occupied());
        const recycled = execution_state.custody.reserve().?;
        try execution_state.custody.releaseUnused(recycled);
        const report = try store.testingSessionReportWithProfile(&storage, &tmp, session.slice(), 128 * 1024, .full);
        defer gpa.free(report);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, report, .{});
        defer parsed.deinit();
        const result = parsed.value.object.get("full").?.object.get("actions").?.array.items[0].object.get("result").?.object.get("text").?.string;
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
