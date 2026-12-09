const std = @import("std");
const socket_os = @import("os").socket;
pub const mysql = @import("mysql.zig");
pub const tls = @import("tls.zig");

/// How long one wait on the socket may last. Above InnoDB's default lock
/// wait (50 s), so a statement waiting on a lock ends with the server's
/// error rather than a lost connection.
pub const round_deadline_ms: u32 = 60_000;

pub const batch_bytes = 4 * 1024 * 1024;

const prefix_len = 5;

pub const Address = union(enum) {
    unix_socket: []const u8,
    tcp_tls: struct { host: []const u8, port: u16, trust: tls.Trust },
    tcp: struct { host: []const u8, port: u16 },
};

pub const Options = struct {
    address: Address,
    user: []const u8,
    password: []const u8,
    password_to_wipe: ?[]u8 = null,
    database: []const u8,
    deadline_ms: u32 = round_deadline_ms,
};

pub const Error = error{
    ConnectionLost,
    DeadlineExceeded,
    UntrustedPeer,
    TlsFailed,
} || mysql.Error;

pub const OpenError = Error || mysql.OptionsError || tls.ContextError || error{
    LoginRefused,
    ServerRefused,
    ConnectFailed,
    HostNotFound,
    InvalidHost,
    SystemResources,
};

const Answer = struct {
    step: enum { deliver, settings_done, lost },
    /// What the server now says of its transaction; null when the event does not say.
    in_transaction: ?bool,
};

/// What one answer from the server means: the settings' own OK is swallowed, anything else
/// while it is due means the message went wrong, and an end of results reports whether a
/// transaction is open. An error leaves that unknown, so it counts as closed.
fn readAnswer(event: mysql.Event, settings_due: bool) Answer {
    const in_transaction: ?bool = switch (event) {
        .ok => |ok| ok.status.in_transaction,
        .rows_end => |status| status.in_transaction,
        .err => false,
        else => null,
    };
    const step: @FieldType(Answer, "step") = if (!settings_due) .deliver else if (event == .ok) .settings_done else .lost;
    return .{ .step = step, .in_transaction = in_transaction };
}

test "an answer swallows the settings' OK, loses the message on anything else first, and tracks the transaction" {
    const open: mysql.Status = .{ .in_transaction = true, .autocommit = false, ._unused = false, .more_results = false, ._index_and_cursor = 0, .no_backslash_escapes = false, ._rest = 0 };
    const ok_open: mysql.Event = .{ .ok = .{ .affected_rows = 0, .status = open } };
    const err: mysql.Event = .{ .err = .{ .code = 1213, .sql_state = "40001".*, .message = "" } };
    const Case = struct { event: mysql.Event, due: bool, step: @FieldType(Answer, "step"), in_transaction: ?bool };
    const cases = [_]Case{
        .{ .event = ok_open, .due = true, .step = .settings_done, .in_transaction = true },
        .{ .event = ok_open, .due = false, .step = .deliver, .in_transaction = true },
        .{ .event = .{ .rows_end = open }, .due = false, .step = .deliver, .in_transaction = true },
        .{ .event = .{ .rows_end = open }, .due = true, .step = .lost, .in_transaction = true },
        .{ .event = err, .due = false, .step = .deliver, .in_transaction = false },
        .{ .event = err, .due = true, .step = .lost, .in_transaction = false },
        .{ .event = .row, .due = false, .step = .deliver, .in_transaction = null },
        .{ .event = .row, .due = true, .step = .lost, .in_transaction = null },
    };
    for (cases) |case| {
        const answer = readAnswer(case.event, case.due);
        try std.testing.expectEqual(case.step, answer.step);
        try std.testing.expectEqual(case.in_transaction, answer.in_transaction);
    }
}

