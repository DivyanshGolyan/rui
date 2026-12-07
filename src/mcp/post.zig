const std = @import("std");
const http1 = @import("http1").request;
const document = @import("../codecs/json_document.zig");
const headers = @import("headers.zig");

const message = @import("message.zig");

pub const protocol_version = message.protocol_version;
pub const Error = headers.Error;
pub const Client = message.Client;
pub const Caller = message.Caller;

pub const Server = struct {
    target: http1.Target,
    bearer_token: []const u8,
    label: []const u8 = "",
};

pub const Call = struct {
    name: []const u8,
    input_schema: []const u8,
    arguments: []const u8,
    caller: Caller,
};

pub fn writeList(writer: *std.Io.Writer, server: Server, client: Client, id: u64, cursor: ?[]const u8) Error!void {
    const body: message.List = .{ .client = client, .id = id, .cursor = cursor };
    try writeHead(writer, server, "tools/list", null, null, body.length());
    try body.write(writer);
}

pub fn writeListen(writer: *std.Io.Writer, server: Server, client: Client, id: u64) Error!void {
    const body: message.Listen = .{ .client = client, .id = id };
    try writeHead(writer, server, "subscriptions/listen", null, null, body.length());
    try body.write(writer);
}

pub fn writeCall(writer: *std.Io.Writer, server: Server, client: Client, id: u64, call: Call) Error!void {
    const body: message.Call = .{ .client = client, .id = id, .name = call.name, .arguments = call.arguments, .caller = call.caller };
    try writeHead(writer, server, "tools/call", call.name, call, body.length());
    try body.write(writer);
}

pub fn writeTask(writer: *std.Io.Writer, server: Server, client: Client, id: u64, method: message.Task.Method, task_id: []const u8) Error!void {
    const body: message.Task = .{ .client = client, .id = id, .method = method, .task_id = task_id };
    try writeHead(writer, server, method.name(), null, null, body.length());
    try body.write(writer);
}

pub fn length(comptime write: anytype, args: anytype) Error!usize {
    var counter: std.Io.Writer.Discarding = .init(&.{});
    try @call(.auto, write, .{&counter.writer} ++ args);
    return @intCast(counter.fullCount());
}

fn writeHead(writer: *std.Io.Writer, server: Server, method: []const u8, name: ?[]const u8, call: ?Call, body_length: usize) Error!void {
    try http1.beginPost(writer, server.target);
    try http1.writeField(writer, .{ .name = "Accept", .value = "application/json, text/event-stream" });
    try http1.writeField(writer, .{ .name = "Content-Type", .value = "application/json" });
    try http1.writeField(writer, .{ .name = "MCP-Protocol-Version", .value = protocol_version });
    try http1.writeField(writer, .{ .name = "Mcp-Method", .value = method });
    if (name) |tool| try headers.writeValue(writer, "Mcp-Name", tool);
    if (call) |found| try headers.writeParams(writer, found.input_schema, found.arguments);
    try writeBearer(writer, server.bearer_token);
    try http1.endPost(writer, body_length);
}

fn writeBearer(writer: *std.Io.Writer, token: []const u8) Error!void {
    var value: [7 + headers.max_value_bytes]u8 = undefined;
    if (token.len > headers.max_value_bytes) return error.HeaderValueTooLong;
    @memcpy(value[0..7], "Bearer ");
    @memcpy(value[7..][0..token.len], token);
    try http1.writeField(writer, .{ .name = "Authorization", .value = value[0 .. 7 + token.len] });
}

const test_server: Server = .{
    .target = .{ .family = .ipv4, .address = .{ 127, 0, 0, 1 } ++ @as([12]u8, @splat(0)), .port = 3000, .authority = "127.0.0.1:3000", .path = "/api/mcp" },
    .bearer_token = "secret-token",
};
const test_client: Client = .{ .name = "rui", .version = "test-version" };

