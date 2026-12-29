const std = @import("std");
const Exchange = @import("Exchange.zig");
const Transport = @import("Transport.zig");
const EventStream = @import("EventStream.zig");
const post = @import("post.zig");
const reply = @import("reply.zig");
const listen = @import("listen.zig");

const Subscription = @This();

pub const request_bytes = 2048;
pub const event_bytes = 4096;

const Reading = union(enum) { head, events, whole: u16 };

exchange: Exchange,
request: [request_bytes]u8,
id: u64,
reading: Reading,
stream: EventStream,
event: std.Io.Writer,
event_buffer: [event_bytes]u8,
rest: []const u8,

pub fn open(allocator: std.mem.Allocator, target: Transport.Server, client: post.Client, id: u64) ?*Subscription {
    const self = allocator.create(Subscription) catch return null;
    var writer: std.Io.Writer = .fixed(&self.request);
    const request = post.writeListen(&writer, target.bearer_token, client, id) catch {
        allocator.destroy(self);
        return null;
    };
    self.exchange.init(target, request, null) catch {
        allocator.destroy(self);
        return null;
    };
    self.id = id;
    self.reading = .head;
    self.stream = .{};
    self.event = .fixed(&self.event_buffer);
    self.rest = &.{};
    return self;
}

pub fn close(self: *Subscription, allocator: std.mem.Allocator) void {
    self.exchange.deinit();
    allocator.destroy(self);
}

pub fn advance(self: *Subscription) ?listen.Event {
    return self.next() catch .dropped;
}

fn next(self: *Subscription) !?listen.Event {
    while (true) {
        if (try self.stream.nextMessage(&self.rest, &self.event)) {
            const event = reply.readNotice(self.event.buffered(), self.id) catch return error.BadEvent;
            self.event.end = 0;
            return event;
        }
        switch (try self.exchange.advance()) {
            .waiting => return null,
            .head => |head| self.reading = if (head.reading == .body and head.reading.body == .event_stream)
                .events
            else
                .{ .whole = head.status },
            .body => |bytes| switch (self.reading) {
                .head => return error.BadEvent,
                .events => self.rest = bytes,
                .whole => {
                    const room = self.event.unusedCapacityLen();
                    self.event.writeAll(bytes[0..@min(room, bytes.len)]) catch unreachable;
                },
            },
            .end => return switch (self.reading) {
                .whole => |status| self.wholeEnded(status),
                .head, .events => error.Ended,
            },
        }
    }
}

fn wholeEnded(self: *Subscription, status: u16) listen.Event {
    const rpc: ?i64 = if (reply.readNotice(self.event.buffered(), self.id)) |event| switch (event) {
        .refused => |refusal| refusal.rpc_code,
        else => null,
    } else |_| null;
    if (status < 400 and rpc == null) return .dropped;
    return .{ .refused = .{ .status = if (status >= 400) status else null, .rpc_code = rpc } };
}

fn expectEvents(response: []const u8, expected: []const listen.Event) !void {
    const Peer = @import("http").testing.Peer;
    const poll = @import("test_poll");
    const Drive = struct {
        peer: *Peer,
        subscription: *Subscription,
        event: ?listen.Event = null,

        fn received(self: *@This()) !bool {
            try self.peer.pump();
            self.event = self.subscription.advance();
            return self.event != null;
        }
    };
    const peer = try Peer.start(std.testing.allocator, .{ .http1_reply = response });
    defer peer.stop();
    var transport: Transport = undefined;
    try transport.init(std.testing.allocator, std.testing.io, .{});
    defer transport.deinit();
    const server = try transport.testingServer(peer.port, "");
    const subscription = open(std.testing.allocator, server, post.rui, 1) orelse return error.OpenFailed;
    defer subscription.close(std.testing.allocator);
    var drive: Drive = .{ .peer = peer, .subscription = subscription };
    for (expected) |event| {
        try poll.waitUntil(std.testing.io, poll.after(std.testing.io, .fromSeconds(5)), &drive, Drive.received);
        try std.testing.expectEqualDeep(event, drive.event.?);
    }
}

const notices = "data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/subscriptions/acknowledged\"," ++
    "\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1},\"notifications\":{\"toolsListChanged\":true}}}\n\n" ++
    "data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\"}\n\n";
const held = std.fmt.comptimePrint("Transfer-Encoding: chunked\r\n\r\n{x}\r\n{s}\r\n", .{ notices.len, notices });

test "an event stream delivers the subscription acknowledgement and tool change before HTTP end" {
    inline for (.{ "text/event-stream", "Text/Event-Stream", " \ttext/event-stream \t; charset=utf-8\t " }) |media| {
        try expectEvents("HTTP/1.1 200 OK\r\nContent-Type: " ++ media ++ "\r\n" ++ held, &.{
            .{ .acknowledged = .{ .subscription = 1, .tools = true } },
            .{ .tools_changed = null },
        });
    }
}

test "a tool change with a result drops the HTTP subscription stream" {
    const mixed = "data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\",\"result\":{}," ++
        "\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1}}}\n\n";
    const chunk = std.fmt.comptimePrint("{x}\r\n{s}\r\n", .{ mixed.len, mixed });
    try expectEvents("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n" ++ held ++ chunk, &.{
        .{ .acknowledged = .{ .subscription = 1, .tools = true } },
        .{ .tools_changed = null },
        .dropped,
    });
}

test "only a 200 response with the full event stream media type can acknowledge a subscription" {
    const ended = held ++ "0\r\n\r\n";
    try expectEvents("HTTP/1.1 200 OK\r\n" ++ ended, &.{.dropped});
    try expectEvents("HTTP/1.1 200 OK\r\nContent-Type: text/event-streamXYZ\r\n" ++ ended, &.{.dropped});
    try expectEvents("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream" ++ @as([150]u8, @splat(' ')) ++ "XYZ\r\n" ++ ended, &.{.dropped});
    try expectEvents("HTTP/1.1 405 Refused\r\nContent-Type: text/event-stream\r\n" ++ ended, &.{
        .{ .refused = .{ .status = 405, .rpc_code = null } },
    });
}

test "a whole subscription refusal keeps its JSON-RPC error with or without an HTTP error" {
    const refusal = "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32601,\"message\":\"Method not found\"}}";
    const body = std.fmt.comptimePrint("Content-Length: {d}\r\n\r\n{s}", .{ refusal.len, refusal });
    inline for (.{ "application/json", "text/event-streamXYZ" }) |media| {
        try expectEvents("HTTP/1.1 200 OK\r\nContent-Type: " ++ media ++ "\r\n" ++ body, &.{
            .{ .refused = .{ .status = null, .rpc_code = -32601 } },
        });
    }
    try expectEvents("HTTP/1.1 403 Forbidden\r\nContent-Type: application/json\r\n" ++ body, &.{
        .{ .refused = .{ .status = 403, .rpc_code = -32601 } },
    });
}
