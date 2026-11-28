const std = @import("std");
const Exchange = @import("../http1/Exchange.zig");
const http1 = @import("../http1/request.zig");
const EventStream = @import("EventStream.zig");
const post = @import("post.zig");
const reply = @import("reply.zig");
const listen = @import("listen.zig");
const Connection = @import("../server_mcp_settings.zig").Server;

const Subscription = @This();

pub const request_bytes = 2048;
pub const event_bytes = 4096;

const Reading = enum { head, events, whole };

exchange: Exchange,
request: [request_bytes]u8,
id: u64,
reading: Reading,
status: u16,
stream: EventStream,
event: std.Io.Writer,
event_buffer: [event_bytes]u8,
rest: []const u8,

pub fn open(allocator: std.mem.Allocator, server: *const Connection, client: post.Client, id: u64) ?*Subscription {
    const target = http1.parseTarget(server.url.slice()) catch return null;
    const self = allocator.create(Subscription) catch return null;
    var writer: std.Io.Writer = .fixed(&self.request);
    post.writeListen(&writer, .{ .target = target, .bearer_token = server.bearer_token.slice(), .label = server.name.slice() }, client, id) catch {
        allocator.destroy(self);
        return null;
    };
    self.exchange.init(target, writer.buffered()) catch {
        allocator.destroy(self);
        return null;
    };
    self.id = id;
    self.reading = .head;
    self.status = 0;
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
        if (self.rest.len != 0) {
            const step = try self.stream.next(self.rest, &self.event);
            self.rest = self.rest[step.used..];
            if (step.dispatched) {
                const event = reply.readNotice(self.event.buffered(), self.id) catch return error.BadEvent;
                self.event.end = 0;
                return event;
            }
            continue;
        }
        switch (try self.exchange.advance()) {
            .waiting => return null,
            .head => |head| {
                self.status = head.status;
                const kind = head.field("Content-Type") orelse "";
                self.reading = if (head.status == 200 and std.mem.startsWith(u8, kind, "text/event-stream")) .events else .whole;
            },
            .body => |bytes| switch (self.reading) {
                .head => return error.BadEvent,
                .events => self.rest = bytes,
                .whole => {
                    const room = self.event.unusedCapacityLen();
                    self.event.writeAll(bytes[0..@min(room, bytes.len)]) catch unreachable;
                },
            },
            .end => return if (self.reading == .whole) self.wholeEnded() else error.Ended,
        }
    }
}

pub fn wholeEnded(self: *Subscription) listen.Event {
    const rpc: ?i64 = if (reply.readNotice(self.event.buffered(), self.id)) |event| switch (event) {
        .refused => |refusal| refusal.rpc_code,
        else => null,
    } else |_| null;
    if (self.status < 400 and rpc == null) return .dropped;
    return .{ .refused = .{ .status = if (self.status >= 400) self.status else null, .rpc_code = rpc } };
}