fn expectRequest(expected_head: []const u8, expected_body: []const u8, request: []const u8) !void {
    const split = std.mem.indexOf(u8, request, "\r\n\r\n").? + 4;
    try std.testing.expectEqualStrings(expected_head, request[0..split]);
    try std.testing.expectEqualStrings(expected_body, request[split..]);
    try document.check(request[split..]);
}

test "a tools/list request carries the version in a header and in _meta" {
    var buffer: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writeList(&writer, test_server, test_client, 1, null);
    const body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\",\"params\":{\"_meta\":{" ++
        "\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\"," ++
        "\"io.modelcontextprotocol/clientCapabilities\":{}," ++
        "\"io.modelcontextprotocol/clientInfo\":{\"name\":\"rui\",\"version\":\"test-version\"}}}}";
    try expectRequest("POST /api/mcp HTTP/1.1\r\nHost: 127.0.0.1:3000\r\n" ++
        "Accept: application/json, text/event-stream\r\nContent-Type: application/json\r\n" ++
        "MCP-Protocol-Version: 2026-07-28\r\nMcp-Method: tools/list\r\n" ++
        "Authorization: Bearer secret-token\r\n" ++
        std.fmt.comptimePrint("Content-Length: {d}\r\n", .{body.len}) ++ "Connection: close\r\n\r\n", body, writer.buffered());
    try std.testing.expectEqual(writer.buffered().len, try length(writeList, .{ test_server, test_client, @as(u64, 1), @as(?[]const u8, null) }));

    writer = .fixed(&buffer);
    try writeList(&writer, test_server, test_client, 2, "page\\u0032");
    const request = writer.buffered();
    try std.testing.expect(std.mem.endsWith(u8, request, "}},\"cursor\":\"page\\u0032\"}}"));
    try document.check(request[std.mem.indexOf(u8, request, "\r\n\r\n").? + 4 ..]);
}

test "a tools/call request names the tool and its caller, and mirrors its fields" {
    const schema = "{\"type\":\"object\",\"properties\":{\"region\":{\"type\":\"string\",\"x-mcp-header\":\"Region\"},\"q\":{\"type\":\"string\"}}}";
    const call: Call = .{
        .name = "execute_sql",
        .input_schema = schema,
        .arguments = "{\"region\":\"us-west1\",\"q\":\"select \\\"1\\\"\"}",
        .caller = .{ .session_id = "ses_child", .parent_session_id = "ses_parent", .root_session_id = "ses_root", .turn_id = "turn_7" },
    };
    var buffer: [2048]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writeCall(&writer, test_server, test_client, 9, call);
    const body = "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tools/call\",\"params\":{\"_meta\":{" ++
        "\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\"," ++
        "\"io.modelcontextprotocol/clientCapabilities\":{\"extensions\":{\"io.modelcontextprotocol/tasks\":{}}}," ++
        "\"io.modelcontextprotocol/clientInfo\":{\"name\":\"rui\",\"version\":\"test-version\"}," ++
        "\"dev.rui/sessionId\":\"ses_child\",\"dev.rui/parentSessionId\":\"ses_parent\"," ++
        "\"dev.rui/rootSessionId\":\"ses_root\",\"dev.rui/turnId\":\"turn_7\"}," ++
        "\"name\":\"execute_sql\",\"arguments\":{\"region\":\"us-west1\",\"q\":\"select \\\"1\\\"\"}}}";
    try expectRequest("POST /api/mcp HTTP/1.1\r\nHost: 127.0.0.1:3000\r\n" ++
        "Accept: application/json, text/event-stream\r\nContent-Type: application/json\r\n" ++
        "MCP-Protocol-Version: 2026-07-28\r\nMcp-Method: tools/call\r\nMcp-Name: execute_sql\r\n" ++
        "Mcp-Param-Region: us-west1\r\nAuthorization: Bearer secret-token\r\n" ++
        std.fmt.comptimePrint("Content-Length: {d}\r\n", .{body.len}) ++ "Connection: close\r\n\r\n", body, writer.buffered());
    try std.testing.expectEqual(writer.buffered().len, try length(writeCall, .{ test_server, test_client, @as(u64, 9), call }));
}