pub const Connection = struct {
    fd: std.c.fd_t,
    deadline_ms: u32,
    client: mysql.Client,
    lost: bool,
    login_sent: bool,
    write_error: ?Error,
    queries: u64,
    inbox: [mysql.receive_buffer_min]u8,
    in_start: usize,
    in_end: usize,
    handshake: [mysql.send_buffer_min]u8,
    send_buffer: [prefix_len + batch_bytes]u8,
    writer: std.Io.Writer,
    /// Where the COMMIT ends in the batch, recorded by `writeCommit`.
    commit_mark: usize = 0,
    /// Where reads riding the batch's writes begin, recorded by `markTail`.
    tail_mark: usize = 0,
    /// Where the last sent batch ended, recorded by `sendBatch` or `markSentAtCommit`.
    sent_mark: usize = 0,
    stream_left: ?usize,
    batch_limit: usize,
    /// The one statement every message outside a transaction opens with, re-sent so no such message
    /// relies on the one before it.
    settings: []const u8,
    /// Whether the server said, as it answered the last message, that a transaction is open. A pool in
    /// front of MySQL keeps the same server connection for a transaction, so the next message skips
    /// the settings; an error leaves the server's state unknown, so the next message sends them.
    in_transaction: bool,
    /// The settings head of the message being written, fixed when it starts.
    head: usize,
    /// Whether the sent message's settings OK is still to come.
    settings_due: bool,
    context: ?tls.Context,
    session: ?tls.Session,
    tls_active: bool,
    cipher_in: [tls.max_record_bytes]u8,
    cipher_len: usize,
    cipher_out: [tls.max_record_bytes]u8,

    pub fn open(self: *Connection, options: Options, refusal: *std.Io.Writer) OpenError!void {
        defer if (options.password_to_wipe) |bytes| std.crypto.secureZero(u8, bytes);
        self.context = null;
        if (options.address == .tcp_tls) self.context = try .init(options.address.tcp_tls.trust);
        errdefer self.forgetContext();
        try self.login(options, refusal);
    }

    pub fn reopen(self: *Connection, options: Options, refusal: *std.Io.Writer) OpenError!void {
        std.debug.assert((options.address == .tcp_tls) == (self.context != null));
        try self.login(options, refusal);
    }

    fn login(self: *Connection, options: Options, refusal: *std.Io.Writer) OpenError!void {
        defer std.crypto.secureZero(u8, &self.handshake);
        self.fd = -1;
        self.deadline_ms = options.deadline_ms;
        self.lost = false;
        self.login_sent = false;
        self.write_error = null;
        self.queries = 0;
        self.in_start = 0;
        self.in_end = 0;
        self.writer = .{ .vtable = &.{ .drain = drain }, .buffer = &self.send_buffer };
        self.stream_left = null;
        self.batch_limit = batch_bytes;
        self.settings = "";
        self.settings_due = false;
        self.in_transaction = false;
        self.head = prefix_len;
        self.session = null;
        self.tls_active = false;
        self.cipher_len = 0;
        errdefer self.disconnect();
        self.client = try .init(.{
            .user = options.user,
            .password = options.password,
            .database = options.database,
            .transport = switch (options.address) {
                .unix_socket => .unix_socket,
                .tcp_tls => .tcp_tls,
                .tcp => .tcp,
            },
        });
        switch (options.address) {
            .unix_socket => |path| try self.connectUnix(path),
            .tcp => |tcp| try self.connectTcp(tcp.host, tcp.port),
            .tcp_tls => |tcp| {
                const kind: tls.HostKind = if (std.Io.net.IpAddress.parseLiteral(tcp.host)) |_| .ip_literal else |_| .dns_name;
                self.session = try .init(&self.context.?, tcp.host, kind);
                try self.connectTcp(tcp.host, tcp.port);
            },
        }
        const event = try self.next();
        if (event == .ready) return;
        refusal.print("{f}", .{event}) catch {};
        return loginError(event.err.code, self.login_sent);
    }

    pub fn close(self: *Connection) void {
        if (!self.lost and self.client.isReady()) self.transmit(&self.client.quit()) catch {};
        self.disconnect();
        self.forgetContext();
    }

    fn forgetContext(self: *Connection) void {
        if (self.context) |*context| context.deinit();
        self.context = null;
    }

    pub fn isReady(self: *const Connection) bool {
        return !self.lost and self.client.isReady();
    }

    pub fn next(self: *Connection) Error!mysql.Event {
        if (self.lost) return error.ConnectionLost;
        errdefer self.lost = true;
        while (true) {
            const step = try self.client.read(self.inbox[self.in_start..self.in_end], &self.handshake);
            self.in_start += step.consumed;
            if (step.event) |event| switch (event) {
                .send => |n| {
                    try self.transmit(self.handshake[0..n]);
                    self.login_sent = true;
                },
                .start_tls => |n| try self.startTls(n),
                else => {
                    const answer = readAnswer(event, self.settings_due);
                    self.in_transaction = answer.in_transaction orelse self.in_transaction;
                    switch (answer.step) {
                        .deliver => return event,
                        .settings_done => self.settings_due = false,
                        .lost => return error.ConnectionLost,
                    }
                },
            } else if (step.consumed == 0) try self.fill();
        }
    }

    pub fn batchRoom(self: *const Connection) usize {
        return (prefix_len + self.batch_limit) -| @max(self.writer.end, self.headLen());
    }

    pub fn useSettings(self: *Connection, settings: []const u8) void {
        std.debug.assert(self.writer.end == 0 and settings.len < self.batch_limit);
        self.settings = settings;
    }

    /// The settings the next message opens with: none inside a transaction.
    fn messageSettings(self: *const Connection) []const u8 {
        return if (self.in_transaction) "" else self.settings;
    }

    fn headLen(self: *const Connection) usize {
        return if (self.writer.end == 0) prefix_len + self.messageSettings().len else self.head;
    }

    fn startMessage(self: *Connection) void {
        const settings = self.messageSettings();
        @memcpy(self.send_buffer[prefix_len..][0..settings.len], settings);
        self.head = prefix_len + settings.len;
        self.writer.end = self.head;
    }

    pub fn limitBatch(self: *Connection, max_allowed_packet: u64) void {
        std.debug.assert(self.writer.end == 0);
        self.batch_limit = @intCast(@min(batch_bytes, max_allowed_packet -| 1024));
    }

    pub fn batchLen(self: *const Connection) usize {
        return self.writer.end -| self.headLen();
    }

    /// Drops the unsent batch; the next `batch()` starts again from the settings head.
    pub fn discardBatch(self: *Connection) void {
        self.writer.end = 0;
    }

    /// Appends the COMMIT to the batch and records where it ends, the boundary a lost commit's later reads are recovered from.
    pub fn writeCommit(self: *Connection) std.Io.Writer.Error!void {
        try self.batch().writeAll("COMMIT;");
        self.commit_mark = self.writer.end;
    }

    /// Records that the sent batch ended at the COMMIT, so nothing after it was sent.
    pub fn markSentAtCommit(self: *Connection) void {
        self.sent_mark = self.commit_mark;
    }

    /// Drops the batch bytes written after the COMMIT.
    pub fn dropCommitTail(self: *Connection) void {
        self.writer.end = self.commit_mark;
    }

    /// Records that what the batch holds so far is the message's own, and reads may follow it.
    pub fn markTail(self: *Connection) void {
        self.tail_mark = self.writer.end;
    }

    /// Drops the reads written after `markTail`, keeping the writes and any COMMIT before them.
    pub fn dropTail(self: *Connection) void {
        std.debug.assert(self.tail_mark <= self.writer.end);
        self.writer.end = self.tail_mark;
    }

    /// A copy of the sent bytes after the COMMIT, or null when memory is short.
    pub fn copyCommitTail(self: *const Connection, allocator: std.mem.Allocator) ?[]u8 {
        return allocator.dupe(u8, self.send_buffer[self.commit_mark..self.sent_mark]) catch null;
    }

    pub fn batch(self: *Connection) *std.Io.Writer {
        std.debug.assert(self.isReady() and self.stream_left == null);
        if (self.writer.end == 0) self.startMessage();
        return &self.writer;
    }

    pub fn sendBatch(self: *Connection) Error!void {
        self.sent_mark = self.writer.end;
        if (self.lost) return error.ConnectionLost;
        errdefer self.lost = true;
        std.debug.assert(self.isReady() and self.stream_left == null and self.batchLen() > 0);
        const end = self.writer.end;
        self.writer.end = 0;
        self.send_buffer[0..prefix_len].* = self.client.query(end - prefix_len) catch unreachable;
        self.queries += 1;
        self.settings_due = self.head != prefix_len;
        try self.transmit(self.send_buffer[0..end]);
    }

    pub fn beginQuery(self: *Connection, text_len: usize) (Error || mysql.QueryError)!*std.Io.Writer {
        if (self.lost) return error.ConnectionLost;
        std.debug.assert(self.isReady() and self.writer.end == 0);
        const len = self.messageSettings().len + text_len;
        self.send_buffer[0..prefix_len].* = try self.client.query(len);
        self.queries += 1;
        self.startMessage();
        self.settings_due = self.head != prefix_len;
        self.stream_left = prefix_len + len;
        return &self.writer;
    }

    pub fn endQuery(self: *Connection) Error!void {
        if (self.write_error) |err| return err;
        if (self.lost) return error.ConnectionLost;
        errdefer self.lost = true;
        try self.flushStream();
        std.debug.assert(self.stream_left.? == 0);
        self.stream_left = null;
    }

    pub fn query(self: *Connection, text: []const u8) (Error || mysql.QueryError)!void {
        const w = try self.beginQuery(text.len);
        w.writeAll(text) catch {};
        try self.endQuery();
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *Connection = @alignCast(@fieldParentPtr("writer", w));
        self.flushStream() catch |err| {
            self.write_error = err;
            self.lost = true;
            return error.WriteFailed;
        };
        for (data, 0..) |bytes, index| {
            if (index == data.len - 1 and splat == 0) break;
            if (bytes.len == 0) continue;
            const n = @min(bytes.len, w.buffer.len);
            @memcpy(w.buffer[0..n], bytes[0..n]);
            w.end = n;
            return n;
        }
        return 0;
    }

    fn flushStream(self: *Connection) Error!void {
        const bytes = self.send_buffer[0..self.writer.end];
        std.debug.assert(bytes.len <= self.stream_left.?);
        try self.transmit(bytes);
        self.stream_left.? -= bytes.len;
        self.writer.end = 0;
    }

    pub fn disconnect(self: *Connection) void {
        self.lost = true;
        if (self.session) |*session| session.deinit();
        self.session = null;
        if (self.fd >= 0) _ = std.c.close(self.fd);
        self.fd = -1;
    }

    fn connectUnix(self: *Connection, path: []const u8) OpenError!void {
        var address: std.c.sockaddr.un = std.mem.zeroes(std.c.sockaddr.un);
        if (path.len == 0 or path.len >= address.path.len or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidHost;
        address.family = std.c.AF.UNIX;
        @memcpy(address.path[0..path.len], path);
        if (@hasField(std.c.sockaddr.un, "len")) address.len = @sizeOf(std.c.sockaddr.un);
        try self.connectTo(std.c.AF.UNIX, @ptrCast(&address), @sizeOf(std.c.sockaddr.un));
    }

    fn connectTcp(self: *Connection, host: []const u8, port: u16) OpenError!void {
        var host_z: [256]u8 = undefined;
        if (host.len == 0 or host.len >= host_z.len or std.mem.indexOfScalar(u8, host, 0) != null) return error.InvalidHost;
        @memcpy(host_z[0..host.len], host);
        host_z[host.len] = 0;
        var port_z: [6]u8 = undefined;
        const service = std.fmt.bufPrintSentinel(&port_z, "{d}", .{port}, 0) catch unreachable;
        var hints: std.c.addrinfo = std.mem.zeroes(std.c.addrinfo);
        hints.family = std.c.AF.UNSPEC;
        hints.socktype = std.c.SOCK.STREAM;
        hints.flags = .{ .NUMERICSERV = true };
        var found: ?*std.c.addrinfo = null;
        if (@backingInt(std.c.getaddrinfo(host_z[0..host.len :0], service, &hints, &found)) != 0) return error.HostNotFound;
        defer if (found) |list| std.c.freeaddrinfo(list);
        var entry = found;
        while (entry) |info| : (entry = info.next) {
            const address = info.addr orelse continue;
            self.connectTo(@intCast(info.family), address, info.addrlen) catch |err| switch (err) {
                error.ConnectFailed, error.DeadlineExceeded => continue,
                else => return err,
            };
            return;
        }
        return error.ConnectFailed;
    }

    fn connectTo(self: *Connection, family: c_uint, address: *const std.c.sockaddr, len: std.c.socklen_t) OpenError!void {
        const fd = std.c.socket(family, std.c.SOCK.STREAM, 0);
        if (fd < 0) return error.SystemResources;
        errdefer {
            _ = std.c.close(fd);
            self.fd = -1;
        }
        self.fd = fd;
        if (!socket_os.configure(fd, family != std.c.AF.UNIX)) return error.SystemResources;
        while (true) switch (std.posix.errno(std.c.connect(fd, address, len))) {
            .SUCCESS => return,
            .INTR => continue,
            .INPROGRESS, .AGAIN => break,
            .NOBUFS, .NOMEM, .MFILE, .NFILE => return error.SystemResources,
            else => return error.ConnectFailed,
        };
        self.wait(std.c.POLL.OUT) catch |err| return switch (err) {
            error.DeadlineExceeded => error.DeadlineExceeded,
            else => error.ConnectFailed,
        };
        var result: c_int = 0;
        var result_len: std.c.socklen_t = @sizeOf(c_int);
        if (std.c.getsockopt(fd, std.c.SOL.SOCKET, std.c.SO.ERROR, @ptrCast(&result), &result_len) != 0 or result != 0) return error.ConnectFailed;
    }

    fn wait(self: *Connection, events: i16) Error!void {
        var fds = [_]std.c.pollfd{.{ .fd = self.fd, .events = events, .revents = 0 }};
        while (true) {
            const ready = std.c.poll(&fds, 1, @intCast(@min(self.deadline_ms, std.math.maxInt(c_int))));
            if (ready > 0) return;
            if (ready == 0) return error.DeadlineExceeded;
            if (std.posix.errno(ready) != .INTR) return error.ConnectionLost;
        }
    }

    fn sendRaw(self: *Connection, bytes: []const u8) Error!void {
        var sent: usize = 0;
        while (sent < bytes.len) {
            const count = std.c.send(self.fd, bytes[sent..].ptr, bytes.len - sent, socket_os.send_flags);
            switch (std.posix.errno(count)) {
                .SUCCESS => sent += @intCast(count),
                .INTR => {},
                .AGAIN => try self.wait(std.c.POLL.OUT),
                else => return error.ConnectionLost,
            }
        }
    }

    fn receiveRaw(self: *Connection, buffer: []u8) Error!usize {
        std.debug.assert(buffer.len > 0);
        while (true) {
            const count = std.c.recv(self.fd, buffer.ptr, buffer.len, 0);
            switch (std.posix.errno(count)) {
                .SUCCESS => return if (count == 0) error.ConnectionLost else @intCast(count),
                .INTR => {},
                .AGAIN => try self.wait(std.c.POLL.IN),
                else => return error.ConnectionLost,
            }
        }
    }

    fn transmit(self: *Connection, plain: []const u8) Error!void {
        if (!self.tls_active) return self.sendRaw(plain);
        var rest = plain;
        while (rest.len > 0) {
            var wire: tls.Wire = .{ .in = &.{}, .out = &self.cipher_out };
            // A retry after want_write passes the same bytes, as OpenSSL requires.
            const transfer = self.session.?.write(&wire, rest);
            try self.sendRaw(wire.out[0..wire.out_used]);
            switch (transfer) {
                .bytes => |count| rest = rest[count..],
                .want_write => {},
                .want_read, .closed => return error.ConnectionLost,
            }
        }
    }

    fn fill(self: *Connection) Error!void {
        if (self.in_start > 0) {
            std.mem.copyForwards(u8, &self.inbox, self.inbox[self.in_start..self.in_end]);
            self.in_end -= self.in_start;
            self.in_start = 0;
        }
        if (self.in_end == self.inbox.len) return error.ProtocolViolation;
        if (!self.tls_active) {
            self.in_end += try self.receiveRaw(self.inbox[self.in_end..]);
            return;
        }
        while (true) {
            var wire: tls.Wire = .{ .in = self.cipher_in[0..self.cipher_len], .out = &self.cipher_out };
            const transfer = self.session.?.read(&wire, self.inbox[self.in_end..]);
            try self.settle(&wire);
            switch (transfer) {
                .bytes => |count| {
                    self.in_end += count;
                    return;
                },
                .want_read => try self.receiveCipher(),
                .want_write => {},
                .closed => return error.ConnectionLost,
            }
        }
    }

    fn receiveCipher(self: *Connection) Error!void {
        if (self.cipher_len == self.cipher_in.len) return error.ConnectionLost;
        self.cipher_len += try self.receiveRaw(self.cipher_in[self.cipher_len..]);
    }

    fn settle(self: *Connection, wire: *const tls.Wire) Error!void {
        try self.sendRaw(wire.out[0..wire.out_used]);
        if (wire.in_used == 0) return;
        std.mem.copyForwards(u8, &self.cipher_in, self.cipher_in[wire.in_used..self.cipher_len]);
        self.cipher_len -= wire.in_used;
    }

    fn startTls(self: *Connection, request_len: usize) Error!void {
        if (self.in_start != self.in_end) return error.ProtocolViolation;
        try self.sendRaw(self.handshake[0..request_len]);
        const session = &self.session.?;
        while (true) {
            var wire: tls.Wire = .{ .in = self.cipher_in[0..self.cipher_len], .out = &self.cipher_out };
            const progress = session.handshake(&wire);
            try self.settle(&wire);
            switch (progress) {
                .done => break,
                .want_read => try self.receiveCipher(),
                .want_write => {},
                .untrusted_peer => return error.UntrustedPeer,
                .failed => return error.TlsFailed,
            }
        }
        self.tls_active = true;
    }
};

pub fn accessDenied(code: u16) bool {
    return switch (code) {
        1044, 1045, 1130, 1698, 1142, 1143 => true,
        else => false,
    };
}

fn loginError(code: u16, login_sent: bool) error{ LoginRefused, ServerRefused } {
    if (!login_sent) return error.ServerRefused;
    if (accessDenied(code)) return error.LoginRefused;
    return switch (code) {
        1251, 1524 => error.LoginRefused,
        else => error.ServerRefused,
    };
}

const Peer = struct {
    listener: std.c.fd_t,
    steps: []const Step,
    thread: std.Thread = undefined,
    failure: ?[]const u8 = null,
    failed_step: usize = 0,

    const Step = union(enum) {
        send: []const u8,
        expect: []const u8,
        close,
    };

    // std's listen leaves an ample backlog: Darwin refuses a connect beyond
    // a full backlog, where Linux queues it.
    fn unix(path: [:0]const u8, steps: []const Step) !Peer {
        const server = try (try std.Io.net.UnixAddress.init(path)).listen(std.testing.io, .{});
        return .{ .listener = server.socket.handle, .steps = steps };
    }

    fn tcp(port: *u16, steps: []const Step) !Peer {
        const server = try (try std.Io.net.IpAddress.parseLiteral("127.0.0.1:0")).listen(std.testing.io, .{});
        port.* = server.socket.address.getPort();
        return .{ .listener = server.socket.handle, .steps = steps };
    }

    fn start(self: *Peer) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn join(self: *Peer) !void {
        self.thread.join();
        _ = std.c.close(self.listener);
        if (self.failure) |failure| {
            std.debug.print("peer, step {d}: {s}\n", .{ self.failed_step, failure });
            return error.PeerFailed;
        }
    }

    fn run(self: *Peer) void {
        self.failure = self.serve();
    }

    fn serve(self: *Peer) ?[]const u8 {
        var fds = [_]std.c.pollfd{.{ .fd = self.listener, .events = std.c.POLL.IN, .revents = 0 }};
        if (std.c.poll(&fds, 1, 10_000) != 1) return "no connection arrived";
        const fd = std.c.accept(self.listener, null, null);
        if (fd < 0) return "accept failed";
        defer _ = std.c.close(fd);
        const timeout: std.c.timeval = .{ .sec = 10, .usec = 0 };
        _ = std.c.setsockopt(fd, std.c.SOL.SOCKET, std.c.SO.RCVTIMEO, @ptrCast(&timeout), @sizeOf(std.c.timeval));
        for (self.steps, 0..) |step, index| {
            self.failed_step = index;
            switch (step) {
                .send => |bytes| {
                    var sent: usize = 0;
                    while (sent < bytes.len) {
                        const count = std.c.send(fd, bytes[sent..].ptr, bytes.len - sent, socket_os.send_flags);
                        if (count <= 0) return "send failed";
                        sent += @intCast(count);
                    }
                },
                .expect => |bytes| {
                    var seen: usize = 0;
                    var buffer: [4096]u8 = undefined;
                    while (seen < bytes.len) {
                        const count = std.c.recv(fd, &buffer, @min(buffer.len, bytes.len - seen), 0);
                        if (count <= 0) return "the client stopped before sending what the capture holds";
                        const got = buffer[0..@intCast(count)];
                        if (!std.mem.eql(u8, got, bytes[seen..][0..got.len])) return "the client sent other bytes than the capture";
                        seen += got.len;
                    }
                },
                .close => return null,
            }
        }
        self.failed_step = self.steps.len;
        var extra: [1]u8 = undefined;
        if (std.c.recv(fd, &extra, 1, 0) != 0) return "the client sent more than the capture holds";
        return null;
    }
};

fn scriptOf(capture: mysql.Capture, steps: []Peer.Step) []const Peer.Step {
    for (capture.chunks, steps[0..capture.chunks.len]) |chunk, *step| step.* = switch (chunk[0]) {
        .server => .{ .send = chunk[1] },
        .client => .{ .expect = chunk[1] },
    };
    return steps[0..capture.chunks.len];
}

const Transcript = struct {
    text: std.Io.Writer.Allocating,
    value_open: bool = false,

    fn init() Transcript {
        return .{ .text = .init(std.testing.allocator) };
    }

    fn deinit(self: *Transcript) void {
        self.text.deinit();
    }

    fn add(self: *Transcript, event: mysql.Event) !void {
        const w = &self.text.writer;
        if (event == .bytes) {
            if (self.value_open) try w.writeByte(' ');
            self.value_open = false;
            return w.writeAll(event.bytes);
        }
        self.value_open = event == .value and event.value != null;
        if (self.text.written().len > 0) try w.writeByte('\n');
        try w.print("{f}", .{event});
    }

    fn untilReady(self: *Transcript, connection: *Connection) !void {
        while (!connection.isReady()) try self.add(try connection.next());
    }
};

fn replay(capture: mysql.Capture, address: Address, transcript: *Transcript) !void {
    const connection = try std.testing.allocator.create(Connection);
    defer std.testing.allocator.destroy(connection);
    var refusal: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer refusal.deinit();
    try connection.open(.{ .address = address, .user = capture.user, .password = capture.password, .database = "rui", .deadline_ms = 10_000 }, &refusal.writer);
    defer connection.close();
    for (capture.chunks) |chunk| {
        const bytes = chunk[1];
        if (chunk[0] != .client or bytes[3] != 0 or bytes[4] != 3) continue;
        try connection.query(bytes[5..]);
        try transcript.untilReady(connection);
    }
}

fn tmpSocket(tmp: *const std.testing.TmpDir, buffer: []u8) ![:0]const u8 {
    return std.fmt.bufPrintSentinel(buffer, ".zig-cache/tmp/{s}/mysqld.sock", .{tmp.sub_path}, 0);
}

test "a Unix socket connection sends the password, and a multi-statement query reports each statement" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [128]u8 = undefined;
    const path = try tmpSocket(&tmp, &path_buffer);
    var steps: [16]Peer.Step = undefined;
    var peer: Peer = try .unix(path, scriptOf(mysql.multi_statement, &steps));
    try peer.start();
    var transcript: Transcript = .init();
    defer transcript.deinit();
    const replayed = replay(mysql.multi_statement, .{ .unix_socket = path }, &transcript);
    try peer.join();
    try replayed;
    try std.testing.expectEqualStrings(
        \\ok 0 more no_backslash_escapes
        \\ok 0 more no_backslash_escapes
        \\ok 2 more no_backslash_escapes
        \\ok 1 more no_backslash_escapes
        \\columns 3
        \\column id longlong not_null
        \\column v var_string not_null binary
        \\column n longlong
        \\row
        \\value 1 1
        \\value 2 hi
        \\null
        \\row
        \\value 1 2
        \\value 0
        \\value 1 7
        \\rows_end no_backslash_escapes
    , transcript.text.written());
}

