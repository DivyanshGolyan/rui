const std = @import("std");
const utf8_validation = @import("../utf8_validation.zig");
const Connection = @import("Connection.zig");
const reply = @import("reply.zig");
const Call = @import("Call.zig");
const post = @import("post.zig");
const result_text = @import("result_text.zig");
const output_retention = @import("../output_retention.zig");
const pages = @import("../os/pages.zig");
const Allocator = std.mem.Allocator;
const Running = @This();

pub const max_answer_bytes = result_text.max_answer_bytes;
const request_margin = 32 * 1024;

pub const Target = union(enum) { http: post.Server, stdio: *Connection };

/// A `tools/call`, or a `tasks/get` or `tasks/cancel` about a task the server holds.
/// Only a call is a new effect: it is written under the Action dispatch handoff.
pub const Request = union(enum) {
    call: struct {
        name: []const u8,
        input_schema: []const u8,
        arguments: []const u8,
        caller: post.Caller,
    },
    task: Connection.TaskRequest,
};

pub const Input = struct {
    target: Target,
    client: post.Client,
    request: Request,
    id: u64,
    server_name: []const u8,
    timeout_ms: u64,
};

const State = union(enum) {
    active,
    init_failed: anyerror,
    done,

    /// What happened to the call; each arm of `next` is one row of the table.
    const Event = union(enum) {
        init_ok,
        init_failed: anyerror,
        ended,
        dropped,
    };

    /// The one decision table. An event the state does not take leaves it as it is.
    fn next(state: State, event: Event) State {
        return switch (event) {
            .init_ok => if (state == .done) .active else state,
            .init_failed => |err| if (state == .done) .{ .init_failed = err } else state,
            .ended, .dropped => .done,
        };
    }
};

channel: union(enum) { http: Call, stdio: Ticket } = undefined,
received: ?Connection.OwnedReply = null,
gpa: Allocator,
scratch: []u8,
request: []u8,
answer: []u8,
server_name: []const u8,
timeout_ms: u64,
deadline_ms: u64,
observed_ms: u64,
state: State,
/// Set for a task request: its answer is read as that task's state.
task: ?Connection.TaskRequest,

const Ticket = struct { connection: *Connection, id: Connection.Ticket };
const Trigger = enum { observe, write, stop };
const Cause = enum { arrival, timeout, stop };
pub const Ended = union(enum) { answer: result_text.Ended, stopped: bool };
pub const Step = union(enum) { waiting, progress, ended: Ended };

pub fn start(self: *Running, gpa: Allocator, input: Input, now_ms: u64) error{OutOfMemory}!void {
    self.* = .{
        .gpa = gpa,
        .scratch = &.{},
        .request = &.{},
        .answer = &.{},
        .server_name = input.server_name,
        .timeout_ms = input.timeout_ms,
        .deadline_ms = now_ms +| input.timeout_ms,
        .observed_ms = now_ms,
        .state = .done,
        .task = if (input.request == .task) input.request.task else null,
    };
    errdefer self.deinit();
    switch (input.request) {
        .call => |call| try self.startCall(input, call),
        .task => |task| try self.startTask(input, task),
    }
}

fn startCall(self: *Running, input: Input, request: @FieldType(Request, "call")) error{OutOfMemory}!void {
    self.scratch = try self.gpa.alloc(u8, request.arguments.len);
    const prepared = Call.prepare(.{ .name = request.name, .input_schema = request.input_schema, .arguments = request.arguments, .caller = request.caller }, self.scratch) catch |err| {
        self.transition(.{ .init_failed = err });
        return;
    };
    switch (input.target) {
        .http => |server| {
            try self.allocateHttp(request.arguments.len);
            self.channel = .{ .http = undefined };
            self.channel.http.init(.{
                .server = server,
                .client = input.client,
                .id = input.id,
                .prepared = prepared,
                .request = self.request,
                .answer = self.answer,
            }) catch |err| {
                self.transition(.{ .init_failed = err });
                return;
            };
        },
        .stdio => |connection| {
            const call = prepared.call;
            const ticket = connection.queue(.{ .call = .{ .name = call.name, .arguments = call.arguments, .caller = call.caller } }) catch |err| {
                self.transition(.{ .init_failed = err });
                return;
            };
            self.channel = .{ .stdio = .{ .connection = connection, .id = ticket } };
        },
    }
    self.transition(.init_ok);
}

