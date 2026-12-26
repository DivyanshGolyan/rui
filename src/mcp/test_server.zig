const std = @import("std");
const Waker = @import("os").Waker;

const Script = @This();

listener: std.posix.fd_t = -1,
port: u16 = 0,
thread: ?std.Thread = null,
reply: []const u8,
route: ?*const fn (*Script) ?[]const u8 = null,
more: []const []const u8 = &.{},
hold_reply: bool = false,
gate_request: usize = 0,
gated_fd: std.atomic.Value(std.posix.fd_t) = .init(-1),
listening: ?*Listening = null,
request_received: std.atomic.Value(bool) = .init(false),
requests: std.atomic.Value(usize) = .init(0),
connection_closed: std.atomic.Value(bool) = .init(false),
stopped: ?Waker = null,
seen: [4096]u8 = undefined,
seen_len: usize = 0,

pub const Listening = struct {
    pub const Opening = union(enum) {
        acknowledge: struct { tools: bool },
        status: u16,
    };

    opening: Opening = .{ .acknowledge = .{ .tools = true } },
    opens: std.atomic.Value(u64) = .init(0),
    id: u64 = 0,
    fd: std.atomic.Value(std.posix.fd_t) = .init(-1),
    settled: std.atomic.Value(bool) = .init(true),

    fn open(self: *Listening, socket: std.posix.fd_t, id: u64) bool {
        self.settled.store(false, .release);
        defer self.settled.store(true, .release);
        switch (self.opening) {
            .acknowledge => |ack| {
                var event: [1024]u8 = undefined;
                const text = std.fmt.bufPrint(&event, "data: {{\"jsonrpc\":\"2.0\",\"method\":\"notifications/subscriptions/acknowledged\"," ++
                    "\"params\":{{\"_meta\":{{\"io.modelcontextprotocol/subscriptionId\":{d}}}," ++
                    "\"notifications\":{s}}}}}\n\n", .{ id, if (ack.tools) "{\"toolsListChanged\":true}" else "{}" }) catch unreachable;
                if (!sendAll(socket, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n")) return false;
                if (!sendChunk(socket, text)) return false;
                self.id = id;
                const previous = self.fd.swap(socket, .acq_rel);
                if (previous >= 0) _ = std.c.close(previous);
                _ = self.opens.fetchAdd(1, .acq_rel);
                return true;
            },
            .status => |status| {
                var head: [128]u8 = undefined;
                const text = std.fmt.bufPrint(&head, "HTTP/1.1 {d} Refused\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{status}) catch unreachable;
                _ = sendAll(socket, text);
                return false;
            },
        }
    }

    fn held(self: *Listening) std.posix.fd_t {
        while (!self.settled.load(.acquire)) std.atomic.spinLoopHint();
        return self.fd.load(.acquire);
    }

    pub fn push(self: *Listening, event: []const u8) void {
        const socket = self.held();
        if (socket < 0) return;
        _ = sendChunk(socket, event);
    }

    pub fn finish(self: *Listening) void {
        const socket = self.held();
        if (socket < 0) return;
        var event: [256]u8 = undefined;
        const text = std.fmt.bufPrint(&event, "data: {{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"resultType\":\"complete\"," ++
            "\"_meta\":{{\"io.modelcontextprotocol/subscriptionId\":{d}}}}}}}\n\n", .{ self.id, self.id }) catch unreachable;
        _ = sendChunk(socket, text);
        _ = sendAll(socket, "0\r\n\r\n");
        self.release(socket);
    }

    pub fn drop(self: *Listening) void {
        const socket = self.held();
        if (socket >= 0) self.release(socket);
    }

    pub fn accepted(self: *Listening) u64 {
        _ = self.held();
        return self.opens.load(.acquire);
    }

    fn release(self: *Listening, socket: std.posix.fd_t) void {
        if (self.fd.cmpxchgStrong(socket, -1, .acq_rel, .acquire) == null) _ = std.c.close(socket);
    }

    fn close(self: *Listening) void {
        const socket = self.fd.swap(-1, .acq_rel);
        if (socket >= 0) _ = std.c.close(socket);
    }
};

pub fn start(self: *Script) !void {
    // Darwin: refuses a connect beyond a full backlog, where Linux queues it,
    // and std's backlog is ample.
    const server = try (try std.Io.net.IpAddress.parseLiteral("127.0.0.1:0")).listen(std.testing.io, .{});
    self.listener = server.socket.handle;
    errdefer _ = std.c.close(self.listener);
    self.port = server.socket.address.getPort();
    self.stopped = try .init();
    errdefer self.stopped.?.deinit();
    self.thread = try std.Thread.spawn(.{}, serveAll, .{self});
}

fn serveAll(self: *Script) void {
    var answered: usize = 0;
    while (answered <= self.more.len) {
        if (self.serve(answered) catch return) answered += 1;
    }
}

fn awaitInput(self: *const Script, fd: std.posix.fd_t) !void {
    var fds = [_]std.posix.pollfd{
        .{ .fd = self.stopped.?.read_fd, .events = std.posix.POLL.IN, .revents = 0 },
        .{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 },
    };
    _ = try std.posix.poll(&fds, -1);
    if (fds[0].revents != 0) return error.Stopped;
}

fn serve(self: *Script, answered: usize) !bool {
    try self.awaitInput(self.listener);
    const fd_ = std.c.accept(self.listener, null, null);
    if (fd_ < 0) return true;
    var held = false;
    defer if (!held) {
        _ = std.c.close(fd_);
    };
    self.seen_len = 0;
    while (!self.requestIn()) {
        try self.awaitInput(fd_);
        const read = std.c.recv(fd_, self.seen[self.seen_len..].ptr, self.seen.len - self.seen_len, 0);
        if (read <= 0) return true;
        self.seen_len += @intCast(read);
    }
    if (isSubscribe(self.seen[0..self.seen_len])) {
        if (self.listening) |listening| {
            held = listening.open(fd_, subscribeId(self.seen[0..self.seen_len]));
        } else {
            _ = sendAll(fd_, "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
        }
        return false;
    }
    self.request_received.store(true, .release);
    if (self.gate_request == self.requests.load(.acquire) + 1) {
        self.gated_fd.store(fd_, .release);
        held = true;
        _ = self.requests.fetchAdd(1, .acq_rel);
        return true;
    }
    _ = self.requests.fetchAdd(1, .acq_rel);
    if (self.hold_reply) {
        try self.awaitInput(fd_);
        var byte: [1]u8 = undefined;
        self.connection_closed.store(std.c.recv(fd_, &byte, byte.len, 0) == 0, .release);
        return true;
    }
    if (self.route) |route| if (route(self)) |response| {
        _ = sendAll(fd_, response);
        return false;
    };
    _ = sendAll(fd_, if (answered == 0) self.reply else self.more[answered - 1]);
    return true;
}

fn isSubscribe(seen: []const u8) bool {
    return std.mem.indexOf(u8, seen, "\r\nmcp-method: subscriptions/listen\r\n") != null;
}

fn subscribeId(seen: []const u8) u64 {
    const key = "\"id\":";
    const at = (std.mem.indexOf(u8, seen, key) orelse return 0) + key.len;
    var end = at;
    while (end < seen.len and std.ascii.isDigit(seen[end])) end += 1;
    return std.fmt.parseInt(u64, seen[at..end], 10) catch 0;
}

fn sendAll(socket: std.posix.fd_t, bytes: []const u8) bool {
    var written: usize = 0;
    while (written < bytes.len) {
        const sent = std.c.send(socket, bytes[written..].ptr, bytes.len - written, 0);
        if (sent <= 0) return false;
        written += @intCast(sent);
    }
    return true;
}

fn sendChunk(socket: std.posix.fd_t, bytes: []const u8) bool {
    var chunk: [2048]u8 = undefined;
    const text = std.fmt.bufPrint(&chunk, "{x}\r\n{s}\r\n", .{ bytes.len, bytes }) catch unreachable;
    return sendAll(socket, text);
}

fn requestIn(self: *const Script) bool {
    const seen = self.seen[0..self.seen_len];
    const head_end = (std.mem.indexOf(u8, seen, "\r\n\r\n") orelse return false) + 4;
    var lines = std.mem.splitSequence(u8, seen[0 .. head_end - 4], "\r\n");
    const length = while (lines.next()) |line| {
        if (std.ascii.startsWithIgnoreCase(line, "content-length:"))
            break std.fmt.parseInt(usize, std.mem.trim(u8, line["content-length:".len..], " "), 10) catch unreachable;
    } else 0;
    return seen.len >= head_end + length;
}

pub fn sendGated(self: *Script, bytes: []const u8) bool {
    const socket = self.gated_fd.load(.acquire);
    return socket >= 0 and sendAll(socket, bytes);
}

pub fn releaseGated(self: *Script, reply: []const u8) bool {
    const socket = self.gated_fd.swap(-1, .acq_rel);
    if (socket < 0) return false;
    _ = sendAll(socket, reply);
    _ = std.c.close(socket);
    return true;
}

pub fn request(self: *const Script) []const u8 {
    return self.seen[0..self.seen_len];
}

pub fn stop(self: *Script) void {
    const gated = self.gated_fd.swap(-1, .acq_rel);
    if (gated >= 0) _ = std.c.close(gated);
    if (self.stopped) |*stopped| stopped.wake();
    if (self.thread) |thread| thread.join();
    if (self.stopped) |*stopped| stopped.deinit();
    const late = self.gated_fd.swap(-1, .acq_rel);
    if (late >= 0) _ = std.c.close(late);
    if (self.listening) |listening| listening.close();
    _ = std.c.close(self.listener);
}

pub fn jsonReply(comptime body: []const u8) []const u8 {
    return std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n", .{body.len}) ++ body;
}

pub fn listReply(comptime names: []const []const u8) []const u8 {
    const body = comptime blk: {
        var text: []const u8 = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[";
        for (names, 0..) |name, index| {
            if (index != 0) text = text ++ ",";
            text = text ++ "{\"name\":\"" ++ name ++ "\",\"inputSchema\":{\"type\":\"object\"}}";
        }
        break :blk text ++ "]}}";
    };
    return jsonReply(body);
}