test "a TCP connection logs in with a cached scramble, and an error ends its query" {
    var steps: [16]Peer.Step = undefined;
    var port: u16 = 0;
    var peer: Peer = try .tcp(&port, scriptOf(mysql.cached_tcp, &steps));
    try peer.start();
    var transcript: Transcript = .init();
    defer transcript.deinit();
    const replayed = replay(mysql.cached_tcp, .{ .tcp = .{ .host = "127.0.0.1", .port = port } }, &transcript);
    try peer.join();
    try replayed;
    try std.testing.expectEqualStrings(
        \\columns 1
        \\column CURRENT_USER() var_string
        \\row
        \\value 5 rui@%
        \\rows_end
    , transcript.text.written());

    var error_steps: [16]Peer.Step = undefined;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [128]u8 = undefined;
    const path = try tmpSocket(&tmp, &path_buffer);
    var error_peer: Peer = try .unix(path, scriptOf(mysql.error_stops, &error_steps));
    try error_peer.start();
    var error_transcript: Transcript = .init();
    defer error_transcript.deinit();
    const error_replayed = replay(mysql.error_stops, .{ .unix_socket = path }, &error_transcript);
    try error_peer.join();
    try error_replayed;
    try std.testing.expectEqualStrings(
        \\ok 1 more
        \\err 1062 23000 Duplicate entry '3' for key 't.PRIMARY'
        \\columns 1
        \\column COUNT(*) longlong not_null binary
        \\row
        \\value 1 0
        \\rows_end
    , error_transcript.text.written());
}

