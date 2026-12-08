const std = @import("std");
const document = @import("../codecs/json_document.zig");
const headers = @import("headers.zig");

const message = @import("message.zig");

pub const protocol_version = message.protocol_version;
pub const Error = headers.Error;
pub const Client = message.Client;
pub const Caller = message.Caller;
pub const Head = headers.Head;

/// One MCP POST: its header fields and JSON body, both in the writer's buffer.
pub const Request = struct {
    head: Head,
    body: []const u8,
};

pub const Call = struct {
    name: []const u8,
    input_schema: []const u8,
    arguments: []const u8,
    caller: Caller,
};

pub fn writeList(writer: *std.Io.Writer, bearer_token: []const u8, client: Client, id: u64, cursor: ?[]const u8) Error!Request {
    const body: message.List = .{ .client = client, .id = id, .cursor = cursor };
    return finish(writer, try writeHead(writer, bearer_token, "tools/list", null), body);
}

pub fn writeListen(writer: *std.Io.Writer, bearer_token: []const u8, client: Client, id: u64) Error!Request {
    const body: message.Listen = .{ .client = client, .id = id };
    return finish(writer, try writeHead(writer, bearer_token, "subscriptions/listen", null), body);
}

pub fn writeCall(writer: *std.Io.Writer, bearer_token: []const u8, client: Client, id: u64, call: Call) Error!Request {
    const body: message.Call = .{ .client = client, .id = id, .name = call.name, .arguments = call.arguments, .caller = call.caller };
    return finish(writer, try writeHead(writer, bearer_token, "tools/call", call), body);
}

pub fn writeTask(writer: *std.Io.Writer, bearer_token: []const u8, client: Client, id: u64, method: message.Task.Method, task_id: []const u8) Error!Request {
    const body: message.Task = .{ .client = client, .id = id, .method = method, .task_id = task_id };
    return finish(writer, try writeHead(writer, bearer_token, method.name(), null), body);
}

fn finish(writer: *std.Io.Writer, head: Head, body: anytype) Error!Request {
    const at = writer.end;
    try body.write(writer);
    return .{ .head = head, .body = writer.buffer[at..writer.end] };
}

fn writeHead(writer: *std.Io.Writer, bearer_token: []const u8, method: []const u8, call: ?Call) Error!Head {
    var head: Head = .{};
    try head.add(writer, "Accept", "application/json, text/event-stream", false);
    try head.add(writer, "Content-Type", "application/json", false);
    try head.add(writer, "MCP-Protocol-Version", protocol_version, false);
    try head.add(writer, "Mcp-Method", method, false);
    if (call) |found| {
        try headers.writeValue(&head, writer, "Mcp-Name", found.name);
        try headers.writeParams(&head, writer, found.input_schema, found.arguments);
    }
    try writeBearer(&head, writer, bearer_token);
    return head;
}

/// An empty token sends no Authorization: the server needs none, or its 401 says
/// how to sign in.
fn writeBearer(head: *Head, writer: *std.Io.Writer, token: []const u8) Error!void {
    if (token.len == 0) return;
    var value: [7 + headers.max_value_bytes]u8 = undefined;
    if (token.len > headers.max_value_bytes) return error.HeaderValueTooLong;
    @memcpy(value[0..7], "Bearer ");
    @memcpy(value[7..][0..token.len], token);
    try head.add(writer, "Authorization", value[0 .. 7 + token.len], true);
}

const test_token = "secret-token";
const test_client: Client = .{ .name = "rui", .version = "test-version" };

fn expectRequest(expected_head: []const u8, expected_body: []const u8, request: Request) !void {
    var rendered: [4096]u8 = undefined;
    try std.testing.expectEqualStrings(expected_head, try headers.render(&request.head, &rendered));
    try std.testing.expectEqualStrings(expected_body, request.body);
    try document.check(request.body);
    try std.testing.expect(request.head.slice()[request.head.len - 1].sensitive);
}

test "a tools/list request carries the version in a header and in _meta" {
    var buffer: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    const request = try writeList(&writer, test_token, test_client, 1, null);
    const body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\",\"params\":{\"_meta\":{" ++
        "\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\"," ++
        "\"io.modelcontextprotocol/clientCapabilities\":{}," ++
        "\"io.modelcontextprotocol/clientInfo\":{\"name\":\"rui\",\"version\":\"test-version\"}}}}";
    try expectRequest("accept: application/json, text/event-stream\r\ncontent-type: application/json\r\n" ++
        "mcp-protocol-version: 2026-07-28\r\nmcp-method: tools/list\r\n" ++
        "authorization: Bearer secret-token\r\n", body, request);

    writer = .fixed(&buffer);
    const paged = try writeList(&writer, test_token, test_client, 2, "page\\u0032");
    try std.testing.expect(std.mem.endsWith(u8, paged.body, "}},\"cursor\":\"page\\u0032\"}}"));
    try document.check(paged.body);
}

