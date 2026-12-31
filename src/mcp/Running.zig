const std = @import("std");
const utf8_validation = @import("../utf8_validation.zig");
const Connection = @import("Connection.zig");
const reply = @import("reply.zig");
const Call = @import("Call.zig");
const post = @import("post.zig");
const Transport = @import("Transport.zig");
const result_text = @import("result_text.zig");
const output_retention = @import("../output_retention.zig");
const pages = @import("../os/pages.zig");
const Allocator = std.mem.Allocator;
const Running = @This();
const AnswerCapture = @import("AnswerCapture.zig");

pub const window_bytes = @import("http").read_buffer_bytes;
const request_margin = 32 * 1024;

pub const Target = union(enum) { http: Transport.Server, stdio: *Connection };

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
    storage: ?AnswerCapture.Storage = null,
    target: Target,
    client: post.Client,
    request: Request,
    id: u64,
    server_name: []const u8,
    timeout_ms: u64,
};

const State = union(enum) {
    prepared,
    active,
    init_failed: anyerror,
    done,

    const Event = union(enum) {
        allocate_http,
        prepared,
        activate,
        prepared_stdio: Ticket,
        init_failed: anyerror,
        ended,
        dropped,
    };

    fn next(state: State, event: Event) State {
        return switch (event) {
            .allocate_http => .done,
            .prepared => .prepared,
            .activate => if (state == .prepared) .active else state,
            .prepared_stdio => .prepared,
            .init_failed => |err| if (state == .done) .{ .init_failed = err } else state,
            .ended, .dropped => .done,
        };
    }
};

channel: union(enum) { http: Call, stdio: Ticket } = undefined,
received: ?Connection.OwnedReply = null,
capture: ?AnswerCapture = null,
gpa: Allocator,
request: []u8,
request_credit: ?@import("../ScratchBudget.zig").Credit = null,
answer: []u8,
server_name: []const u8,
timeout_ms: u64,
deadline_ms: u64,
observed_ms: u64,
state: State,
task: ?Connection.TaskRequest,

const Ticket = struct { connection: *Connection, id: Connection.Ticket };
const Trigger = enum { observe, write, stop };
const Cause = enum { arrival, timeout, stop };
pub const Ended = union(enum) { answer: result_text.Ended, stopped: bool };
pub const Step = union(enum) {
    waiting,
    progress: enum { partial, accepted },
    ended: Ended,

    pub fn accepted(self: *const Step) bool {
        return self.* == .progress and self.progress == .accepted;
    }
};

pub fn start(self: *Running, gpa: Allocator, input: Input, now_ms: u64) error{OutOfMemory}!void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    try self.prepare(gpa, arena.allocator(), input, now_ms);
    self.activate(now_ms);
}