test "a refused login reports the server's error and closes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [128]u8 = undefined;
    const path = try tmpSocket(&tmp, &path_buffer);
    var steps: [16]Peer.Step = undefined;
    const capture = mysql.wrong_password_unix;
    var peer: Peer = try .unix(path, scriptOf(capture, &steps));
    try peer.start();
    const connection = try std.testing.allocator.create(Connection);
    defer std.testing.allocator.destroy(connection);
    var refusal: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer refusal.deinit();
    const opened = connection.open(.{ .address = .{ .unix_socket = path }, .user = capture.user, .password = capture.password, .database = "rui" }, &refusal.writer);
    try peer.join();
    try std.testing.expectError(error.LoginRefused, opened);
    try std.testing.expectEqualStrings("err 1045 28000 Access denied for user 'rui'@'localhost' (using password: YES)", refusal.written());
    try std.testing.expectEqual(-1, connection.fd);
}

test "handshake server errors distinguish connection refusals from login refusals" {
    const Case = struct { code: u16, login_sent: bool, expected: OpenError };
    const cases = [_]Case{
        .{ .code = 1040, .login_sent = false, .expected = error.ServerRefused },
        .{ .code = 1045, .login_sent = false, .expected = error.ServerRefused },
        .{ .code = 1142, .login_sent = false, .expected = error.ServerRefused },
        .{ .code = 1143, .login_sent = false, .expected = error.ServerRefused },
        .{ .code = 1130, .login_sent = false, .expected = error.ServerRefused },
        .{ .code = 1045, .login_sent = true, .expected = error.LoginRefused },
        .{ .code = 1044, .login_sent = true, .expected = error.LoginRefused },
        .{ .code = 1142, .login_sent = true, .expected = error.LoginRefused },
        .{ .code = 1143, .login_sent = true, .expected = error.LoginRefused },
        .{ .code = 1698, .login_sent = true, .expected = error.LoginRefused },
        .{ .code = 1251, .login_sent = true, .expected = error.LoginRefused },
        .{ .code = 1524, .login_sent = true, .expected = error.LoginRefused },
        .{ .code = 1130, .login_sent = true, .expected = error.LoginRefused },
        .{ .code = 1040, .login_sent = true, .expected = error.ServerRefused },
        .{ .code = 1129, .login_sent = true, .expected = error.ServerRefused },
        .{ .code = 1105, .login_sent = true, .expected = error.ServerRefused },
    };
    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var path_buffer: [128]u8 = undefined;
        const path = try tmpSocket(&tmp, &path_buffer);
        var packet = [_]u8{ 0, 0, 0, 0, 0xff, 0, 0 } ++ "#HY000server refusal".*;
        std.mem.writeInt(u24, packet[0..3], packet.len - 4, .little);
        packet[3] = if (case.login_sent) 2 else 0;
        std.mem.writeInt(u16, packet[5..7], case.code, .little);
        const steps = [_]Peer.Step{ cached_login[0], cached_login[1], .{ .send = &packet } };
        var peer: Peer = try .unix(path, if (case.login_sent) &steps else steps[2..]);
        try peer.start();
        const connection = try std.testing.allocator.create(Connection);
        defer std.testing.allocator.destroy(connection);
        var refusal: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer refusal.deinit();
        const opened = connection.open(.{
            .address = .{ .unix_socket = path },
            .user = "rui",
            .password = mysql.cached_tcp.password,
            .database = "rui",
            .deadline_ms = 10_000,
        }, &refusal.writer);
        try peer.join();
        try std.testing.expectError(case.expected, opened);
        var expected_buffer: [128]u8 = undefined;
        const expected = try std.fmt.bufPrint(&expected_buffer, "err {d} HY000 server refusal", .{case.code});
        try std.testing.expectEqualStrings(expected, refusal.written());
        try std.testing.expectEqual(-1, connection.fd);
    }
}