test "a server configured without a token is asked without Authorization" {
    var buffer: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    const request = try writeList(&writer, "", test_client, 1, null);
    var rendered: [4096]u8 = undefined;
    try std.testing.expectEqualStrings("accept: application/json, text/event-stream\r\ncontent-type: application/json\r\n" ++
        "mcp-protocol-version: 2026-07-28\r\nmcp-method: tools/list\r\n", try headers.render(&request.head, &rendered));
    for (request.head.slice()) |field| try std.testing.expect(!field.sensitive);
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
    const request = try writeCall(&writer, test_token, test_client, 9, call);
    const body = "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tools/call\",\"params\":{\"_meta\":{" ++
        "\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\"," ++
        "\"io.modelcontextprotocol/clientCapabilities\":{\"extensions\":{\"io.modelcontextprotocol/tasks\":{}}}," ++
        "\"io.modelcontextprotocol/clientInfo\":{\"name\":\"rui\",\"version\":\"test-version\"}," ++
        "\"dev.rui/sessionId\":\"ses_child\",\"dev.rui/parentSessionId\":\"ses_parent\"," ++
        "\"dev.rui/rootSessionId\":\"ses_root\",\"dev.rui/turnId\":\"turn_7\"}," ++
        "\"name\":\"execute_sql\",\"arguments\":{\"region\":\"us-west1\",\"q\":\"select \\\"1\\\"\"}}}";
    try expectRequest("accept: application/json, text/event-stream\r\ncontent-type: application/json\r\n" ++
        "mcp-protocol-version: 2026-07-28\r\nmcp-method: tools/call\r\nmcp-name: execute_sql\r\n" ++
        "mcp-param-region: us-west1\r\nauthorization: Bearer secret-token\r\n", body, request);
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
    const request = try writeCall(&writer, test_token, test_client, 3, call);
    try std.testing.expectEqualStrings("=?base64?Y2Fmw6k=?=", request.head.find("mcp-name").?);
    try std.testing.expect(std.mem.indexOf(u8, request.body, "parentSessionId") == null);
    try std.testing.expect(std.mem.indexOf(u8, request.body, "\"dev.rui/sessionId\":\"ses_root\",\"dev.rui/rootSessionId\":\"ses_root\"") != null);
    try std.testing.expect(std.mem.endsWith(u8, request.body, "\"name\":\"caf\xc3\xa9\",\"arguments\":{}}}"));
}

test "EXR-77 a subscriptions/listen request asks for tool list changes with the same headers and meta" {
    var buffer: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    const request = try writeListen(&writer, test_token, test_client, 1);
    const body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"subscriptions/listen\",\"params\":{\"_meta\":{" ++
        "\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\"," ++
        "\"io.modelcontextprotocol/clientCapabilities\":{}," ++
        "\"io.modelcontextprotocol/clientInfo\":{\"name\":\"rui\",\"version\":\"test-version\"}}," ++
        "\"notifications\":{\"toolsListChanged\":true}}}";
    try expectRequest("accept: application/json, text/event-stream\r\ncontent-type: application/json\r\n" ++
        "mcp-protocol-version: 2026-07-28\r\nmcp-method: subscriptions/listen\r\n" ++
        "authorization: Bearer secret-token\r\n", body, request);
}

test "a tasks/get request carries the method header and the task id" {
    var buffer: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    const request = try writeTask(&writer, test_token, test_client, 6, .get, "t-1");
    const body = "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"tasks/get\",\"params\":{\"_meta\":{" ++
        "\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\"," ++
        "\"io.modelcontextprotocol/clientCapabilities\":{\"extensions\":{\"io.modelcontextprotocol/tasks\":{}}}," ++
        "\"io.modelcontextprotocol/clientInfo\":{\"name\":\"rui\",\"version\":\"test-version\"}},\"taskId\":\"t-1\"}}";
    try expectRequest("accept: application/json, text/event-stream\r\ncontent-type: application/json\r\n" ++
        "mcp-protocol-version: 2026-07-28\r\nmcp-method: tasks/get\r\n" ++
        "authorization: Bearer secret-token\r\n", body, request);
}

test "a token that cannot be a header value is refused" {
    var buffer: [2048]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try std.testing.expectError(error.InvalidField, writeList(&writer, "bad\r\ntoken", test_client, 1, null));
    const long: [headers.max_value_bytes + 1]u8 = @splat('t');
    try std.testing.expectError(error.HeaderValueTooLong, writeList(&writer, &long, test_client, 1, null));
}