pub fn prepare(self: *Running, gpa: Allocator, arena: Allocator, input: Input, now_ms: u64) error{OutOfMemory}!void {
    self.* = .{
        .gpa = gpa,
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
    const prepared: ?Call.Prepared = switch (input.request) {
        .task => null,
        .call => |call| prepared: {
            const scratch = try arena.alloc(u8, call.arguments.len);
            break :prepared Call.prepare(.{ .name = call.name, .input_schema = call.input_schema, .arguments = call.arguments, .caller = call.caller }, scratch) catch |err| {
                self.transition(.{ .init_failed = err });
                return;
            };
        },
    };
    switch (input.target) {
        .http => |server| {
            const payload_bytes = switch (input.request) {
                .call => |call| call.arguments.len,
                .task => |task| task.task_id.len,
            };
            if (input.storage) |owner| {
                self.request_credit = .init(owner.budget);
                if (payload_bytes > window_bytes and !self.request_credit.?.reserve(payload_bytes)) {
                    self.transition(.{ .init_failed = error.ScratchCapacityExceeded });
                    return;
                }
            }
            try self.allocateHttp(input.storage, payload_bytes);
            self.transition(.allocate_http);
            const http = &self.channel.http;
            const begun = switch (input.request) {
                .call => http.init(.{ .server = server, .client = input.client, .id = input.id, .prepared = prepared.?, .request = self.request, .answer = self.answer }),
                .task => |task| http.initTask(.{ .server = server, .client = input.client, .id = input.id, .method = task.method, .task_id = task.task_id, .request = self.request, .answer = self.answer }),
            };
            begun catch |err| {
                self.transition(.{ .init_failed = err });
                return;
            };
            http.description = null;
            if (self.capture) |*capture| http.current.capture = capture;
        },
        .stdio => |connection| {
            const request: Connection.Request = switch (input.request) {
                .call => .{ .call = .{ .name = prepared.?.call.name, .arguments = prepared.?.call.arguments, .caller = prepared.?.call.caller } },
                .task => |task| .{ .task = task },
            };
            const ticket = connection.prepare(request, input.storage) catch |err| {
                self.transition(.{ .init_failed = err });
                return;
            };
            return self.transition(.{ .prepared_stdio = .{ .connection = connection, .id = ticket } });
        },
    }
    self.transition(.prepared);
}

pub fn activate(self: *Running, now_ms: u64) void {
    self.deadline_ms = now_ms +| self.timeout_ms;
    self.observed_ms = now_ms;
    if (self.state == .prepared and self.channel == .stdio) {
        const stream = self.channel.stdio;
        stream.connection.activate(stream.id);
    }
    self.transition(.activate);
}

fn allocateHttp(self: *Running, storage: ?AnswerCapture.Storage, payload_bytes: usize) error{OutOfMemory}!void {
    const request_bytes = std.math.add(usize, payload_bytes, request_margin) catch return error.OutOfMemory;
    self.request = try self.gpa.alloc(u8, request_bytes);
    self.answer = pages.mapZeroed(u8, window_bytes) catch return error.OutOfMemory;
    if (storage) |owner| self.capture = .init(owner, self.answer, 0);
}

fn transition(self: *Running, event: State.Event) void {
    const next = State.next(self.state, event);
    switch (event) {
        .allocate_http => self.channel = .{ .http = undefined },
        .prepared_stdio => |ticket| self.channel = .{ .stdio = ticket },
        else => {},
    }
    if ((self.state == .active or self.state == .prepared) and next == .done) switch (self.channel) {
        .http => |*http| http.deinit(),
        .stdio => |stream| stream.connection.discard(stream.id, self.observed_ms),
    };
    self.state = next;
}

pub fn deinit(self: *Running) void {
    self.transition(.dropped);
    if (self.received) |*owned| owned.deinit();
    self.received = null;
    if (self.capture) |*capture| capture.reset();
    self.capture = null;
    pages.unmapZeroed(self.answer);
    self.gpa.free(self.request);
    if (self.request_credit) |*credit| credit.releaseUnused();
    self.answer = &.{};
    self.request = &.{};
}

pub fn holdsRequest(self: *const Running) bool {
    return self.state == .active and self.channel == .http;
}

fn ready(descriptor: std.posix.pollfd) bool {
    if (descriptor.fd < 0) return true;
    var fds = [_]std.posix.pollfd{descriptor};
    return (std.posix.poll(&fds, 0) catch 0) != 0;
}

pub fn mayWrite(self: *const Running) bool {
    if (self.state != .active or self.task != null) return false;
    return switch (self.channel) {
        .http => |*http| !http.launched(),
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

pub fn step(self: *Running, now_ms: u64, trigger: Trigger) Step {
    self.observed_ms = now_ms;
    switch (self.state) {
        .done, .prepared => return .waiting,
        .init_failed => |err| return self.deliveryLoss(if (trigger == .stop) .stop else .arrival, false, err),
        .active => {},
    }
    const cause: Cause = if (trigger == .stop) .stop else if (now_ms >= self.deadline_ms) .timeout else .arrival;
    switch (self.channel) {
        .http => |*http| {
            const may_send = trigger == .write or self.task != null;
            const launching = cause == .arrival and !http.launched();
            if (launching and !may_send) return .waiting;
            const next = if (cause == .arrival) http.advance() else http.takeReceived();
            const answer = next catch |err| return self.httpFailure(cause, err);
            const evidence = answer orelse {
                if (cause != .arrival) return self.httpFailure(cause, error.ConnectionLost);
                if (self.task == null and http.takeSubmission()) return .{ .progress = .accepted };
                if (launching and self.task == null) return .{ .progress = .partial };
                return .waiting;
            };
            if (evidence.interruption != null) return self.interrupted(evidence, cause);
            return self.finishReply(evidence, .complete);
        },
        .stdio => |stream| {
            if (stream.connection.take(stream.id)) |completion| return self.stdioCompletion(completion, if (cause == .stop) .stop else .arrival);
            if (cause != .arrival) {
                stream.connection.cancel(stream.id, now_ms);
                return self.stdioCompletion(stream.connection.take(stream.id).?, cause);
            }
            if (trigger != .write or !stream.connection.mayAdvanceCall(stream.id)) return .waiting;
            const progress = stream.connection.advanceCall(stream.id, now_ms);
            if (stream.connection.take(stream.id)) |completion| return self.stdioCompletion(completion, .arrival);
            return switch (progress) {
                .blocked => .waiting,
                .pending => .{ .progress = .partial },
                .sent => .{ .progress = .accepted },
                .ended => self.deliveryLoss(.arrival, true, error.StdioConnectionLost),
            };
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

fn httpFailure(self: *Running, cause: Cause, err: Call.Error) Step {
    const http = &self.channel.http;
    if (err == error.AnswerTooLarge) {
        const prefix = http.answerPrefix();
        if (cause == .arrival or self.definiteCall(prefix)) return self.finishReply(prefix, .oversized);
    }
    if (cause == .timeout) {
        const prefix = http.current.interrupted(error.Timeout) catch http.answerPrefix();
        if (prefix) |evidence| return self.interrupted(evidence, cause);
    }
    return self.deliveryLoss(cause, http.requestSent(), err);
}

fn definiteCall(self: *const Running, answer: reply.Answer) bool {
    return self.task == null and reply.judgeCall(answer) != .indeterminate;
}

fn interrupted(self: *Running, answer: reply.Answer, cause: Cause) Step {
    const keep = switch (cause) {
        .stop => self.definiteCall(answer),
        .arrival, .timeout => self.task == null or reply.accessDenied(answer.status),
    };
    if (!keep) return self.deliveryLoss(cause, self.channel.http.requestSent(), answer.interruption orelse error.AnswerTooLarge);
    return self.finishReply(answer, if (answer.interruption != null) .truncated else .oversized);
}

fn finishReply(self: *Running, answer: reply.Answer, extent: Connection.FrameExtent) Step {
    const ending: result_text.Ending = if (self.task) |task|
        .{ .outcome = reply.readTaskAnswer(answer, task.task_id) }
    else switch (extent) {
        .complete => .{ .outcome = reply.readCallAnswer(answer) },
        .truncated => .{ .truncated = answer },
        .oversized => .{ .oversized = answer },
    };
    return self.finishAnswer(ending);
}

fn finishAnswer(self: *Running, ending: result_text.Ending) Step {
    const missing: ?result_text.Missing = if (self.state == .active and self.channel == .http) missingOf(&self.channel.http.current) else null;
    return self.finish(.{ .answer = .{ .server_name = self.server_name, .ended = ending, .missing = missing } });
}

fn missingOf(request: *@import("Request.zig")) ?result_text.Missing {
    if (request.auth == null or request.authRefusal() != .insufficient_scope) return null;
    return .of(request.challenge.?.scope);
}

fn finish(self: *Running, ending: Ended) Step {
    self.transition(.ended);
    return .{ .ended = ending };
}

test "EXR-118 launch arbitration keeps an HTTP call inert until activation and releases a revoked preparation" {
    const gpa = std.testing.allocator;
    const transport = try testTransport();
    defer freeTransport(transport);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const running = try gpa.create(Running);
    defer gpa.destroy(running);
    try running.prepare(gpa, arena.allocator(), testInput(transport, 1), 0);
    defer running.deinit();
    try std.testing.expect(!running.mayWrite());
    try std.testing.expect(running.step(1, .write) == .waiting);
    try std.testing.expect(!running.channel.http.launched());
}

test "HTTP invocation submission waits through connection setup, releases before reply and closes on drop" {
    const gpa = std.testing.allocator;
    const transport = try testTransport();
    defer freeTransport(transport);
    const running = try gpa.create(Running);
    defer gpa.destroy(running);
    var script: Script = .{ .reply = "", .hold_reply = true };
    try script.start();
    defer script.stop();
    {
        try running.start(gpa, testInput(transport, script.port), 0);
        defer running.deinit();
        try std.testing.expect(running.step(1, .observe) == .waiting);
        try std.testing.expectEqual(Step{ .progress = .partial }, running.step(1, .write));
        try std.testing.expect(!running.mayWrite());
        const Submission = struct {
            fn check(call: *Running) !bool {
                const outcome = call.step(1, .observe);
                try std.testing.expect(outcome != .ended);
                return outcome.accepted();
            }
        };
        try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), running, Submission.check);
        try std.testing.expect(running.step(1, .observe) == .waiting);
        try waitForSend(running, &script);
    }
    try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), &script.connection_closed, test_poll.isSet);
    try std.testing.expect(!running.holdsRequest());
    try std.testing.expectEqual(null, running.poll(1));
}

test "EXR-118 a start that failed before sending is dropped unpolled without leaking its buffers" {
    const gpa = std.testing.allocator;
    const transport = try testTransport();
    defer freeTransport(transport);
    const running = try gpa.create(Running);
    defer gpa.destroy(running);
    var input = testInput(transport, 1);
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
const test_poll = @import("test_poll");

fn testTransport() !*Transport {
    const transport = try std.testing.allocator.create(Transport);
    errdefer std.testing.allocator.destroy(transport);
    try transport.init(std.testing.allocator, std.testing.io, .{});
    return transport;
}

fn freeTransport(transport: *Transport) void {
    transport.deinit();
    std.testing.allocator.destroy(transport);
}

fn testInput(transport: *Transport, port: u16) Input {
    return .{
        .target = .{ .http = transport.testingServer(port, "t") catch unreachable },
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
    const transport = try testTransport();
    defer freeTransport(transport);
    const running = try gpa.create(Running);
    defer gpa.destroy(running);
    for (cases) |case| {
        var script: Script = .{ .reply = case.reply };
        try script.start();
        defer script.stop();
        try running.start(gpa, testInput(transport, script.port), 0);
        defer running.deinit();
        const ended = try drive(running);
        try std.testing.expectEqual(case.code, result_text.classify(ended.ended));
        try std.testing.expectEqualStrings("test", ended.server_name);
        try std.testing.expectEqual(@as(usize, window_bytes), running.answer.len);
        try std.testing.expectEqual(null, running.poll(1));
        try std.testing.expect(!running.holdsRequest());
    }
}

test "Running asks an HTTP server about its task without the dispatch handoff and reads the answer as the task's state" {
    const gpa = std.testing.allocator;
    const transport = try testTransport();
    defer freeTransport(transport);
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
        var input = testInput(transport, script.port);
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
    const transport = try testTransport();
    defer freeTransport(transport);
    const running = try gpa.create(Running);
    defer gpa.destroy(running);
    const port = try @import("../socket_fixture.zig").refusedPort();
    try running.start(gpa, testInput(transport, port), 0);
    defer running.deinit();
    try std.testing.expectEqual(result_text.Code.spawn_failed, result_text.classify((try drive(running)).ended));
    running.deinit();
    try running.start(gpa, testInput(transport, port), 10);
    try std.testing.expectEqual(@as(u64, 600_010), running.deadlineMs());
    try std.testing.expectEqual(result_text.Code.spawn_failed, result_text.classify(running.poll(running.deadlineMs()).?.ended));
}

test "Running records request preparation failures for the service path" {
    const gpa = std.testing.allocator;
    const transport = try testTransport();
    defer freeTransport(transport);
    const running = try gpa.create(Running);
    defer gpa.destroy(running);
    var input = testInput(transport, 1);
    const huge = try gpa.alloc(u8, request_margin * 2);
    defer gpa.free(huge);
    @memset(huge, 's');
    input.request.call.caller.session_id = huge;
    try running.start(gpa, input, 0);
    defer running.deinit();
    const outcome = running.step(0, .write);
    try std.testing.expect(!outcome.accepted());
    const ended = outcome.ended.answer.ended;
    try std.testing.expectEqual(error.NoRoom, ended.not_sent);
    try std.testing.expectEqual(result_text.Code.spawn_failed, result_text.classify(ended));
}

fn waitForSend(running: *Running, script: *Script) !void {
    const Sent = struct {
        running: *Running,
        script: *Script,
        fn check(self: *@This()) !bool {
            try std.testing.expectEqual(null, self.running.poll(1));
            return self.script.requests.load(.acquire) != 0;
        }
    };
    var sent: Sent = .{ .running = running, .script = script };
    try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), &sent, Sent.check);
}

fn waitForSibling(driver: *Running, target: *Running, open_body_bytes: ?usize) !void {
    const Collect = struct {
        driver: *Running,
        target: *Running,
        open_body_bytes: ?usize,

        fn check(self: @This()) !bool {
            try std.testing.expectEqual(null, self.driver.poll(1));
            const request = &self.target.channel.http.current;
            if (self.open_body_bytes) |size| return request.received > size;
            return request.exchange.stream.end() != null;
        }
    };
    const collect: Collect = .{ .driver = driver, .target = target, .open_body_bytes = open_body_bytes };
    try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), collect, Collect.check);
}

