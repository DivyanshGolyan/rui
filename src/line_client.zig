const std = @import("std");
const line_wire = @import("line_wire.zig");
const client = @import("client.zig");
const host_link = @import("host_link.zig");
const protocol = @import("protocol.zig");
const protocol_reply = @import("protocol_reply.zig");
// Test-only: the server side and the ring the round trip drives.
const intake = @import("line_intake.zig");
const change_ring = @import("change_ring.zig");
const socket_fixture = @import("socket_fixture.zig");

pub const input_bytes = line_wire.max_frame_bytes + line_wire.prefix_bytes;

/// Decides nothing: retry, timeout and reconnect belong to the core machine that owns the line.
pub const Line = struct {
    socket: std.posix.fd_t,
    input: [input_bytes]u8 = undefined,
    filled: usize = 0,
    closed: bool = false,

    pub fn fd(self: *const Line) std.posix.fd_t {
        return self.socket;
    }

    pub fn read(self: *Line) !usize {
        std.debug.assert(!self.closed);
        std.debug.assert(self.filled < self.input.len);
        const count = try client.readLine(self.socket, self.input[self.filled..]);
        self.filled += count;
        return count;
    }

    pub fn next(self: *Line) !?line_wire.ServerFrame {
        const frame = line_wire.nextFrame(self.input[0..self.filled]) catch |err| {
            self.close();
            return err;
        } orelse return null;
        // The payload points into the buffer, so parse before the buffer shifts.
        const parsed = line_wire.parseServer(frame.payload) catch |err| {
            self.close();
            return err;
        };
        const rest = self.filled - frame.consumed;
        std.mem.copyForwards(u8, self.input[0..rest], self.input[frame.consumed..self.filled]);
        self.filled = rest;
        return parsed;
    }

    pub fn watch(self: *Line, mode: line_wire.Watch, sessions: []const line_wire.Id) !void {
        var payload: [line_wire.max_frame_bytes]u8 = undefined;
        var frame: [input_bytes]u8 = undefined;
        const text = line_wire.formatWatch(mode, sessions, &payload);
        const length = line_wire.writeFrame(&frame, text);
        try client.writeLine(self.socket, frame[0..length]);
    }

    pub fn close(self: *Line) void {
        if (self.closed) return;
        self.closed = true;
        client.closeLine(self.socket);
    }
};

/// What a refused upgrade means for host_link.
pub fn refusal(failure: protocol_reply.ReadFailure) host_link.Refusal {
    if (failure.diagnostic.code.eql("line_capacity_exhausted")) return .capacity;
    if (failure.diagnostic.code.eql("host_instance_changed")) return .instance_changed;
    if (failure.status == 404) return .no_line_route;
    return .other;
}

pub const Opened = union(enum) {
    line: Line,
    refused: protocol_reply.ReadFailure,
};

/// Opens a line; `requests`' cancellation and `until` bound the connect, the upgrade and its answer.
pub fn open(requests: client.Requests, until: ?i128, socket: []const u8, instance: ?*const protocol.InstanceId, use: line_wire.Use) !Opened {
    const fd = try client.connectLine(requests, socket, until);
    errdefer client.closeLine(fd);
    try client.sendLineUpgrade(requests, fd, instance, use, until);
    return switch (try client.readLineUpgrade(requests, fd, until)) {
        .switched => .{ .line = .{ .socket = fd } },
        .refused => |failure| blk: {
            client.closeLine(fd);
            break :blk .{ .refused = failure };
        },
    };
}

fn socketPair() ![2]std.posix.fd_t {
    var fds: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &fds) != 0) return error.SocketPairFailed;
    return fds;
}

fn peerWrite(fd: std.posix.fd_t, bytes: []const u8) !void {
    try std.testing.expectEqual(@as(isize, @intCast(bytes.len)), std.c.write(fd, bytes.ptr, bytes.len));
}

// Polls without waiting, so an empty socket returns 0 instead of blocking the test.
fn readAvailable(fd: std.posix.fd_t, out: []u8) usize {
    var ready = [_]std.c.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
    if (std.c.poll(&ready, 1, 0) <= 0) return 0;
    const count = std.c.read(fd, out.ptr, out.len);
    return if (count > 0) @intCast(count) else 0;
}

