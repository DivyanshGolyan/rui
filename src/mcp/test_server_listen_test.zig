const std = @import("std");
const Exchange = @import("Exchange.zig");
const Transport = @import("Transport.zig");
const post = @import("post.zig");
const Request = @import("Request.zig");
const Script = @import("test_server.zig");
const Listening = Script.Listening;
const jsonReply = Script.jsonReply;

fn wait(exchange: *Exchange, idle: *usize) !void {
    idle.* += 1;
    if (idle.* > 1000) return error.ConnectionLost;
    exchange.transport.wait(10);
}

fn readUntil(exchange: *Exchange, needle: []const u8, got: []u8, length: *usize) !void {
    var idle: usize = 0;
    while (std.mem.indexOf(u8, got[0..length.*], needle) == null) {
        switch (try exchange.advance()) {
            .waiting => try wait(exchange, &idle),
            .head => {},
            .body => |bytes| {
                if (length.* + bytes.len > got.len) return error.StreamTooLong;
                @memcpy(got[length.*..][0..bytes.len], bytes);
                length.* += bytes.len;
            },
            .end => return error.StreamEnded,
        }
    }
}

test "EXR-78 a held subscriptions/listen stream gets a pushed list change while a tools/list on the same server is answered" {
    const tools = "{\"jsonrpc\":\"2.0\",\"id\":5,\"result\":{\"tools\":[]}}";
    var listening: Listening = .{};
    var script: Script = .{ .reply = jsonReply(tools), .listening = &listening };
    try script.start();
    defer script.stop();
    var transport: Transport = undefined;
    try transport.init(std.testing.allocator, std.testing.io, .{});
    defer transport.deinit();
    const at = try transport.testingServer(script.port, "t");

    var bytes: [1024]u8 = undefined;
    var stream: Exchange = undefined;
    try subscribe(at, 1, &bytes, &stream);
    defer stream.deinit();
    var got: [2048]u8 = undefined;
    var length: usize = 0;
    try readUntil(&stream, "subscriptions/acknowledged", &got, &length);

    listening.push("data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\"}\n\n");

    var list_bytes: [1024]u8 = undefined;
    var list_writer: std.Io.Writer = .fixed(&list_bytes);
    const list = try post.writeList(&list_writer, at.bearer_token, .{ .name = "rui", .version = "test" }, 5, null);
    var request: Request = undefined;
    var buffer: [256]u8 = undefined;
    try request.init(at, list, 5, &buffer);
    defer request.deinit();
    var idle: usize = 0;
    const outcome = while (true) {
        const next = try request.advance();
        if (next != .waiting) break next;
        try wait(&request.exchange, &idle);
    };
    try std.testing.expectEqualStrings("{\"tools\":[]}", outcome.answered.result);

    try readUntil(&stream, "notifications/tools/list_changed", &got, &length);
    listening.finish();
}

fn subscribe(at: Transport.Server, id: u64, bytes: *[1024]u8, stream: *Exchange) !void {
    var writer: std.Io.Writer = .fixed(bytes);
    try stream.init(at, try post.writeListen(&writer, at.bearer_token, .{ .name = "rui", .version = "test" }, id), null);
}

fn expectConnectionEnd(exchange: *Exchange) !void {
    var idle: usize = 0;
    while (true) {
        const event = exchange.advance() catch return;
        switch (event) {
            .waiting => try wait(exchange, &idle),
            .head, .body => {},
            .end => return error.ChunkedEndAfterDrop,
        }
    }
}

test "EXR-82 a finished listen stream sends its completion result and then the chunked end" {
    var listening: Listening = .{};
    var script: Script = .{ .reply = jsonReply("{}"), .listening = &listening };
    try script.start();
    defer script.stop();
    var transport: Transport = undefined;
    try transport.init(std.testing.allocator, std.testing.io, .{});
    defer transport.deinit();
    const at = try transport.testingServer(script.port, "t");

    var request: [1024]u8 = undefined;
    var stream: Exchange = undefined;
    try subscribe(at, 1, &request, &stream);
    defer stream.deinit();
    var got: [2048]u8 = undefined;
    var length: usize = 0;
    try readUntil(&stream, "subscriptions/acknowledged", &got, &length);

    listening.finish();
    try readUntil(&stream, "\"resultType\":\"complete\"", &got, &length);
    var idle: usize = 0;
    while (true) {
        switch (try stream.advance()) {
            .end => break,
            .waiting => try wait(&stream, &idle),
            .head, .body => {},
        }
    }
}