test "Running preserves a sibling's received HTTP reply across stop and deadline without completing partial replies" {
    const gpa = std.testing.allocator;
    const transport = try testTransport();
    defer freeTransport(transport);
    var peer: Script = .{ .reply = "", .hold_reply = true };
    try peer.start();
    defer peer.stop();
    var driver: Running = undefined;
    try driver.start(gpa, testInput(transport, peer.port), 0);
    defer driver.deinit();
    try waitForSend(&driver, &peer);

    const success = "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"kept\"}]}}";
    const events = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: 999\r\n\r\n";
    const progress = "data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":7,\"progress\":1}}\n\n";
    const final = progress ++ "data: " ++ success ++ "\n\n";
    const progress_only = std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\n\r\n{s}", .{ progress.len, progress });
    const partial = "{\"jsonrpc\":";
    const short = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 999\r\n\r\n" ++ partial;
    const cut = "HTTP/1.1 502 Bad Gateway\r\nContent-Type: application/json\r\nContent-Length: 99\r\n\r\n";
    const large = "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"resultType\":\"complete\",\"isError\":";
    const text = ",\"content\":[{\"type\":\"text\",\"text\":\"";
    const Case = struct {
        response: []const u8,
        open_bytes: ?usize = null,
        code: result_text.Code,
        retained: ?result_text.Ending = null,

        fn oversized(comptime prefix: []const u8, code: result_text.Code) @This() {
            const padding: [window_bytes + 1 - prefix.len]u8 = @splat('x');
            const body = prefix ++ padding;
            return .{
                .response = Script.jsonReply(body),
                .code = code,
                .retained = .{ .oversized = .{ .id = 7, .extent = .cut, .bytes = body[0..window_bytes] } },
            };
        }
    };
    for ([_]Case{
        .{ .response = Script.jsonReply(success), .code = .succeeded },
        .{ .response = Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":7,\"error\":{\"code\":-32000,\"message\":\"broken\"}}"), .code = .failed },
        .{ .response = events ++ final, .open_bytes = final.len, .code = .succeeded },
        .{ .response = events ++ progress, .open_bytes = progress.len, .code = .indeterminate },
        .{ .response = progress_only, .code = .indeterminate },
        .{ .response = short, .open_bytes = partial.len, .code = .indeterminate },
        .{ .response = short, .code = .indeterminate },
        .{ .response = cut ++ success, .code = .succeeded, .retained = .{ .truncated = .{ .id = 7, .status = 502, .extent = .cut, .interruption = error.ConnectionLost, .bytes = success } } },
        Case.oversized(large ++ "false" ++ text, .succeeded),
        Case.oversized(large ++ "true" ++ text, .failed),
        Case.oversized("{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"", .indeterminate),
    }) |case| for ([_]Cause{ .arrival, .stop, .timeout }) |cause| {
        if (cause == .arrival and case.retained == null) continue;
        var script: Script = .{ .reply = "", .gate_request = 1 };
        try script.start();
        defer script.stop();
        var target: Running = undefined;
        try target.start(gpa, testInput(transport, script.port), 0);
        defer target.deinit();
        try waitForSend(&target, &script);
        try std.testing.expect(if (case.open_bytes == null) script.releaseGated(case.response) else script.sendGated(case.response));
        try waitForSibling(&driver, &target, case.open_bytes);
        const now = if (cause == .timeout) target.deadlineMs() else 1;
        const ended = target.step(now, if (cause == .stop) .stop else .observe).ended;
        if (case.code == .indeterminate and cause == .stop) {
            try std.testing.expectEqualDeep(Ended{ .stopped = true }, ended);
        } else {
            try std.testing.expect(ended == .answer);
            const ending = ended.answer.ended;
            try std.testing.expectEqual(case.code, result_text.classify(ending));
            if (case.code == .indeterminate and cause == .timeout) {
                try std.testing.expect(ending == .truncated);
                if (case.retained) |expected| try std.testing.expectEqualStrings(expected.oversized.bytes, ending.truncated.bytes);
            } else if (case.retained) |expected| {
                try std.testing.expectEqualDeep(expected, ending);
            } else if (case.code == .failed) {
                try std.testing.expectEqualStrings("broken", ending.outcome.server_error.message);
            } else try std.testing.expectEqualStrings("[{\"type\":\"text\",\"text\":\"kept\"}]", ending.outcome.result.content);
        }
        try std.testing.expectEqual(.waiting, target.step(now, .observe));
        try std.testing.expectEqual(1, script.requests.load(.acquire));
    };
}