test "an unsupported auth switch remains an auth method refusal" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [128]u8 = undefined;
    const path = try tmpSocket(&tmp, &path_buffer);
    const payload = "\xfemysql_native_password\x00";
    const packet = [_]u8{ payload.len, 0, 0, 2 } ++ payload.*;
    const steps = [_]Peer.Step{ cached_login[0], cached_login[1], .{ .send = &packet } };
    var peer: Peer = try .unix(path, &steps);
    try peer.start();
    const connection = try std.testing.allocator.create(Connection);
    defer std.testing.allocator.destroy(connection);
    const opened = openCached(connection, path, 10_000);
    try peer.join();
    try std.testing.expectError(error.AuthMethodRefused, opened);
    try std.testing.expectEqual(-1, connection.fd);
}

fn okPacket(sequence: u8, affected: u8, more: bool) [11]u8 {
    return .{ 7, 0, 0, sequence, 0, affected, 0, if (more) 0x0a else 0x02, 0, 0, 0 };
}

const cached_login = [_]Peer.Step{
    .{ .send = mysql.cached_tcp.chunks[0][1] },
    .{ .expect = mysql.cached_tcp.chunks[1][1] },
    .{ .send = mysql.cached_tcp.chunks[2][1] },
};
const quit = [_]u8{ 1, 0, 0, 0, 1 };