test "EXR-83 a dropped listen stream ends for the client without a chunked end" {
    var listening: Listening = .{};
    var script: Script = .{ .reply = jsonReply("{}"), .listening = &listening };
    try script.start();
    defer script.stop();
    var transport: Transport = undefined;
    try transport.init(std.testing.allocator, std.testing.io, .{});
    defer transport.deinit();
    const at = try transport.testingServer(script.port, "t");

    var request: [1024]u8 = undefined;
    var stream: Exchange = undefined;
    try subscribe(at, 1, &request, &stream);
    defer stream.deinit();
    var got: [2048]u8 = undefined;
    var length: usize = 0;
    try readUntil(&stream, "subscriptions/acknowledged", &got, &length);

    listening.drop();
    try expectConnectionEnd(&stream);
}

test "EXR-84 a subscribe the server refuses with 405 gets that status and holds no stream" {
    var listening: Listening = .{ .opening = .{ .status = 405 } };
    var script: Script = .{ .reply = jsonReply("{}"), .listening = &listening };
    try script.start();
    defer script.stop();
    var transport: Transport = undefined;
    try transport.init(std.testing.allocator, std.testing.io, .{});
    defer transport.deinit();
    const at = try transport.testingServer(script.port, "t");

    var request: [1024]u8 = undefined;
    var stream: Exchange = undefined;
    try subscribe(at, 1, &request, &stream);
    defer stream.deinit();
    var idle: usize = 0;
    var status: u16 = 0;
    while (status == 0) {
        switch (try stream.advance()) {
            .head => |head| status = head.status,
            .waiting => try wait(&stream, &idle),
            .body, .end => return error.StreamEnded,
        }
    }
    try std.testing.expectEqual(@as(u16, 405), status);
    try std.testing.expectEqual(@as(u64, 0), listening.accepted());
}

test "EXR-85 an acknowledgment whose filter drops toolsListChanged says so on the wire" {
    var listening: Listening = .{ .opening = .{ .acknowledge = .{ .tools = false } } };
    var script: Script = .{ .reply = jsonReply("{}"), .listening = &listening };
    try script.start();
    defer script.stop();
    var transport: Transport = undefined;
    try transport.init(std.testing.allocator, std.testing.io, .{});
    defer transport.deinit();
    const at = try transport.testingServer(script.port, "t");

    var request: [1024]u8 = undefined;
    var stream: Exchange = undefined;
    try subscribe(at, 1, &request, &stream);
    defer stream.deinit();
    var got: [2048]u8 = undefined;
    var length: usize = 0;
    try readUntil(&stream, "subscriptions/acknowledged", &got, &length);
    try std.testing.expect(std.mem.indexOf(u8, got[0..length], "toolsListChanged") == null);
    try std.testing.expect(std.mem.indexOf(u8, got[0..length], "\"notifications\":{}") != null);
    try std.testing.expectEqual(@as(u64, 1), listening.accepted());
}

test "EXR-86 a second listen subscribe closes the first stream and the pushes reach only the second" {
    var listening: Listening = .{};
    var script: Script = .{ .reply = jsonReply("{}"), .listening = &listening };
    try script.start();
    defer script.stop();
    var transport: Transport = undefined;
    try transport.init(std.testing.allocator, std.testing.io, .{});
    defer transport.deinit();
    const at = try transport.testingServer(script.port, "t");

    var first_request: [1024]u8 = undefined;
    var first: Exchange = undefined;
    try subscribe(at, 1, &first_request, &first);
    defer first.deinit();
    var first_got: [2048]u8 = undefined;
    var first_length: usize = 0;
    try readUntil(&first, "subscriptions/acknowledged", &first_got, &first_length);

    var second_request: [1024]u8 = undefined;
    var second: Exchange = undefined;
    try subscribe(at, 2, &second_request, &second);
    defer second.deinit();
    var second_got: [2048]u8 = undefined;
    var second_length: usize = 0;
    try readUntil(&second, "subscriptionId\":2", &second_got, &second_length);

    try expectConnectionEnd(&first);
    listening.push("data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\"}\n\n");
    try readUntil(&second, "notifications/tools/list_changed", &second_got, &second_length);
    try std.testing.expectEqual(@as(u64, 2), listening.accepted());
}

test "a scripted server stops while a client holds a connection without sending" {
    const io = std.testing.io;
    var script: Script = .{ .reply = jsonReply("{}") };
    try script.start();
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(script.port) };
    const silent = address.connect(io, .{ .mode = .stream }) catch |err| {
        script.stop();
        return err;
    };
    defer silent.close(io);
    script.stop();
    try std.testing.expect(!script.request_received.load(.acquire));
}
