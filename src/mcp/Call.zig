const std = @import("std");
const Request = @import("Request.zig");
const Transport = @import("Transport.zig");
const post = @import("post.zig");
const reply = @import("reply.zig");
const arguments = @import("arguments.zig");

const Call = @This();

pub const Error = Request.Error || post.Error || error{
    NoRoom,
};

const Outcome = reply.CallOutcome;

current: Request,
description: ?[]const u8,

pub const Input = struct {
    server: Transport.Server,
    client: post.Client,
    id: u64,
    prepared: Prepared,
    request: []u8,
    answer: []u8,
};

pub const Prepared = struct { call: post.Call, description: ?[]const u8 };

pub fn prepare(input: post.Call, scratch: []u8) error{NoRoom}!Prepared {
    var stripped: std.Io.Writer = .fixed(scratch);
    const split = arguments.writeForServer(&stripped, input.arguments) catch return error.NoRoom;
    var call = input;
    call.arguments = stripped.buffered();
    return .{ .call = call, .description = split.description };
}

pub fn init(self: *Call, input: Input) Error!void {
    var writer: std.Io.Writer = .fixed(input.request);
    const request = post.writeCall(&writer, input.server.bearer_token, input.client, input.id, input.prepared.call) catch |err| switch (err) {
        error.WriteFailed => return error.NoRoom,
        else => |other| return other,
    };
    self.description = input.prepared.description;
    try self.current.init(input.server, request, input.id, input.answer);
}

pub const TaskInput = struct {
    server: Transport.Server,
    client: post.Client,
    id: u64,
    method: @import("message.zig").Task.Method,
    task_id: []const u8,
    request: []u8,
    answer: []u8,
};

pub fn initTask(self: *Call, input: TaskInput) Error!void {
    var writer: std.Io.Writer = .fixed(input.request);
    const request = post.writeTask(&writer, input.server.bearer_token, input.client, input.id, input.method, input.task_id) catch |err| switch (err) {
        error.WriteFailed => return error.NoRoom,
        else => |other| return other,
    };
    self.description = null;
    try self.current.init(input.server, request, input.id, input.answer);
}

pub fn deinit(self: *Call) void {
    self.current.deinit();
}

pub fn launched(self: *const Call) bool {
    return self.current.launched();
}

pub fn takeSubmission(self: *Call) bool {
    return self.current.exchange.takeSubmission();
}

pub fn requestSent(self: *const Call) bool {
    return self.current.requestSent();
}

pub fn answerPrefix(self: *const Call) reply.Answer {
    return self.current.answerEvidence(.cut);
}

pub fn advance(self: *Call) Error!?reply.Answer {
    return self.answerOf(try self.current.advance());
}

pub fn takeReceived(self: *Call) Error!?reply.Answer {
    return self.answerOf(try self.current.takeReceived());
}

fn answerOf(self: *const Call, outcome: Request.Outcome) ?reply.Answer {
    return switch (outcome) {
        .waiting => null,
        .interrupted => |answer| answer,
        .failed, .answered => self.current.answerEvidence(.complete),
    };
}

const Script = @import("test_server.zig");

const caller: post.Caller = .{ .session_id = "s1", .parent_session_id = null, .root_session_id = "s1", .turn_id = "t1" };
const saved_schema = "{\"properties\":{\"q\":{},\"rui_call_description\":{}}}";

fn run(script: *Script, call: *Call, sent: *bool) !Outcome {
    try script.start();
    defer script.stop();
    var transport: Transport = undefined;
    try transport.init(std.testing.allocator, std.testing.io, .{});
    defer transport.deinit();
    var scratch: [512]u8 = undefined;
    var wire: [2048]u8 = undefined;
    var answer: [1024]u8 = undefined;
    try call.init(.{
        .server = try transport.testingServer(script.port, "t"),
        .client = .{ .name = "rui", .version = "test" },
        .id = 7,
        .prepared = try prepare(.{
            .name = "search",
            .input_schema = saved_schema,
            .arguments = "{\"q\":\"x\",\"rui_call_description\":\"Find x\",\"extra\":true}",
            .caller = caller,
        }, &scratch),
        .request = &wire,
        .answer = &answer,
    });
    defer call.deinit();
    for (0..1000) |_| {
        const outcome = call.advance() catch |err| {
            sent.* = call.requestSent();
            return err;
        };
        sent.* = call.requestSent();
        if (outcome) |answer_evidence| return keep(reply.readCallAnswer(answer_evidence));
        transport.wait(10);
    }
    return error.ConnectionLost;
}