fn openCached(connection: *Connection, path: []const u8, deadline_ms: u32) !void {
    var buffer: [256]u8 = undefined;
    var refusal: std.Io.Writer = .fixed(&buffer);
    try connection.open(.{
        .address = .{ .unix_socket = path },
        .user = "rui",
        .password = mysql.cached_tcp.password,
        .database = "rui",
        .deadline_ms = deadline_ms,
    }, &refusal);
}

test "a statement longer than the send buffer streams behind its length, and a batch goes as one packet" {
    const allocator = std.testing.allocator;
    const long_len = 3 * batch_bytes + 17;
    const long = try allocator.alloc(u8, prefix_len + long_len);
    defer allocator.free(long);
    std.mem.writeInt(u24, long[0..3], long_len + 1, .little);
    long[3] = 0;
    long[4] = 3;
    for (long[prefix_len..], 0..) |*byte, i| byte.* = 'a' + @as(u8, @intCast(i % 26));
    const batch_text = "SET @a=1;COMMIT;SET @b=2";
    const batched = [_]u8{ batch_text.len + 1, 0, 0, 0, 3 } ++ batch_text.*;
    const first_ok = okPacket(1, 0, false);
    const more_ok = okPacket(1, 0, true);
    const commit_ok = okPacket(2, 0, true);
    const last_ok = okPacket(3, 0, false);
    const steps = cached_login ++ [_]Peer.Step{
        .{ .expect = long },     .{ .send = &first_ok },
        .{ .expect = &batched }, .{ .send = &more_ok },
        .{ .send = &commit_ok }, .{ .send = &last_ok },
        .{ .expect = &quit },
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [128]u8 = undefined;
    const path = try tmpSocket(&tmp, &path_buffer);
    var peer: Peer = try .unix(path, &steps);
    try peer.start();
    const connection = try allocator.create(Connection);
    defer allocator.destroy(connection);
    var transcript: Transcript = .init();
    defer transcript.deinit();
    const driven: anyerror!void = drive: {
        openCached(connection, path, 10_000) catch |err| break :drive err;
        defer connection.close();
        connection.query(long[prefix_len..]) catch |err| break :drive err;
        transcript.untilReady(connection) catch |err| break :drive err;
        const w = connection.batch();
        w.writeAll("SET @a=1;") catch |err| break :drive err;
        connection.writeCommit() catch |err| break :drive err;
        w.writeAll("SET @b=2") catch |err| break :drive err;
        std.testing.expectEqual(batch_bytes - batch_text.len, connection.batchRoom()) catch |err| break :drive err;
        connection.sendBatch() catch |err| break :drive err;
        const tail = connection.copyCommitTail(allocator) orelse break :drive error.OutOfMemory;
        defer allocator.free(tail);
        std.testing.expectEqualStrings("SET @b=2", tail) catch |err| break :drive err;
        transcript.untilReady(connection) catch |err| break :drive err;
        std.testing.expectEqual(2, connection.queries) catch |err| break :drive err;
        break :drive {};
    };
    try peer.join();
    try driven;
    try std.testing.expectEqualStrings("ok 0\nok 0 more\nok 0 more\nok 0", transcript.text.written());
}

fn statusOk(sequence: u8, status: u8) [11]u8 {
    return .{ 7, 0, 0, sequence, 0, 0, 0, status, 0, 0, 0 };
}

test "a message inside a transaction the server reported open skips the settings, and one after an error sends them" {
    const settings = "SET @s=1;";
    const in_trans = 0x01;
    const more = 0x08;
    const Message = struct { text: []const u8, sent: []const u8, replies: []const u8 };
    const err_packet = [_]u8{ 9, 0, 0, 1, 0xff, 0x48, 0x04, '#', '4', '2', '0', '0', '0' };
    const messages = [_]Message{
        // Outside a transaction the settings lead; the server then reports the transaction open.
        .{ .text = "START TRANSACTION", .sent = settings ++ "START TRANSACTION", .replies = &(statusOk(1, more) ++ statusOk(2, in_trans)) },
        .{ .text = "DO 1", .sent = "DO 1", .replies = &statusOk(1, in_trans) },
        // The COMMIT closes it, so the next message opens with the settings again.
        .{ .text = "COMMIT", .sent = "COMMIT", .replies = &statusOk(1, 0) },
        .{ .text = "START TRANSACTION", .sent = settings ++ "START TRANSACTION", .replies = &(statusOk(1, more) ++ statusOk(2, in_trans)) },
        // An error leaves the server's transaction unknown: the next message sends the settings.
        .{ .text = "DO 2", .sent = "DO 2", .replies = &err_packet },
        .{ .text = "ROLLBACK", .sent = settings ++ "ROLLBACK", .replies = &(statusOk(1, more) ++ statusOk(2, 0)) },
    };
    var steps: [cached_login.len + 2 * messages.len + 1]Peer.Step = undefined;
    var packets: [messages.len][64]u8 = undefined;
    @memcpy(steps[0..cached_login.len], &cached_login);
    for (messages, 0..) |message, i| {
        std.mem.writeInt(u24, packets[i][0..3], @intCast(message.sent.len + 1), .little);
        packets[i][3] = 0;
        packets[i][4] = 3;
        @memcpy(packets[i][prefix_len..][0..message.sent.len], message.sent);
        steps[cached_login.len + 2 * i] = .{ .expect = packets[i][0 .. prefix_len + message.sent.len] };
        steps[cached_login.len + 2 * i + 1] = .{ .send = message.replies };
    }
    steps[steps.len - 1] = .{ .expect = &quit };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [128]u8 = undefined;
    const path = try tmpSocket(&tmp, &path_buffer);
    var peer: Peer = try .unix(path, &steps);
    try peer.start();
    const connection = try std.testing.allocator.create(Connection);
    defer std.testing.allocator.destroy(connection);
    var transcript: Transcript = .init();
    defer transcript.deinit();
    const driven: anyerror!void = drive: {
        openCached(connection, path, 10_000) catch |err| break :drive err;
        defer connection.close();
        connection.useSettings(settings);
        for (messages) |message| {
            connection.batch().writeAll(message.text) catch |err| break :drive err;
            connection.sendBatch() catch |err| break :drive err;
            transcript.untilReady(connection) catch |err| break :drive err;
        }
        break :drive {};
    };
    try peer.join();
    try driven;
}

test "no byte within the deadline loses the connection" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [128]u8 = undefined;
    const path = try tmpSocket(&tmp, &path_buffer);
    var peer: Peer = try .unix(path, &.{});
    try peer.start();
    const connection = try std.testing.allocator.create(Connection);
    defer std.testing.allocator.destroy(connection);
    const opened = openCached(connection, path, 20);
    try peer.join();
    try std.testing.expectError(error.DeadlineExceeded, opened);
}