fn step(pool: *intake.Pool, polls: *std.ArrayList(std.c.pollfd), now_ms: u64) !void {
    polls.clearRetainingCapacity();
    try pool.appendPolls(std.testing.allocator, polls, now_ms);
    const count = std.c.poll(polls.items.ptr, @intCast(polls.items.len), 0);
    try std.testing.expect(count >= 0);
    pool.service(polls.items, now_ms);
    pool.reap(now_ms);
}

fn record(ring: *change_ring.Ring, generation: u64, session: []const u8) void {
    var touched: change_ring.Touched = .{};
    touched.add(.{ .session = session[0..6].*, .workspace = 1 });
    ring.record(generation, &touched);
}

fn wakeIntake(pool: *intake.Pool, ring: *const change_ring.Ring) void {
    pool.rearm();
    pool.capture(ring);
    pool.onWake();
}

const head_bytes = 512;

// Reads the request head up to its blank line; a GET carries no body to wait for.
fn readHead(fd: std.posix.fd_t, buffer: []u8) ![]const u8 {
    var used: usize = 0;
    while (std.mem.indexOf(u8, buffer[0..used], "\r\n\r\n") == null) {
        if (used == buffer.len) return error.RequestHeadTooLong;
        const count = std.c.read(fd, buffer[used..].ptr, buffer.len - used);
        if (count <= 0) return error.RequestEnded;
        used += @intCast(count);
    }
    const end = std.mem.indexOf(u8, buffer[0..used], "\r\n\r\n").? + 4;
    return buffer[0..end];
}

// The Host's side of one exchange: take the request, answer with the bytes given, then close.
// Closing on every path lets a client blocked on its answer see end of file instead of waiting.
fn answer(io: std.Io, listener: *std.Io.net.Server, request: []u8, reply: []const u8) ![]const u8 {
    const stream = try listener.accept(io);
    defer stream.close(io);
    const head = try readHead(stream.socket.handle, request);
    if (reply.len != 0) try peerWrite(stream.socket.handle, reply);
    return head;
}

fn runOpen(path: []const u8, instance: ?*const protocol.InstanceId, use: line_wire.Use, outcome: *anyerror!Opened) void {
    outcome.* = open(.{ .io = std.Io.Threaded.global_single_threaded.io() }, null, path, instance, use);
}

const Exchange = struct {
    head: []const u8,
    outcome: anyerror!Opened,
};

fn exchange(instance: ?*const protocol.InstanceId, use: line_wire.Use, reply: []const u8, request: []u8) !Exchange {
    const io = std.testing.io;
    var fixture = try socket_fixture.Directory.init();
    defer fixture.cleanup();
    var address_buffer: [socket_fixture.max_path_bytes]u8 = undefined;
    const address = try fixture.address("line.sock", &address_buffer);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    var outcome: anyerror!Opened = undefined;
    const thread = try std.Thread.spawn(.{}, runOpen, .{ address.path, instance, use, &outcome });
    const head = answer(io, &listener, request, reply) catch |err| {
        thread.join();
        return err;
    };
    thread.join();
    return .{ .head = head, .outcome = outcome };
}

test "a Host that accepts but never answers the upgrade cannot hold the opener past its deadline or cancellation" {
    const io = std.testing.io;
    var fixture = try socket_fixture.Directory.init();
    defer fixture.cleanup();
    var address_buffer: [socket_fixture.max_path_bytes]u8 = undefined;
    const address = try fixture.address("line.sock", &address_buffer);
    // Listening without accepting: the connect lands in the backlog and no answer ever comes.
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    const requests: client.Requests = .{ .io = io };
    const now = std.Io.Clock.Timestamp.now(io, .awake).raw.nanoseconds;
    if (open(requests, now + 50 * std.time.ns_per_ms, address.path, null, .background)) |opened| {
        var line = opened.line;
        line.close();
        return error.TestUnexpectedResult;
    } else |_| {}
    var stopped: client.Cancellation = .{};
    stopped.requestStop();
    try std.testing.expectError(error.Cancelled, open(.{ .io = io, .cancellation = &stopped }, null, address.path, null, .background));
}