fn startTask(self: *Running, input: Input, task: Connection.TaskRequest) error{OutOfMemory}!void {
    switch (input.target) {
        .http => |server| {
            try self.allocateHttp(task.task_id.len);
            self.channel = .{ .http = undefined };
            self.channel.http.initTask(.{
                .server = server,
                .client = input.client,
                .id = input.id,
                .method = task.method,
                .task_id = task.task_id,
                .request = self.request,
                .answer = self.answer,
            }) catch |err| {
                self.transition(.{ .init_failed = err });
                return;
            };
        },
        .stdio => |connection| {
            const ticket = connection.queue(.{ .task = task }) catch |err| {
                self.transition(.{ .init_failed = err });
                return;
            };
            self.channel = .{ .stdio = .{ .connection = connection, .id = ticket } };
        },
    }
    self.transition(.init_ok);
}

fn allocateHttp(self: *Running, payload_bytes: usize) error{OutOfMemory}!void {
    const request_bytes = std.math.add(usize, payload_bytes, request_margin) catch return error.OutOfMemory;
    self.request = try self.gpa.alloc(u8, request_bytes);
    self.answer = pages.mapZeroed(u8, max_answer_bytes) catch return error.OutOfMemory;
}

fn transition(self: *Running, event: State.Event) void {
    const next = State.next(self.state, event);
    if (self.state == .active and next != .active) switch (self.channel) {
        .http => |*http| http.deinit(),
        .stdio => |stream| stream.connection.discard(stream.id, self.observed_ms),
    };
    self.state = next;
}

pub fn deinit(self: *Running) void {
    self.transition(.dropped);
    if (self.received) |*owned| owned.deinit();
    self.received = null;
    pages.unmapZeroed(self.answer);
    self.gpa.free(self.request);
    self.gpa.free(self.scratch);
    self.answer = &.{};
    self.request = &.{};
    self.scratch = &.{};
}

pub fn fd(self: *const Running) std.posix.fd_t {
    return if (self.state == .active and self.channel == .http) self.channel.http.fd() else -1;
}

pub fn events(self: *const Running) i16 {
    return if (self.state == .active and self.channel == .http) self.channel.http.events() else 0;
}

fn ready(descriptor: std.posix.pollfd) bool {
    if (descriptor.fd < 0) return true;
    var fds = [_]std.posix.pollfd{descriptor};
    return (std.posix.poll(&fds, 0) catch 0) != 0;
}

pub fn mayWrite(self: *const Running) bool {
    if (self.state != .active or self.task != null) return false;
    return switch (self.channel) {
        .http => |*http| !http.requestSent() and ready(.{ .fd = http.fd(), .events = http.events(), .revents = 0 }),
        .stdio => |stream| stream.connection.mayAdvanceCall(stream.id) and ready(stream.connection.pollfds()[0]),
    };
}

fn deliveryLoss(self: *Running, cause: Cause, sent: bool, err: anyerror) Step {
    return switch (cause) {
        .arrival => self.finishAnswer(if (sent) .{ .lost = err } else .{ .not_sent = err }),
        .stop => self.finish(.{ .stopped = sent }),
        .timeout => self.finishAnswer(.{ .timed_out = .{ .after_ms = self.timeout_ms, .sent = sent } }),
    };
}

/// Only .write may send a call. The caller holds the Action dispatch handoff for that step.
pub fn step(self: *Running, now_ms: u64, trigger: Trigger) Step {
    self.observed_ms = now_ms;
    switch (self.state) {
        .done => return .waiting,
        .init_failed => |err| return self.deliveryLoss(if (trigger == .stop) .stop else .arrival, false, err),
        .active => {},
    }
    const cause: Cause = if (trigger == .stop) .stop else if (now_ms >= self.deadline_ms) .timeout else .arrival;
    switch (self.channel) {
        .http => |*http| {
            const sent = http.requestSent();
            if (cause != .arrival) return self.deliveryLoss(cause, sent, error.ConnectionLost);
            // A task request is no new effect, so it is written without the dispatch handoff.
            const may_send = trigger == .write or self.task != null;
            if (!may_send and (!sent or !ready(.{ .fd = http.fd(), .events = http.events(), .revents = 0 }))) return .waiting;
            const answer = http.advance() catch |err| return if (err == error.AnswerTooLarge)
                self.finishReply(http.answerPrefix(), .oversized)
            else
                self.deliveryLoss(.arrival, http.requestSent(), err);
            return if (answer) |evidence| self.finishReply(evidence, .complete) else .waiting;
        },
        .stdio => |stream| {
            if (stream.connection.take(stream.id)) |completion| return self.stdioCompletion(completion, if (cause == .stop) .stop else .arrival);
            if (cause != .arrival) {
                stream.connection.cancel(stream.id, now_ms);
                return self.stdioCompletion(stream.connection.take(stream.id).?, cause);
            }
            const progress: Connection.WriteProgress = if (trigger == .write and cause == .arrival)
                stream.connection.advanceCall(stream.id, now_ms)
            else
                .blocked;
            if (stream.connection.take(stream.id)) |completion| return self.stdioCompletion(completion, .arrival);
            return if (progress == .blocked) .waiting else .progress;
        },
    }
}

