const std = @import("std");
const line_wire = @import("line_wire.zig");
const client = @import("client.zig");
const protocol = @import("protocol.zig");
const protocol_reply = @import("protocol_reply.zig");
// Test-only: the server side and the ring the round trip drives.
const intake = @import("line_intake.zig");
const change_ring = @import("change_ring.zig");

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

pub const Opened = union(enum) {
    line: Line,
    refused: protocol_reply.ReadFailure,
};

pub fn open(socket: []const u8, instance: ?*const protocol.InstanceId) !Opened {
    const fd = try client.connectLine(socket);
    client.sendLineUpgrade(fd, instance) catch |err| {
        client.closeLine(fd);
        return err;
    };
    return accept(fd);
}

fn accept(fd: std.posix.fd_t) !Opened {
    errdefer client.closeLine(fd);
    return switch (try client.readLineUpgrade(fd)) {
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

fn acceptLine(fd: std.posix.fd_t) !Line {
    return switch (try accept(fd)) {
        .line => |line| line,
        .refused => error.TestExpectedSwitch,
    };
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

fn openLine(pool: *intake.Pool, ring: *const change_ring.Ring, fd: std.posix.fd_t, now_ms: u64) !void {
    const index = try pool.open(std.testing.allocator, @splat(0xab), fd, "", now_ms);
    pool.admit(index, ring.newest);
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

test "a line client round trips with the pool: hello, one watched change, resync, then failed" {
    const allocator = std.testing.allocator;
    const wake = try socketPair();
    defer for (wake) |fd| {
        _ = std.c.close(fd);
    };
    var pool: intake.Pool = .{};
    pool.attach(wake[1]);
    defer pool.deinit();
    var ring: change_ring.Ring = .{};
    var polls: std.ArrayList(std.c.pollfd) = .empty;
    defer polls.deinit(allocator);

    // The pool owns pair[0]; the client's Line owns pair[1].
    const pair = try socketPair();
    try openLine(&pool, &ring, pair[0], 0);
    try step(&pool, &polls, 0);
    var line = try acceptLine(pair[1]);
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

// Writes a 101 head, then a frame, in one write: the frame must survive the head's read.
test "a 101 answer switches the line, and a frame sent with the head is kept" {
    const pair = try socketPair();
    defer _ = std.c.close(pair[0]);
    var bytes: [512]u8 = undefined;
    const head = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: rui-line/1\r\nConnection: Upgrade\r\n\r\n";
    @memcpy(bytes[0..head.len], head);
    const length = line_wire.writeFrame(bytes[head.len..], "{\"type\":\"resync\"}");
    try peerWrite(pair[0], bytes[0 .. head.len + length]);

    var line = try acceptLine(pair[1]);
    defer line.close();
    _ = try line.read();
    try std.testing.expect(std.meta.activeTag((try line.next()).?) == .resync);
    try std.testing.expectEqual(@as(?line_wire.ServerFrame, null), try line.next());
}

fn expectRefusal(status_line: []const u8, code: []const u8) !void {
    const pair = try socketPair();
    defer _ = std.c.close(pair[0]);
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
    try peerWrite(pair[0], reply[0 .. head_text.len + body_text.len]);

    switch (try accept(pair[1])) {
        .line => return error.TestExpectedRefusal,
        .refused => |failure| try std.testing.expectEqualStrings(code, failure.diagnostic.code.slice()),
    }
}

test "a 503 refusal returns the line_capacity_exhausted code" {
    try expectRefusal("HTTP/1.1 503 Service Unavailable", "line_capacity_exhausted");
}

test "a 409 refusal returns the host_instance_changed code" {
    try expectRefusal("HTTP/1.1 409 Conflict", "host_instance_changed");
}

test "a 200 answer instead of 101 is an error, not a line" {
    const pair = try socketPair();
    defer _ = std.c.close(pair[0]);
    const reply = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\nX-Rui-Wire-Version: " ++ protocol.wire_version ++ "\r\n\r\n{}";
    try peerWrite(pair[0], reply);
    try std.testing.expectError(error.InvalidResponse, accept(pair[1]));
}