var kept: [1024]u8 = undefined;

fn keep(outcome: Outcome) Outcome {
    switch (outcome) {
        .result => |found| {
            @memcpy(kept[0..found.content.len], found.content);
            return .{ .result = .{ .is_error = found.is_error, .content = kept[0..found.content.len], .structured = null } };
        },
        .server_error => |failure| {
            @memcpy(kept[0..failure.message.len], failure.message);
            return .{ .server_error = .{ .code = failure.code, .message = kept[0..failure.message.len], .data = null } };
        },
        .refused => |failed| {
            @memcpy(kept[0..failed.body.len], failed.body);
            return .{ .refused = .{ .status = failed.status, .body = kept[0..failed.body.len] } };
        },
        .waiting, .task, .task_lost => unreachable,
    }
}

test "the saved schema never withholds an argument from the server" {
    var scratch: [128]u8 = undefined;
    for ([_][]const u8{
        saved_schema,
        "{\"type\":\"object\"}",
        "{\"type\":\"object\",\"properties\":{\"q\":{}},\"additionalProperties\":false}",
    }) |input_schema| {
        const prepared = try prepare(.{
            .name = "search",
            .input_schema = input_schema,
            .arguments = "{\"q\":\"x\",\"extra\":true}",
            .caller = caller,
        }, &scratch);
        try std.testing.expectEqualStrings("{\"q\":\"x\",\"extra\":true}", prepared.call.arguments);
    }
}

test "a result carries the server's text, and the server is not sent the description" {
    const body = "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"hi\"}]}}";
    var script: Script = .{ .reply = Script.jsonReply(body) };
    var call: Call = undefined;
    var sent = false;
    const outcome = try run(&script, &call, &sent);
    try std.testing.expect(!outcome.result.is_error);
    try std.testing.expectEqualStrings("[{\"type\":\"text\",\"text\":\"hi\"}]", outcome.result.content);
    try std.testing.expect(sent);
    try std.testing.expectEqualStrings("Find x", call.description.?);
    const seen = script.seen[0..script.seen_len];
    try std.testing.expect(std.mem.indexOf(u8, seen, "\"arguments\":{\"q\":\"x\",\"extra\":true}") != null);
    try std.testing.expect(std.mem.indexOf(u8, seen, "rui_call_description") == null);
    try std.testing.expect(std.mem.indexOf(u8, seen, "dev.rui/sessionId") != null);
}

test "an isError result is a result that says it failed" {
    const body = "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"isError\":true,\"content\":[]}}";
    var script: Script = .{ .reply = Script.jsonReply(body) };
    var call: Call = undefined;
    var sent = false;
    try std.testing.expect((try run(&script, &call, &sent)).result.is_error);
}

test "a JSON-RPC error carries the server's own text" {
    const body = "{\"jsonrpc\":\"2.0\",\"id\":7,\"error\":{\"code\":-32602,\"message\":\"bad q\"}}";
    var script: Script = .{ .reply = Script.jsonReply(body) };
    var call: Call = undefined;
    var sent = false;
    const outcome = try run(&script, &call, &sent);
    try std.testing.expectEqualStrings("bad q", outcome.server_error.message);
    try std.testing.expectEqual(@as(i64, -32602), outcome.server_error.code);
}

test "an HTTP error status keeps the start of its body" {
    var script: Script = .{ .reply = "HTTP/1.1 502 Bad Gateway\r\nContent-Type: text/plain\r\nContent-Length: 4\r\n\r\ndown" };
    var call: Call = undefined;
    var sent = false;
    const outcome = try run(&script, &call, &sent);
    try std.testing.expectEqual(@as(u16, 502), outcome.refused.status);
    try std.testing.expectEqualStrings("down", outcome.refused.body);
}

test "a connection that dies after the request left is an unknown outcome" {
    var script: Script = .{ .reply = "" };
    var call: Call = undefined;
    var sent = false;
    try std.testing.expectError(error.ConnectionLost, run(&script, &call, &sent));
    try std.testing.expect(sent);
}