fn expectUpgradeHead(head: []const u8, instance: ?*const protocol.InstanceId, use: line_wire.Use) !void {
    try std.testing.expect(std.mem.startsWith(u8, head, "GET /v1/line HTTP/1.1\r\n"));
    const required = [_][]const u8{
        "\r\nConnection: Upgrade\r\n",
        "\r\nUpgrade: " ++ line_wire.upgrade_token ++ "\r\n",
        "\r\nX-Rui-Wire-Version: " ++ protocol.wire_version ++ "\r\n",
    };
    for (required) |needle| try std.testing.expect(std.mem.indexOf(u8, head, needle) != null);
    var use_line: [64]u8 = undefined;
    const use_needle = try std.fmt.bufPrint(&use_line, "\r\n{s}: {s}\r\n", .{ line_wire.use_header, @tagName(use) });
    try std.testing.expect(std.mem.indexOf(u8, head, use_needle) != null);
    const id = instance orelse {
        try std.testing.expect(std.mem.indexOf(u8, head, "X-Rui-Host-Instance") == null);
        return;
    };
    var expected: [64]u8 = undefined;
    const line = try std.fmt.bufPrint(&expected, "\r\nX-Rui-Host-Instance: {s}\r\n", .{std.fmt.bytesToHex(id.*, .lower)});
    try std.testing.expect(std.mem.indexOf(u8, head, line) != null);
}

test "a line opened through open round trips with the pool: hello, one watched change, resync, then failed" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const wake = try socketPair();
    defer for (wake) |fd| {
        _ = std.c.close(fd);
    };
    var ring: change_ring.Ring = .{};
    var polls: std.ArrayList(std.c.pollfd) = .empty;
    defer polls.deinit(allocator);

    var fixture = try socket_fixture.Directory.init();
    defer fixture.cleanup();
    var address_buffer: [socket_fixture.max_path_bytes]u8 = undefined;
    const address = try fixture.address("line.sock", &address_buffer);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);

    // open blocks until the Host answers 101, so it runs on its own thread while the test plays the pool.
    const instance: protocol.InstanceId = @splat(0xab);
    var outcome: anyerror!Opened = undefined;
    const thread = try std.Thread.spawn(.{}, runOpen, .{ address.path, &instance, .interactive, &outcome });
    var joined = false;
    defer if (!joined) thread.join();

    var request: [head_bytes]u8 = undefined;
    const accepted = try listener.accept(io);
    var owned: ?std.posix.fd_t = accepted.socket.handle;
    defer if (owned) |fd| {
        _ = std.c.close(fd);
    };
    try expectUpgradeHead(try readHead(accepted.socket.handle, &request), &instance, .interactive);

    var pool: intake.Pool = .{};
    pool.attach(wake[1], 4);
    defer pool.deinit();
    const index = try pool.open(allocator, instance, accepted.socket.handle, "", .interactive, 0);
    owned = null;
    pool.admit(index, ring.newest);
    try step(&pool, &polls, 0);
    thread.join();
    joined = true;

    var line = switch (try outcome) {
        .line => |opened| opened,
        .refused => return error.TestExpectedSwitch,
    };
    defer line.close();

    _ = try line.read();
    try std.testing.expect(std.meta.activeTag((try line.next()).?) == .hello);

    const watched = [_]line_wire.Id{"k7m2qx".*};
    try line.watch(.{ .sessions = 1 }, &watched);
    try step(&pool, &polls, 0);
    // A watch owes each watched Session one catch-up changed frame.
    _ = try line.read();
    const caught_up = (try line.next()).?;
    try std.testing.expectEqualStrings("k7m2qx", &caught_up.changed);

    record(&ring, 1, "a00000");
    wakeIntake(&pool, &ring);
    try step(&pool, &polls, 0);
    var sink: [256]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), readAvailable(line.fd(), &sink));

    record(&ring, 2, "k7m2qx");
    wakeIntake(&pool, &ring);
    try step(&pool, &polls, 0);
    _ = try line.read();
    const changed = (try line.next()).?;
    try std.testing.expectEqualStrings("k7m2qx", &changed.changed);

    try line.watch(.all, &.{});
    try step(&pool, &polls, 0);
    // Watch all owes a resync at once.
    _ = try line.read();
    try std.testing.expect(std.meta.activeTag((try line.next()).?) == .resync);

    const first = ring.newest + 1;
    var generation = first;
    while (generation < first + change_ring.capacity + 1) : (generation += 1) {
        record(&ring, generation, "k7m2qx");
    }
    wakeIntake(&pool, &ring);
    try step(&pool, &polls, 0);
    _ = try line.read();
    try std.testing.expect(std.meta.activeTag((try line.next()).?) == .resync);

    pool.failAll(.store_failed, 0);
    try step(&pool, &polls, 0);
    _ = try line.read();
    const failed = (try line.next()).?;
    try std.testing.expectEqual(line_wire.Failure.store_failed, failed.failed);
    try std.testing.expectEqual(@as(usize, 0), try line.read());
}