test "the end of the stream mid-result loses the connection for every later call" {
    const select = [_]u8{ 9, 0, 0, 0, 3 } ++ "SELECT 1".*;
    const steps = cached_login ++ [_]Peer.Step{
        .{ .expect = &select },
        .{ .send = &.{ 1, 0, 0, 1, 1 } },
        .close,
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [128]u8 = undefined;
    const path = try tmpSocket(&tmp, &path_buffer);
    var peer: Peer = try .unix(path, &steps);
    try peer.start();
    const connection = try std.testing.allocator.create(Connection);
    defer std.testing.allocator.destroy(connection);
    const driven: anyerror!void = drive: {
        openCached(connection, path, 10_000) catch |err| break :drive err;
        defer connection.close();
        connection.query("SELECT 1") catch |err| break :drive err;
        std.testing.expectEqual(mysql.Event{ .columns = 1 }, connection.next() catch |err| break :drive err) catch |err| break :drive err;
        std.testing.expectError(error.ConnectionLost, connection.next()) catch |err| break :drive err;
        std.testing.expectError(error.ConnectionLost, connection.next()) catch |err| break :drive err;
        std.testing.expect(!connection.isReady()) catch |err| break :drive err;
        break :drive {};
    };
    try peer.join();
    try driven;
}

test "launch password is erased even when MySQL login options are refused" {
    const connection = try std.testing.allocator.create(Connection);
    defer std.testing.allocator.destroy(connection);
    var password = "launch-only-password".*;
    var refusal: std.Io.Writer.Discarding = .init(&.{});
    try std.testing.expectError(error.InvalidOptions, connection.open(.{
        .address = .{ .unix_socket = "/not-contacted" },
        .user = "",
        .password = &password,
        .password_to_wipe = &password,
        .database = "db",
    }, &refusal.writer));
    for (password) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
    for (connection.handshake) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
}

test "a COMMIT tail is copied after a sent, lost or dropped batch" {
    const allocator = std.testing.allocator;
    const Loss = enum { none, disconnected, peer_closed };
    const Case = struct {
        tail: []const u8,
        loss: Loss,
        drop_tail: bool = false,
        // The packet the peer receives, and the ok packets it answers with, when the batch is sent.
        sent: []const u8 = "",
        replies: []const u8 = "",
        copied: []const u8,
    };
    const cases = [_]Case{
        .{
            .tail = "SET @b=2",
            .loss = .none,
            .sent = &([_]u8{ 25, 0, 0, 0, 3 } ++ "SET @a=1;COMMIT;SET @b=2".*),
            .replies = &(okPacket(1, 0, true) ++ okPacket(2, 0, true) ++ okPacket(3, 0, false)),
            .copied = "SET @b=2",
        },
        .{
            .tail = "",
            .loss = .none,
            .sent = &([_]u8{ 17, 0, 0, 0, 3 } ++ "SET @a=1;COMMIT;".*),
            .replies = &(okPacket(1, 0, true) ++ okPacket(2, 0, false)),
            .copied = "",
        },
        .{
            .tail = "SET @b=2",
            .loss = .none,
            .drop_tail = true,
            .sent = &([_]u8{ 17, 0, 0, 0, 3 } ++ "SET @a=1;COMMIT;".*),
            .replies = &(okPacket(1, 0, true) ++ okPacket(2, 0, false)),
            .copied = "",
        },
        .{ .tail = "SET @b=2", .loss = .disconnected, .copied = "SET @b=2" },
        .{ .tail = "", .loss = .disconnected, .copied = "" },
        .{ .tail = "SET @b=2", .loss = .peer_closed, .copied = "SET @b=2" },
        .{ .tail = "", .loss = .peer_closed, .copied = "" },
    };

    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var path_buffer: [128]u8 = undefined;
        const path = try tmpSocket(&tmp, &path_buffer);
        const steps: []const Peer.Step = if (case.loss == .none)
            &(cached_login ++ [_]Peer.Step{ .{ .expect = case.sent }, .{ .send = case.replies }, .{ .expect = &quit } })
        else
            &(cached_login ++ [_]Peer.Step{.close});
        var peer: Peer = try .unix(path, steps);
        try peer.start();
        const connection = try allocator.create(Connection);
        defer allocator.destroy(connection);
        const driven: anyerror!void = drive: {
            openCached(connection, path, 10_000) catch |err| break :drive err;
            defer connection.close();
            const w = connection.batch();
            w.writeAll("SET @a=1;") catch |err| break :drive err;
            connection.writeCommit() catch |err| break :drive err;
            w.writeAll(case.tail) catch |err| break :drive err;
            if (case.drop_tail) {
                connection.dropCommitTail();
                std.testing.expectEqual("SET @a=1;COMMIT;".len, connection.batchLen()) catch |err| break :drive err;
            }
            switch (case.loss) {
                .none => {},
                .disconnected => connection.disconnect(),
                // The send must find the peer's socket already closed, so wait for the peer to close it.
                .peer_closed => peer.join() catch |err| break :drive err,
            }
            if (case.loss == .none) {
                connection.sendBatch() catch |err| break :drive err;
            } else {
                std.testing.expectError(error.ConnectionLost, connection.sendBatch()) catch |err| break :drive err;
            }
            const tail = connection.copyCommitTail(allocator) orelse break :drive error.OutOfMemory;
            defer allocator.free(tail);
            std.testing.expectEqualStrings(case.copied, tail) catch |err| break :drive err;
            connection.discardBatch();
            std.testing.expectEqual(0, connection.batchLen()) catch |err| break :drive err;
            if (case.loss == .none) {
                while (!connection.isReady()) _ = connection.next() catch |err| break :drive err;
            }
            break :drive {};
        };
        // The peer that closed early was already joined inside the drive.
        if (case.loss != .peer_closed) try peer.join();
        try driven;
    }
}