const PollCase = enum { unsent, sent, stop, sibling };

fn pollFailure(case: PollCase) !void {
    const gpa = std.testing.allocator;
    const transport = try testTransport();
    defer freeTransport(transport);
    const engine = @import("http").test_access.engineOf(&transport.client);
    var other: Script = .{ .reply = "", .gate_request = 1 };
    try other.start();
    defer other.stop();
    var sibling: Running = undefined;
    try sibling.start(gpa, testInput(transport, other.port), 0);
    defer sibling.deinit();
    try waitForSend(&sibling, &other);
    var peer: Script = .{ .reply = "", .hold_reply = true };
    try peer.start();
    defer peer.stop();
    var running: Running = undefined;
    try running.start(gpa, testInput(transport, peer.port), 0);
    defer running.deinit();
    if (case != .unsent) try waitForSend(&running, &peer);
    if (case == .sibling) {
        try std.testing.expect(other.releaseGated(Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"content\":[]}}")));
        try waitForSibling(&running, &sibling, null);
    }
    engine.fail_poll = true;
    if (case == .sibling) {
        try std.testing.expectEqual(result_text.Code.succeeded, result_text.classify(sibling.poll(1).?.ended));
    }
    if (case == .stop) {
        try std.testing.expect(running.step(1, .stop).ended.stopped);
    } else {
        const expected: result_text.Ending = if (case == .unsent) .{ .not_sent = error.PollFailed } else .{ .lost = error.PollFailed };
        const answer = running.poll(1) orelse return error.MissingPollFailure;
        try std.testing.expectEqualDeep(expected, answer.ended);
    }
    try std.testing.expect(!running.holdsRequest());
    try std.testing.expectEqual(null, running.poll(running.deadlineMs()));
    if (case != .sibling) try std.testing.expect(sibling.step(1, .stop).ended.stopped);
    if (case != .unsent) try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), &peer.connection_closed, test_poll.isSet);
}

