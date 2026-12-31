const std = @import("std");
const Exchange = @import("Exchange.zig");
const Transport = @import("Transport.zig");
const post = @import("post.zig");
const EventStream = @import("EventStream.zig");
const reply = @import("reply.zig");
const Challenge = @import("../oauth/challenge.zig").Challenge;

const Request = @This();
const Refusal = enum { unauthorized, insufficient_scope };
const AnswerCapture = @import("AnswerCapture.zig");

pub const Error = Exchange.Error || reply.Invalid || @import("../codecs/json_document.zig").Error || error{
    OutOfMemory,
    InvalidRequest,
    AnswerTooLarge,
    NoAnswer,
};

pub const Outcome = union(enum) {
    waiting,
    answered: reply.Message,
    failed: Failed,
    interrupted: reply.Answer,
};

pub const Failed = struct {
    status: u16,
    body: []const u8,
    challenge: ?Challenge,
};

const Reading = union(enum) {
    head,
    body: struct { kind: reply.Body, status: u16 },
    failed: u16,
};

exchange: Exchange,
auth: ?Transport.Authorization,
id: u64,
reading: Reading,
stream: EventStream,
challenge: ?Challenge,
answer: std.Io.Writer,
capture: ?*AnswerCapture,
received: usize,
pending: ?(Error!Outcome),

pub fn init(self: *Request, server: Transport.Server, request: post.Request, id: u64, buffer: []u8) error{ OutOfMemory, InvalidRequest }!void {
    self.auth = server.auth;
    self.id = id;
    self.received = 0;
    self.reading = .head;
    self.stream = .{};
    self.challenge = null;
    self.answer = .fixed(buffer);
    self.capture = null;
    self.pending = null;
    try self.exchange.init(server, request, consume);
}

pub fn deinit(self: *Request) void {
    if (self.auth) |auth| if (self.authRefusal() == .unauthorized) auth.report();
    self.exchange.deinit();
}

pub fn authRefusal(self: *Request) ?Refusal {
    if (self.exchange.takeHead()) |head| self.takeHead(head);
    if (self.reading != .failed) return null;
    if (self.reading.failed == 401) return .unauthorized;
    if (self.reading.failed != 403) return null;
    const challenge = self.challenge orelse return null;
    return if (challenge.refusal == .insufficient_scope) .insufficient_scope else null;
}

pub fn launched(self: *const Request) bool {
    return self.exchange.launched();
}

pub fn takeSubmission(self: *Request) bool {
    return self.exchange.takeSubmission();
}

pub fn requestSent(self: *const Request) bool {
    return self.exchange.requestSent();
}

pub fn answerEvidence(self: *const Request, extent: reply.Extent) reply.Answer {
    return switch (self.reading) {
        .head => unreachable,
        .body => |body| .{ .bytes = self.evidence(), .id = self.id, .status = body.status, .format = body.kind, .extent = extent },
        .failed => |status| .{ .bytes = self.evidence(), .id = self.id, .status = status, .format = null, .extent = extent },
    };
}

pub fn interrupted(self: *Request, cause: anyerror) error{AnswerTooLarge}!?reply.Answer {
    if (self.exchange.takeHead()) |head| self.takeHead(head);
    if (self.reading == .head) return null;
    try self.seal();
    var answer = self.answerEvidence(.cut);
    answer.interruption = cause;
    return answer;
}

pub fn advance(self: *Request) Error!Outcome {
    if (self.pending == null) self.exchange.pump() catch |err| {
        if (self.pending == null) return self.transportFailure(err);
    };
    return self.takeReceived();
}

pub fn takeReceived(self: *Request) Error!Outcome {
    return self.receiveInner() catch |err| {
        self.seal() catch return error.AnswerTooLarge;
        if (err == error.AnswerTooLarge) return err;
        return switch (self.reading) {
            .failed => |status| .{ .failed = self.failed(status) },
            .body => |body| if (body.status >= 400)
                .{ .failed = self.failed(body.status) }
            else
                return err,
            .head => return err,
        };
    };
}

fn takeHead(self: *Request, head: Exchange.Head) void {
    self.received += 1;
    self.challenge = head.challenge;
    self.reading = switch (head.reading) {
        .body => |body| .{ .body = .{ .kind = body, .status = head.status } },
        .failed => |status| .{ .failed = status },
    };
}

fn consume(exchange: *Exchange, bytes: []const u8) void {
    const self: *Request = @fieldParentPtr("exchange", exchange);
    if (self.pending != null) return;
    if (exchange.takeHead()) |head| self.takeHead(head);
    const outcome = self.take(bytes) catch |err| {
        self.pending = err;
        return;
    };
    if (outcome) |answer| self.pending = answer;
}