test "open asks for the line upgrade with the Host instance only when one is given, and a 101 opens a line" {
    const id: protocol.InstanceId = @splat(0x5c);
    const reply = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: " ++ line_wire.upgrade_token ++ "\r\nConnection: Upgrade\r\n\r\n";
    for ([_]?*const protocol.InstanceId{ null, &id }) |instance| {
        var request: [head_bytes]u8 = undefined;
        const exchanged = try exchange(instance, .background, reply, &request);
        try expectUpgradeHead(exchanged.head, instance, .background);
        var line = switch (try exchanged.outcome) {
            .line => |opened| opened,
            .refused => return error.TestExpectedSwitch,
        };
        line.close();
    }
}

// Writes a 101 head, then a frame, in one write: the frame must survive the head's read.
test "a 101 answer switches the line, and a frame sent with the head is kept" {
    const head = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: " ++ line_wire.upgrade_token ++ "\r\nConnection: Upgrade\r\n\r\n";
    var reply: [512]u8 = undefined;
    @memcpy(reply[0..head.len], head);
    const length = line_wire.writeFrame(reply[head.len..], "{\"type\":\"resync\"}");
    var request: [head_bytes]u8 = undefined;
    const exchanged = try exchange(null, .interactive, reply[0 .. head.len + length], &request);
    var line = switch (try exchanged.outcome) {
        .line => |opened| opened,
        .refused => return error.TestExpectedSwitch,
    };
    defer line.close();
    _ = try line.read();
    try std.testing.expect(std.meta.activeTag((try line.next()).?) == .resync);
    try std.testing.expectEqual(@as(?line_wire.ServerFrame, null), try line.next());
}

fn expectRefusal(instance: ?*const protocol.InstanceId, status_line: []const u8, code: []const u8) !void {
    var body: [256]u8 = undefined;
    const body_text = try std.fmt.bufPrint(&body, "{{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"invocation_error\",\"code\":\"{s}\"}}", .{code});
    var head: [512]u8 = undefined;
    const head_text = try std.fmt.bufPrint(
        &head,
        "{s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nX-Rui-Wire-Version: " ++ protocol.wire_version ++ "\r\n\r\n",
        .{ status_line, body_text.len },
    );
    var reply: [768]u8 = undefined;
    @memcpy(reply[0..head_text.len], head_text);
    @memcpy(reply[head_text.len..][0..body_text.len], body_text);
    var request: [head_bytes]u8 = undefined;
    const exchanged = try exchange(instance, .interactive, reply[0 .. head_text.len + body_text.len], &request);
    try expectUpgradeHead(exchanged.head, instance, .interactive);
    switch (try exchanged.outcome) {
        .line => return error.TestExpectedRefusal,
        .refused => |failure| try std.testing.expectEqualStrings(code, failure.diagnostic.code.slice()),
    }
}

test "a 503 refusal returns the line_capacity_exhausted code, with or without a Host instance" {
    const id: protocol.InstanceId = @splat(0xab);
    for ([_]?*const protocol.InstanceId{ null, &id }) |instance| {
        try expectRefusal(instance, "HTTP/1.1 503 Service Unavailable", "line_capacity_exhausted");
    }
}

test "a 409 refusal returns the host_instance_changed code" {
    const id: protocol.InstanceId = @splat(0xab);
    try expectRefusal(&id, "HTTP/1.1 409 Conflict", "host_instance_changed");
}

test "a 200 answer instead of 101 is an error, not a line" {
    const reply = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\nX-Rui-Wire-Version: " ++ protocol.wire_version ++ "\r\n\r\n{}";
    var request: [head_bytes]u8 = undefined;
    const exchanged = try exchange(null, .interactive, reply, &request);
    try std.testing.expectError(error.InvalidResponse, exchanged.outcome);
}