test "Running poll failure preserves delivery, cancellation and collected sibling replies" {
    for (std.enums.values(PollCase)) |case| try pollFailure(case);
}

test "Running deadline cancels a sent call and the holding peer observes close" {
    const gpa = std.testing.allocator;
    const transport = try testTransport();
    defer freeTransport(transport);
    const running = try gpa.create(Running);
    defer gpa.destroy(running);
    var script: Script = .{ .reply = "", .hold_reply = true };
    try script.start();
    defer script.stop();
    try running.start(gpa, testInput(transport, script.port), 0);
    defer running.deinit();
    try waitForSend(running, &script);
    try std.testing.expectEqual(result_text.Code.indeterminate, result_text.classify(running.poll(running.deadlineMs()).?.ended));
    try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), &script.connection_closed, test_poll.isSet);
    try std.testing.expectEqual(@as(usize, window_bytes), running.answer.len);
    running.deinit();
    try std.testing.expectEqual(@as(usize, 0), running.answer.len);
}

fn allocationFailureCase(gpa: Allocator) !void {
    const transport = try testTransport();
    defer freeTransport(transport);
    const running = try std.testing.allocator.create(Running);
    defer std.testing.allocator.destroy(running);
    try running.start(gpa, testInput(transport, 1), 0);
    defer running.deinit();
}