fn receiveInner(self: *Request) Error!Outcome {
    if (self.pending) |pending| return pending;
    if (self.exchange.takeHead()) |head| self.takeHead(head);
    const done = self.exchange.ended() catch |err| return self.transportFailure(err);
    return if (done) self.ended() else .waiting;
}

fn transportFailure(self: *Request, err: Exchange.Error) Error!Outcome {
    if (err == error.AnswerTooLarge) return err;
    return .{ .interrupted = try self.interrupted(err) orelse return err };
}

fn evidence(self: *const Request) []const u8 {
    const capture = self.capture orelse return self.answer.buffered();
    return capture.progress().prefix;
}

fn seal(self: *Request) error{AnswerTooLarge}!void {
    const capture = self.capture orelse return;
    _ = capture.finish() catch return error.AnswerTooLarge;
}

fn take(self: *Request, bytes: []const u8) Error!?Outcome {
    self.received +%= bytes.len;
    const writer = if (self.capture) |capture| capture.sink() else &self.answer;
    if (self.reading != .body or self.reading.body.kind == .json) {
        const count = if (self.capture != null) bytes.len else @min(writer.unusedCapacityLen(), bytes.len);
        writer.writeAll(bytes[0..count]) catch return error.AnswerTooLarge;
        if (count < bytes.len) return error.AnswerTooLarge;
        return null;
    }
    var rest = bytes;
    while (self.stream.nextMessage(&rest, writer) catch return error.AnswerTooLarge) {
        try self.seal();
        switch (try reply.readMessage(self.evidence(), self.id)) {
            .notification, .progress => if (self.capture) |capture| {
                capture.reset();
            } else {
                self.answer.end = 0;
            },
            else => |message| return .{ .answered = message },
        }
    }
    return null;
}

fn failed(self: *const Request, status: u16) Failed {
    return .{ .status = status, .body = self.evidence(), .challenge = self.challenge };
}

fn ended(self: *Request) Error!Outcome {
    try self.seal();
    return switch (self.reading) {
        .head => unreachable,
        .failed => |status| .{ .failed = self.failed(status) },
        .body => |body| switch (body.kind) {
            .json => json: {
                break :json switch (try reply.readMessage(self.evidence(), self.id)) {
                    .notification, .progress => error.NoAnswer,
                    else => |message| .{ .answered = message },
                };
            },
            .event_stream => error.NoAnswer,
        },
    };
}

const Script = @import("test_server.zig");

fn run(script: *Script, buffer: []u8) !Outcome {
    return runChecking(script, buffer, struct {
        fn check(_: Outcome) !void {}
    }.check);
}

fn runChecking(script: *Script, buffer: []u8, comptime check: fn (Outcome) anyerror!void) !Outcome {
    try script.start();
    defer script.stop();
    var transport: Transport = undefined;
    try transport.init(std.testing.allocator, std.testing.io, .{});
    defer transport.deinit();
    const server = try transport.testingServer(script.port, "t");
    var bytes: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&bytes);
    const request = post.writeList(&writer, server.bearer_token, .{ .name = "rui", .version = "test" }, 5, null) catch unreachable;
    const self = std.testing.allocator.create(Request) catch unreachable;
    defer std.testing.allocator.destroy(self);
    try self.init(server, request, 5, buffer);
    defer self.deinit();
    for (0..1000) |_| {
        const outcome = try self.advance();
        if (outcome != .waiting) {
            try check(outcome);
            return outcome;
        }
        transport.wait(10);
    }
    return error.ConnectionLost;
}

const tools_result = "{\"jsonrpc\":\"2.0\",\"id\":5,\"result\":{\"tools\":[]}}";

