const std = @import("std");
const http = @import("../http.zig");
const Clock = @import("Clock.zig");
const Peer = @import("Peer.zig");
const PartialResponse = @This();

pub const Event = enum { cancel, deadline, shorten };
pub const budget_ns = 100 * std.time.ns_per_ms;

threadlocal var active: *PartialResponse = undefined;

peer: *Peer,
io: std.Io,
deadline: std.Io.Clock.Timestamp,
cancel: std.atomic.Value(bool) = .init(false),
event: Event,
status: u16,
received: bool = false,
wait_ms: ?u32 = null,

pub fn start(self: *PartialResponse, event: Event, status: u16) !void {
    const io = Clock.start();
    self.* = .{
        .peer = try Peer.start(std.testing.allocator, .{ .on_request = respond }),
        .io = io,
        .deadline = .fromNow(io, .{ .clock = .awake, .raw = .fromNanoseconds(budget_ns) }),
        .event = event,
        .status = status,
    };
    active = self;
    http.test_access.on_head = onHead;
    http.test_access.before_wait = pump;
}

pub fn stop(self: *PartialResponse) void {
    http.test_access.before_wait = null;
    http.test_access.on_head = null;
    self.peer.stop();
}

fn respond(peer: *Peer, stream: *Peer.Stream) void {
    peer.respondHeadOnly(stream, active.status);
}

fn onHead() void {
    active.received = true;
    switch (active.event) {
        .cancel => active.cancel.store(true, .release),
        .deadline => Clock.advance(budget_ns),
        .shorten => Clock.advance(80 * std.time.ns_per_ms + 500 * std.time.ns_per_us),
    }
}

pub fn cancelled() bool {
    return active.cancel.load(.acquire);
}

fn pump(client: *http.Client, timeout_ms: u32) http.DriveError!void {
    if (active.received) {
        active.wait_ms = timeout_ms;
        Clock.advance(budget_ns);
        client.wake();
        return;
    }
    active.peer.pump() catch return error.PollFailed;
}

pub fn expectWaitAfterHead(self: *const PartialResponse, expected_ms: ?u32) !void {
    try std.testing.expect(self.received);
    try std.testing.expectEqual(expected_ms, self.wait_ms);
}