test "Running start releases partial allocations on every OOM" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationFailureCase, .{});
}

test "Running oversized JSON and SSE answers preserve borrowed evidence until release" {
    const gpa = std.testing.allocator;
    const transport = try testTransport();
    defer freeTransport(transport);
    const running = try gpa.create(Running);
    defer gpa.destroy(running);
    const response = try gpa.alloc(u8, window_bytes + 1024);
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
            const body_len = window_bytes + 1;
            try wire.print("HTTP/1.1 {d} Test\r\nContent-Type: {s}\r\nContent-Length: {d}\r\n\r\n", .{ case.status, if (sse) "text/event-stream" else "application/json", body_len + @as(usize, if (sse) 6 else 0) });
            if (sse) try wire.writeAll("data: ");
            try wire.writeAll(case.prefix);
            try wire.splatByteAll('x', body_len - case.prefix.len);
            var script: Script = .{ .reply = wire.buffered() };
            try script.start();
            defer script.stop();
            try running.start(gpa, testInput(transport, script.port), 0);
            defer running.deinit();
            const ended = try drive(running);
            try std.testing.expectEqual(case.code, result_text.classify(ended.ended));
            const answer = switch (ended.ended) {
                .oversized => |value| value,
                else => return error.ExpectedOversized,
            };
            try std.testing.expect(std.mem.indexOf(u8, answer.bytes, case.prefix) != null);
            try std.testing.expect(answer.bytes.len > result_text.excerpt_bytes);
            try std.testing.expectEqual(@as(usize, window_bytes), running.answer.len);
            try std.testing.expect(!running.holdsRequest());
            try std.testing.expectEqual(null, running.poll(1));
        }
    }
}