fn stdioCompletion(self: *Running, completion: Connection.Completion, cause: Cause) Step {
    return switch (completion) {
        .lost => |loss| self.deliveryLoss(cause, loss.delivery == .possibly_sent, error.StdioConnectionLost),
        .reply => |answer| received: {
            self.received = answer;
            break :received self.finishReply(answer.answer(), answer.extent);
        },
    };
}

pub fn deadlineMs(self: *const Running) u64 {
    return self.deadline_ms;
}

pub fn poll(self: *Running, now_ms: u64) ?result_text.Ended {
    if (!@import("builtin").is_test) @compileError("test-only unguarded call driver");
    const observed = self.step(now_ms, .observe);
    if (observed == .ended) return observed.ended.answer;
    if (!self.mayWrite()) return null;
    const written = self.step(now_ms, .write);
    return if (written == .ended) written.ended.answer else null;
}

fn finishReply(self: *Running, answer: reply.Answer, extent: Connection.FrameExtent) Step {
    return self.finishAnswer(switch (extent) {
        .complete => .{ .outcome = if (self.task) |task| reply.readTaskAnswer(answer, task.task_id) else reply.readCallAnswer(answer) },
        .truncated => .{ .truncated = answer },
        .oversized => .{ .oversized = answer },
    });
}

fn finishAnswer(self: *Running, ending: result_text.Ending) Step {
    return self.finish(.{ .answer = .{ .server_name = self.server_name, .ended = ending } });
}

fn finish(self: *Running, ending: Ended) Step {
    self.transition(.ended);
    return .{ .ended = ending };
}

test "EXR-118 a call dropped while active is released: the peer sees it close and the stream is done" {
    const gpa = std.testing.allocator;
    const running = try gpa.create(Running);
    defer gpa.destroy(running);
    var script: Script = .{ .reply = "", .hold_reply = true };
    try script.start();
    defer script.stop();
    {
        try running.start(gpa, testInput(script.port), 0);
        defer running.deinit();
        const Sent = struct {
            running: *Running,
            script: *Script,
            fn check(self: *@This()) !bool {
                try std.testing.expectEqual(null, self.running.poll(1));
                return self.script.request_received.load(.acquire);
            }
        };
        var sent: Sent = .{ .running = running, .script = &script };
        try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), &sent, Sent.check);
    }
    try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), &script.connection_closed, test_poll.isSet);
    try std.testing.expectEqual(@as(std.posix.fd_t, -1), running.fd());
    try std.testing.expectEqual(@as(i16, 0), running.events());
    try std.testing.expectEqual(null, running.poll(1));
}

test "EXR-118 a start that failed before sending is dropped unpolled without leaking its buffers" {
    const gpa = std.testing.allocator;
    const running = try gpa.create(Running);
    defer gpa.destroy(running);
    var input = testInput(1);
    const huge = try gpa.alloc(u8, request_margin * 2);
    defer gpa.free(huge);
    @memset(huge, 's');
    input.request.call.caller.session_id = huge;
    try running.start(gpa, input, 0);
    running.deinit();
    try std.testing.expectEqual(null, running.poll(0));
    try std.testing.expectEqual(@as(usize, 0), running.answer.len);
}

const Script = @import("test_server.zig");
const http1 = @import("http1").request;
const test_poll = @import("test_poll");

fn testInput(port: u16) Input {
    var target = http1.parseTarget("http://127.0.0.1:1/mcp") catch unreachable;
    target.port = port;
    return .{
        .target = .{ .http = .{ .target = target, .bearer_token = "t" } },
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

const Drive = struct {
    running: *Running,
    ended: ?result_text.Ended = null,

    fn step(self: *Drive) !bool {
        self.ended = self.running.poll(1);
        return self.ended != null;
    }
};

fn drive(running: *Running) !result_text.Ended {
    var context: Drive = .{ .running = running };
    try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), &context, Drive.step);
    return context.ended.?;
}