test "a root Session sends no parent, and an unsafe name is base64" {
    const call: Call = .{
        .name = "caf\xc3\xa9",
        .input_schema = "{\"type\":\"object\"}",
        .arguments = "{}",
        .caller = .{ .session_id = "ses_root", .parent_session_id = null, .root_session_id = "ses_root", .turn_id = "turn_1" },
    };
    var buffer: [2048]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writeCall(&writer, test_server, test_client, 3, call);
    const request = writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, request, "\r\nMcp-Name: =?base64?Y2Fmw6k=?=\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, request, "parentSessionId") == null);
    try std.testing.expect(std.mem.indexOf(u8, request, "\"dev.rui/sessionId\":\"ses_root\",\"dev.rui/rootSessionId\":\"ses_root\"") != null);
    try std.testing.expect(std.mem.endsWith(u8, request, "\"name\":\"caf\xc3\xa9\",\"arguments\":{}}}"));
}

test "EXR-77 a subscriptions/listen request asks for tool list changes with the same headers and meta" {
    var buffer: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writeListen(&writer, test_server, test_client, 1);
    const body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"subscriptions/listen\",\"params\":{\"_meta\":{" ++
        "\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\"," ++
        "\"io.modelcontextprotocol/clientCapabilities\":{}," ++
        "\"io.modelcontextprotocol/clientInfo\":{\"name\":\"rui\",\"version\":\"test-version\"}}," ++
        "\"notifications\":{\"toolsListChanged\":true}}}";
    try expectRequest("POST /api/mcp HTTP/1.1\r\nHost: 127.0.0.1:3000\r\n" ++
        "Accept: application/json, text/event-stream\r\nContent-Type: application/json\r\n" ++
        "MCP-Protocol-Version: 2026-07-28\r\nMcp-Method: subscriptions/listen\r\n" ++
        "Authorization: Bearer secret-token\r\n" ++
        std.fmt.comptimePrint("Content-Length: {d}\r\n", .{body.len}) ++ "Connection: close\r\n\r\n", body, writer.buffered());
    try std.testing.expectEqual(writer.buffered().len, try length(writeListen, .{ test_server, test_client, @as(u64, 1) }));
}

test "a tasks/get request carries the method header and the task id" {
    var buffer: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writeTask(&writer, test_server, test_client, 6, .get, "t-1");
    const body = "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"tasks/get\",\"params\":{\"_meta\":{" ++
        "\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\"," ++
        "\"io.modelcontextprotocol/clientCapabilities\":{\"extensions\":{\"io.modelcontextprotocol/tasks\":{}}}," ++
        "\"io.modelcontextprotocol/clientInfo\":{\"name\":\"rui\",\"version\":\"test-version\"}},\"taskId\":\"t-1\"}}";
    try expectRequest("POST /api/mcp HTTP/1.1\r\nHost: 127.0.0.1:3000\r\n" ++
        "Accept: application/json, text/event-stream\r\nContent-Type: application/json\r\n" ++
        "MCP-Protocol-Version: 2026-07-28\r\nMcp-Method: tasks/get\r\n" ++
        "Authorization: Bearer secret-token\r\n" ++
        std.fmt.comptimePrint("Content-Length: {d}\r\n", .{body.len}) ++ "Connection: close\r\n\r\n", body, writer.buffered());
    try std.testing.expectEqual(writer.buffered().len, try length(writeTask, .{ test_server, test_client, @as(u64, 6), message.Task.Method.get, @as([]const u8, "t-1") }));
}

test "a token that cannot be a header value is refused" {
    var buffer: [2048]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    var server = test_server;
    server.bearer_token = "bad\r\ntoken";
    try std.testing.expectError(error.InvalidField, writeList(&writer, server, test_client, 1, null));
    const long: [headers.max_value_bytes + 1]u8 = @splat('t');
    server.bearer_token = &long;
    try std.testing.expectError(error.HeaderValueTooLong, writeList(&writer, server, test_client, 1, null));
}