test "MCP large HTTP requests cannot overdraw shared scratch and return it on shutdown" {
    const gpa = std.testing.allocator;
    const transport = try testTransport();
    defer freeTransport(transport);
    const payload = try gpa.alloc(u8, window_bytes + 1);
    defer gpa.free(payload);
    @memset(payload, 'x');
    const arguments = try std.fmt.allocPrint(gpa, "{{\"q\":\"{s}\"}}", .{payload});
    defer gpa.free(arguments);
    var used: std.atomic.Value(u64) = .init(0);
    var input = testInput(transport, 1);
    input.storage = .{ .io = std.testing.io, .directory = "", .budget = .{ .used = &used, .limit = arguments.len }, .action = 1 };
    input.request.call.arguments = arguments;
    {
        var first: Running = undefined;
        try first.start(gpa, input, 0);
        defer first.deinit();
        try std.testing.expect(first.holdsRequest());
        try std.testing.expectEqual(arguments.len, used.load(.acquire));
        var second: Running = undefined;
        try second.start(gpa, input, 0);
        defer second.deinit();
        try std.testing.expectEqual(error.ScratchCapacityExceeded, second.step(0, .observe).ended.answer.ended.not_sent);
        try std.testing.expectEqual(arguments.len, used.load(.acquire));
    }
    try std.testing.expectEqual(0, used.load(.acquire));
}