test "a JSON reply is read whole as the answer" {
    var script: Script = .{ .reply = std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n", .{tools_result.len}) ++ tools_result };
    var buffer: [256]u8 = undefined;
    const outcome = try run(&script, &buffer);
    try std.testing.expectEqualStrings("{\"tools\":[]}", outcome.answered.result);
    try std.testing.expect(std.mem.indexOf(u8, script.seen[0..script.seen_len], "\r\nmcp-method: tools/list\r\n") != null);
}

test "an unsupported media type with a long JSON prefix still fails with the original body" {
    const response = "HTTP/1.1 200 OK\r\nContent-Type: application/json" ++ @as([150]u8, @splat(' ')) ++ "XYZ\r\n" ++
        std.fmt.comptimePrint("Content-Length: {d}\r\n\r\n{s}", .{ tools_result.len, tools_result });
    var script: Script = .{ .reply = response };
    var buffer: [256]u8 = undefined;
    const outcome = try run(&script, &buffer);
    try std.testing.expect(outcome == .failed);
    try std.testing.expectEqual(@as(u16, 200), outcome.failed.status);
    try std.testing.expectEqualStrings(tools_result, outcome.failed.body);
}

test "a JSON body of only a notification is not an answer" {
    const note = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\"}";
    var script: Script = .{ .reply = std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n", .{note.len}) ++ note };
    var buffer: [256]u8 = undefined;
    try std.testing.expectError(error.NoAnswer, run(&script, &buffer));
}

test "an SSE reply skips progress and answers with the response event" {
    const progress = ": keep-alive\n\nid: 42\r\ndata: \r\n\r\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\"}\n\n";
    const answer = "data: " ++ tools_result ++ "\n\n";
    var script: Script = .{ .reply = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n" ++
        std.fmt.comptimePrint("{x}\r\n", .{progress.len + 10}) ++ progress ++ answer[0..10] ++ "\r\n" ++
        std.fmt.comptimePrint("{x}\r\n", .{answer.len - 10}) ++ answer[10..] ++ "\r\n" };
    var buffer: [256]u8 = undefined;
    const outcome = try run(&script, &buffer);
    try std.testing.expectEqualStrings("{\"tools\":[]}", outcome.answered.result);
}

test "an SSE reply that ends without the answer is a lost request" {
    var script: Script = .{ .reply = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n" ++
        "data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\"}\n\ndata:\n\n" };
    var buffer: [256]u8 = undefined;
    try std.testing.expectError(error.NoAnswer, run(&script, &buffer));
}

test "an error status with JSON carries the server's JSON-RPC error" {
    const body = "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32022,\"message\":\"Unsupported protocol version\",\"data\":{\"supported\":[\"2025-11-25\"]}}}";
    var script: Script = .{ .reply = std.fmt.comptimePrint("HTTP/1.1 400 Bad Request\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n", .{body.len}) ++ body };
    var buffer: [256]u8 = undefined;
    const outcome = try run(&script, &buffer);
    try std.testing.expectEqual(@as(i64, -32022), outcome.answered.rpc_error.code);
}

test "HTTP refusals keep body bytes and signal overflow" {
    for ([_]usize{ 8, 16 }) |size| {
        var script: Script = .{ .reply = "HTTP/1.1 401 Unauthorized\r\nContent-Type: text/plain\r\nContent-Length: 13\r\n\r\nbad token now" };
        var buffer: [16]u8 = undefined;
        if (size == 8) {
            try std.testing.expectError(error.AnswerTooLarge, run(&script, buffer[0..size]));
            try std.testing.expectEqualStrings("bad toke", buffer[0..size]);
        } else {
            const outcome = try run(&script, buffer[0..size]);
            try std.testing.expectEqual(@as(u16, 401), outcome.failed.status);
            try std.testing.expectEqualStrings("bad token now", outcome.failed.body);
        }
    }
}

test "a refusal carries the Bearer challenge from every WWW-Authenticate line" {
    const Check = struct {
        const metadata = "https://mcp.example.test/.well-known/oauth-protected-resource/mcp";

        fn challenged(outcome: Outcome) !void {
            const got = outcome.failed.challenge orelse return error.TestExpectedChallenge;
            try std.testing.expectEqualStrings(metadata, got.resource_metadata.?);
            try std.testing.expectEqualStrings("files:read", got.scope.?);
            try std.testing.expectEqual(.insufficient_scope, got.refusal.?);
        }

        fn unchallenged(outcome: Outcome) !void {
            try std.testing.expect(outcome.failed.challenge == null);
        }
    };
    const Case = struct { status: []const u8, check: fn (Outcome) anyerror!void };
    inline for ([_]Case{
        .{ .status = "401 Unauthorized", .check = Check.challenged },
        .{ .status = "403 Forbidden", .check = Check.challenged },
        .{ .status = "500 Internal Server Error", .check = Check.unchallenged },
    }) |case| {
        var script: Script = .{ .reply = "HTTP/1.1 " ++ case.status ++ "\r\nWWW-Authenticate: Basic realm=\"mcp\"\r\n" ++
            "WWW-Authenticate: Bearer error=\"insufficient_scope\", scope=\"files:read\", resource_metadata=\"" ++ Check.metadata ++ "\"\r\n" ++
            "Content-Type: text/plain\r\nContent-Length: 2\r\n\r\nno" };
        var buffer: [256]u8 = undefined;
        try std.testing.expectEqualStrings("no", (try runChecking(&script, &buffer, case.check)).failed.body);
    }
}

test "an answer larger than the buffer is refused" {
    var script: Script = .{ .reply = std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n", .{tools_result.len}) ++ tools_result };
    var buffer: [16]u8 = undefined;
    try std.testing.expectError(error.AnswerTooLarge, run(&script, &buffer));
}

test "a request reaches an HTTPS server over HTTP/2 or HTTP/1.1 only when the Host trusts it" {
    const Peer = @import("http").testing.Peer;
    const Fixture = struct {
        fn answer(peer: *Peer, stream: *Peer.Stream) void {
            peer.respondHeaders(stream, 200, tools_result, &.{.{ .name = "content-type", .value = "application/json" }});
        }
    };
    const http1_reply = std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n", .{tools_result.len}) ++ tools_result;
    const Case = struct { tls: @FieldType(Peer.Options, "tls"), trusted: bool };
    for ([_]Case{
        .{ .tls = .h2, .trusted = true },
        .{ .tls = .http1, .trusted = true },
        .{ .tls = .h2, .trusted = false },
    }) |case| {
        const peer = try Peer.start(std.testing.allocator, .{ .tls = case.tls, .on_request = Fixture.answer, .http1_reply = if (case.tls == .http1) http1_reply else null });
        defer peer.stop();
        var transport: Transport = undefined;
        try transport.init(std.testing.allocator, std.testing.io, .{ .trust = if (case.trusted) .{ .ca_file = peer.caPath() } else .system });
        defer transport.deinit();
        var url: [64]u8 = undefined;
        const server: Transport.Server = .{ .transport = &transport, .endpoint = try transport.addServer(try std.fmt.bufPrint(&url, "https://127.0.0.1:{d}/mcp", .{peer.port})), .bearer_token = "t" };
        var bytes: [1024]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&bytes);
        const request = post.writeList(&writer, server.bearer_token, .{ .name = "rui", .version = "test" }, 5, null) catch unreachable;
        const self = try std.testing.allocator.create(Request);
        defer std.testing.allocator.destroy(self);
        var buffer: [256]u8 = undefined;
        try self.init(server, request, 5, &buffer);
        defer self.deinit();
        const outcome: Error!Outcome = for (0..1000) |_| {
            try peer.pump();
            const step = self.advance() catch |err| break err;
            if (step != .waiting) break step;
            transport.wait(10);
        } else error.ConnectionLost;
        if (!case.trusted) {
            try std.testing.expectError(error.UntrustedPeer, outcome);
            continue;
        }
        try std.testing.expectEqualStrings("{\"tools\":[]}", (try outcome).answered.result);
        if (case.tls == .h2) {
            try std.testing.expectEqualStrings("/mcp", peer.streams.items[0].path.items);
            try std.testing.expectEqualStrings("Bearer t", peer.streams.items[0].authorization.items);
        }
    }
}

test "MCP sibling drives drain a combined HTTP head and large body before cancellation" {
    const gpa = std.testing.allocator;
    const body = try gpa.alloc(u8, 3 * Exchange.sink_bytes);
    defer gpa.free(body);
    @memset(body, ' ');
    @memcpy(body[0..tools_result.len], tools_result);
    const response = try std.fmt.allocPrint(gpa, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ body.len, body });
    defer gpa.free(response);
    var large: Script = .{ .reply = response };
    try large.start();
    defer large.stop();
    var held: Script = .{ .reply = "", .hold_reply = true };
    try held.start();
    defer held.stop();
    var transport: Transport = undefined;
    try transport.init(gpa, std.testing.io, .{});
    defer transport.deinit();
    const first = try transport.testingServer(large.port, "t");
    const second = try transport.testingServer(held.port, "t");
    var bytes: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&bytes);
    const request = try post.writeList(&writer, first.bearer_token, .{ .name = "rui", .version = "test" }, 5, null);
    const buffer = try gpa.alloc(u8, body.len);
    defer gpa.free(buffer);
    const owner = try gpa.create(Request);
    defer gpa.destroy(owner);
    try owner.init(first, request, 5, buffer);
    defer owner.deinit();
    {
        const sibling = try gpa.create(Request);
        defer gpa.destroy(sibling);
        var small: [256]u8 = undefined;
        try sibling.init(second, request, 5, &small);
        defer sibling.deinit();
        try std.testing.expect((try owner.advance()) == .waiting);
        for (0..1000) |_| {
            try std.testing.expect((try sibling.advance()) == .waiting);
            if (owner.exchange.stream.end() != null and held.request_received.load(.acquire)) break;
            transport.wait(10);
        } else return error.ConnectionLost;
        try std.testing.expectEqualStrings(body, owner.answer.buffered());
        try std.testing.expectEqual(@as(usize, 0), sibling.answer.end);
    }
    try std.testing.expectEqualStrings("{\"tools\":[]}", (try owner.advance()).answered.result);
}