test "Running resolves socket replies and a peer closing after the request" {
    const Case = struct { reply: []const u8, code: result_text.Code };
    const cases = [_]Case{
        .{ .reply = Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"ok\"}]}}"), .code = .succeeded },
        .{ .reply = Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"content\":[],\"isError\":true}}"), .code = .failed },
        .{ .reply = Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"resultType\":\"input_required\",\"isError\":false,\"content\":[]}}"), .code = .indeterminate },
        .{ .reply = Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"resultType\":\"complete\",\"isError\":false,\"content\":\"text\"}}"), .code = .indeterminate },
        .{ .reply = Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":7,\"error\":{\"code\":-32602,\"message\":\"bad\"}}"), .code = .failed },
        .{ .reply = "HTTP/1.1 502 Bad Gateway\r\nContent-Length: 4\r\n\r\ndown", .code = .indeterminate },
        .{ .reply = "HTTP/1.1 403 Forbidden\r\nContent-Length: 4\r\n\r\nnope", .code = .failed },
        .{ .reply = "HTTP/1.1 403 Forbidden\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}", .code = .failed },
        .{ .reply = "HTTP/1.1 502 Bad Gateway\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}", .code = .indeterminate },
        .{ .reply = "HTTP/1.1 502 Bad Gateway\r\nContent-Type: application/json\r\nContent-Length: 64\r\n\r\n{\"jsonrpc\":\"2.0\",\"id\":7,\"error\":{\"code\":-32602,\"message\":\"bad\"}}", .code = .failed },
        .{ .reply = "", .code = .indeterminate },
    };
    const gpa = std.testing.allocator;
    const running = try gpa.create(Running);
    defer gpa.destroy(running);
    for (cases) |case| {
        var script: Script = .{ .reply = case.reply };
        try script.start();
        defer script.stop();
        try running.start(gpa, testInput(script.port), 0);
        defer running.deinit();
        const ended = try drive(running);
        try std.testing.expectEqual(case.code, result_text.classify(ended.ended));
        try std.testing.expectEqualStrings("test", ended.server_name);
        try std.testing.expectEqual(@as(usize, max_answer_bytes), running.answer.len);
        try std.testing.expectEqual(null, running.poll(1));
        try std.testing.expectEqual(@as(std.posix.fd_t, -1), running.fd());
        try std.testing.expectEqual(@as(i16, 0), running.events());
    }
}

test "Running asks an HTTP server about its task without the dispatch handoff and reads the answer as the task's state" {
    const gpa = std.testing.allocator;
    const running = try gpa.create(Running);
    defer gpa.destroy(running);
    const Case = struct { method: @import("message.zig").Task.Method, reply: []const u8, code: result_text.Code };
    for ([_]Case{
        .{ .method = .get, .reply = Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"resultType\":\"complete\",\"taskId\":\"t-1\",\"status\":\"completed\",\"ttlMs\":null,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"ok\"}]}}}"), .code = .succeeded },
        .{ .method = .get, .reply = Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"resultType\":\"complete\",\"taskId\":\"t-1\",\"status\":\"cancelled\",\"ttlMs\":null}}"), .code = .cancelled },
        .{ .method = .get, .reply = Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":7,\"error\":{\"code\":-32602,\"message\":\"unknown task\"}}"), .code = .indeterminate },
        .{ .method = .cancel, .reply = Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"resultType\":\"complete\",\"taskId\":\"t-1\",\"status\":\"cancelled\",\"ttlMs\":null}}"), .code = .cancelled },
    }) |case| {
        var script: Script = .{ .reply = case.reply };
        try script.start();
        defer script.stop();
        var input = testInput(script.port);
        input.request = .{ .task = .{ .method = case.method, .task_id = "t-1" } };
        try running.start(gpa, input, 0);
        defer running.deinit();
        try std.testing.expect(!running.mayWrite());
        const ended = try drive(running);
        try std.testing.expectEqual(case.code, result_text.classify(ended.ended));
        const seen = script.seen[0..script.seen_len];
        try std.testing.expect(std.mem.indexOf(u8, seen, if (case.method == .get) "\"method\":\"tasks/get\"" else "\"method\":\"tasks/cancel\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, seen, "\"taskId\":\"t-1\"") != null);
    }
}