test "Running keeps interrupted HTTP task polls retryable" {
    const transport = try testTransport();
    defer freeTransport(transport);
    var script: Script = .{ .reply = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 99\r\n\r\n{}" };
    try script.start();
    defer script.stop();
    var input = testInput(transport, script.port);
    input.request = .{ .task = .{ .method = .get, .task_id = "t-1" } };
    var running: Running = undefined;
    try running.start(std.testing.allocator, input, 0);
    defer running.deinit();
    try std.testing.expect((try drive(&running)).ended == .lost);
}

test "Running interrupted HTTP answers preserve deadline refusal and short framing" {
    const transport = try testTransport();
    defer freeTransport(transport);
    const body = "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"content\":[]}}";
    for ([_]enum { call, poll, short }{ .call, .poll, .short }) |case| {
        const deadline = case != .short;
        var script: Script = .{ .reply = if (deadline) "HTTP/1.1 403 Forbidden\r\nContent-Length: 99\r\n\r\n" else "HTTP/1.1 502 Bad Gateway\r\nContent-Type: application/json\r\nContent-Length: 99\r\n\r\n" ++ body, .gate_request = if (deadline) 1 else 0 };
        try script.start();
        defer script.stop();
        var running: Running = undefined;
        var input = testInput(transport, script.port);
        if (case == .poll) input.request = .{ .task = .{ .method = .get, .task_id = "t" } };
        try running.start(std.testing.allocator, input, 0);
        defer running.deinit();
        if (deadline) {
            try waitForSend(&running, &script);
            try std.testing.expect(script.sendGated(script.reply));
            for (0..1000) |_| {
                try std.testing.expectEqual(null, running.poll(1));
                if (running.channel.http.current.received != 0) break;
                transport.wait(10);
            } else return error.NoHead;
            const answer = running.poll(running.deadlineMs()).?;
            const ended = answer.ended;
            try std.testing.expectEqual(if (case == .poll) result_text.Code.indeterminate else result_text.Code.failed, result_text.classify(ended));
            const partial = if (case == .poll) ended.outcome.task_lost.refused else ended.truncated;
            try std.testing.expectEqual(.cut, partial.extent);
            try std.testing.expectEqual(403, partial.status);
            try std.testing.expectEqual(error.Timeout, partial.interruption.?);
        } else {
            const ended = (try drive(&running)).ended;
            try std.testing.expect(ended == .truncated);
            try std.testing.expect(ended.truncated.interruption != null);
            try std.testing.expectEqual(502, ended.truncated.status);
            try std.testing.expectEqualStrings(body, ended.truncated.bytes);
            try std.testing.expectEqual(.cut, ended.truncated.extent);
            try std.testing.expectEqual(result_text.Code.succeeded, result_text.classify(ended));
        }
    }
}

test "Running settles an oversized task poll with its prefix and retries one that times out unless refused" {
    const transport = try testTransport();
    defer freeTransport(transport);
    const task =
        \\{"jsonrpc":"2.0","id":7,"result":{"resultType":"complete","taskId":"t","status":"working","ttlMs":null}}
    ;
    const padding: [window_bytes + 1 - task.len]u8 = @splat(' ');
    const body = task ++ padding;
    const poll_next = @import("../mcp_task_poll.zig");
    const Case = struct { status: u16, stall: bool };
    inline for ([_]Case{
        .{ .status = 403, .stall = true },
        .{ .status = 200, .stall = true },
        .{ .status = 200, .stall = false },
    }) |case| {
        const header = std.fmt.comptimePrint("HTTP/1.1 {d} Test\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n", .{ case.status, body.len + @as(usize, @intFromBool(case.stall)) });
        var script: Script = .{ .reply = header ++ body, .gate_request = @intFromBool(case.stall) };
        try script.start();
        defer script.stop();
        var used: std.atomic.Value(u64) = .init(0);
        var input = testInput(transport, script.port);
        input.request = .{ .task = .{ .method = .get, .task_id = "t" } };
        input.storage = .{ .io = std.testing.io, .directory = "", .action = 1, .budget = .{ .used = &used, .limit = window_bytes } };
        var running: Running = undefined;
        try running.start(std.testing.allocator, input, 0);
        defer running.deinit();
        const ended = if (case.stall) stalled: {
            try waitForSend(&running, &script);
            try std.testing.expect(script.sendGated(script.reply));
            for (0..1000) |_| {
                try std.testing.expectEqual(null, running.poll(1));
                if (running.capture.?.progress().received == body.len) break;
                transport.wait(10);
            } else return error.NoBody;
            break :stalled running.poll(running.deadlineMs()).?.ended;
        } else (try drive(&running)).ended;
        try std.testing.expectEqual(result_text.Code.indeterminate, result_text.classify(ended));
        if (case.status == 403) {
            const refusal = ended.outcome.task_lost.refused;
            try std.testing.expectEqual(case.status, refusal.status);
            try std.testing.expectEqual(.cut, refusal.extent);
        } else if (case.stall) {
            try std.testing.expect(ended == .timed_out);
            try std.testing.expectEqual(.retry, poll_next.after(.poll, ended, null));
        } else {
            try std.testing.expect(std.mem.startsWith(u8, ended.outcome.task_lost.oversized.bytes, task));
            try std.testing.expectEqual(.settle, poll_next.after(.poll, ended, null));
        }
    }
}