test "Running reports nothing listening as not run and expired unsent calls as not run" {
    const gpa = std.testing.allocator;
    const running = try gpa.create(Running);
    defer gpa.destroy(running);
    const port = try @import("../socket_fixture.zig").refusedPort();
    try running.start(gpa, testInput(port), 0);
    defer running.deinit();
    try std.testing.expectEqual(result_text.Code.spawn_failed, result_text.classify((try drive(running)).ended));
    running.deinit();
    try running.start(gpa, testInput(port), 10);
    try std.testing.expectEqual(@as(u64, 600_010), running.deadlineMs());
    try std.testing.expectEqual(result_text.Code.spawn_failed, result_text.classify(running.poll(running.deadlineMs()).?.ended));
}

test "Running records request preparation failures for the service path" {
    const gpa = std.testing.allocator;
    const running = try gpa.create(Running);
    defer gpa.destroy(running);
    var input = testInput(1);
    const huge = try gpa.alloc(u8, request_margin * 2);
    defer gpa.free(huge);
    @memset(huge, 's');
    input.request.call.caller.session_id = huge;
    try running.start(gpa, input, 0);
    defer running.deinit();
    const ended = running.poll(0).?.ended;
    try std.testing.expectEqual(error.NoRoom, ended.not_sent);
    try std.testing.expectEqual(result_text.Code.spawn_failed, result_text.classify(ended));
}

test "Running deadline cancels a sent call and the holding peer observes close" {
    const gpa = std.testing.allocator;
    const running = try gpa.create(Running);
    defer gpa.destroy(running);
    var script: Script = .{ .reply = "", .hold_reply = true };
    try script.start();
    defer script.stop();
    try running.start(gpa, testInput(script.port), 0);
    defer running.deinit();
    const Sent = struct {
        running: *Running,
        script: *Script,
        fn check(self: *@This()) !bool {
            try std.testing.expectEqual(null, self.running.poll(1));
            return self.script.request_received.load(.acquire);
        }
    };
    var sent: Sent = .{ .running = running, .script = &script };
    try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), &sent, Sent.check);
    try std.testing.expectEqual(result_text.Code.indeterminate, result_text.classify(running.poll(running.deadlineMs()).?.ended));
    try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), &script.connection_closed, test_poll.isSet);
    try std.testing.expectEqual(@as(usize, max_answer_bytes), running.answer.len);
    running.deinit();
    try std.testing.expectEqual(@as(usize, 0), running.answer.len);
}

fn allocationFailureCase(gpa: Allocator) !void {
    const running = try std.testing.allocator.create(Running);
    defer std.testing.allocator.destroy(running);
    try running.start(gpa, testInput(1), 0);
    defer running.deinit();
}

test "Running start releases partial allocations on every OOM" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationFailureCase, .{});
}

test "Running oversized JSON and SSE answers preserve borrowed evidence until release" {
    const gpa = std.testing.allocator;
    const running = try gpa.create(Running);
    defer gpa.destroy(running);
    const response = try gpa.alloc(u8, max_answer_bytes + 1024);
    defer gpa.free(response);
    const Case = struct { prefix: []const u8, code: result_text.Code, status: u16 = 200 };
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
            const body_len = max_answer_bytes + 1;
            try wire.print("HTTP/1.1 {d} Test\r\nContent-Type: {s}\r\nContent-Length: {d}\r\n\r\n", .{ case.status, if (sse) "text/event-stream" else "application/json", body_len + @as(usize, if (sse) 6 else 0) });
            if (sse) try wire.writeAll("data: ");
            try wire.writeAll(case.prefix);
            try wire.splatByteAll('x', body_len - case.prefix.len);
            var script: Script = .{ .reply = wire.buffered() };
            try script.start();
            defer script.stop();
            try running.start(gpa, testInput(script.port), 0);
            defer running.deinit();
            const ended = try drive(running);
            try std.testing.expectEqual(case.code, result_text.classify(ended.ended));
            const answer = switch (ended.ended) {
                .oversized => |value| value,
                else => return error.ExpectedOversized,
            };
            try std.testing.expect(std.mem.indexOf(u8, answer.bytes, case.prefix) != null);
            try std.testing.expect(answer.bytes.len > result_text.excerpt_bytes);
            try std.testing.expectEqual(@as(usize, max_answer_bytes), running.answer.len);
            try std.testing.expectEqual(@as(std.posix.fd_t, -1), running.fd());
            try std.testing.expectEqual(null, running.poll(1));
        }
    }
}
